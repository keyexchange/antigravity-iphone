// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import Foundation
import Observation

/// Live state for one agent session.
@MainActor
@Observable
public final class SessionModel: Identifiable {
    public let id: String
    /// Working folder. Empty until known, for example when a session is opened
    /// from an approval before the session list has loaded.
    public private(set) var cwd: String
    public internal(set) var transcript = Transcript()
    public internal(set) var isRunning = false
    public internal(set) var isLoading = false
    public internal(set) var hasLoaded = false
    public var lastError: String?
    public internal(set) var lastStopReason: StopReason?

    private var activePromptRequestId: String?
    /// The newest `session/load` this device started. Replayed history is
    /// accepted only for it: an older load (for example one started before
    /// the user backed out) may still be replaying and would duplicate history.
    private var latestLoadRequestId: String?
    private var ownRequestIds = Set<String>()
    /// ACP does not mark replayed history, so while any device loads this
    /// session the bridge tags all of its updates as replay, including live
    /// ones from a running turn. When that may have hidden live updates here,
    /// the session reloads once the turn ends.
    private var resyncAfterTurn = false
    /// True once the event stream has delivered the end of the latest turn.
    /// The stream's `rpc_result` comes after all of the turn's updates, while
    /// the HTTP reply to our own prompt can arrive before them, so a resync
    /// waits for the stream.
    private var turnOverOnStream = true
    /// Prompts this session has seen start, its own and other devices'.
    private var seenPromptRequestIds = Set<String>()
    /// Own prompts the bridge has confirmed receiving (via `client_prompt`).
    private var acknowledgedRequestIds = Set<String>()
    private var settledRequestIds = Set<String>()
    @ObservationIgnored weak var app: AppModel?

    /// How long to wait for the bridge to confirm a prompt after a network error.
    public var acknowledgementWait: Duration = .seconds(8)

    init(id: String, cwd: String, app: AppModel?) {
        self.id = id
        self.cwd = cwd
        self.app = app
    }

    public var displayTitle: String {
        if let t = transcript.title, !t.isEmpty { return t }
        if let s = app?.sessions.first(where: { $0.sessionId == id })?.title, !s.isEmpty { return s }
        return "New session"
    }

    public var workspaceName: String { (cwd as NSString).lastPathComponent }

    func learnCwd(_ newCwd: String) {
        if cwd.isEmpty, !newCwd.isEmpty { cwd = newCwd }
    }

    // MARK: Actions

    /// Loads (or re-syncs) history with `session/load`. The agent replays the
    /// conversation as updates, which arrive over the event stream.
    /// Returns true when a load was started (false if one was already running
    /// or the session folder / client was missing).
    @discardableResult
    public func load() async -> Bool {
        // One load at a time: concurrent loads would each reset history.
        guard let client = app?.client, !isLoading else { return false }
        guard !cwd.isEmpty else {
            lastError = "This session's folder is not known yet. Refresh the session list and open it again."
            return false
        }
        let requestId = UUID().uuidString
        latestLoadRequestId = requestId
        isLoading = true
        lastError = nil
        transcript.resetHistory()
        if isRunning { resyncAfterTurn = true }  // live updates will mix into the replay
        defer {
            isLoading = false
            resyncIfNeeded()
        }
        do {
            let result = try await client.call(
                "session/load", params: ["sessionId": .string(id), "cwd": .string(cwd), "mcpServers": []],
                as: LoadSessionResult.self, requestId: requestId, timeout: 300)
            guard latestLoadRequestId == requestId else { return true }
            transcript.setInitial(modes: result.modes, models: result.models, configOptions: result.configOptions)
            app?.rememberModes(result.modes?.availableModes)
            hasLoaded = true
        } catch {
            if latestLoadRequestId == requestId { lastError = error.localizedDescription }
        }
        return true
    }

    public func send(text: String, attachments: [ContentBlock]) async {
        guard let client = app?.client else { return }
        var blocks: [ContentBlock] = []
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { blocks.append(.text(trimmed)) }
        blocks.append(contentsOf: attachments)
        guard !blocks.isEmpty else { return }

        let requestId = UUID().uuidString
        ownRequestIds.insert(requestId)
        seenPromptRequestIds.insert(requestId)
        activePromptRequestId = requestId
        turnOverOnStream = false
        transcript.appendUserPrompt(blocks)
        isRunning = true
        lastError = nil
        lastStopReason = nil
        do {
            let promptJSON = try JSONValue.from(blocks)
            // Turns can run for hours. If this HTTP call drops (for example
            // when iOS suspends the app) the result still arrives as an
            // rpc_result event, so a transport error is not a failure.
            let result = try await client.call(
                "session/prompt", params: ["sessionId": .string(id), "prompt": promptJSON], requestId: requestId,
                timeout: 6 * 3600)
            finishPrompt(requestId: requestId, result: result, error: nil)
        } catch let error as BridgeError {
            switch error {
            case .rpc(let body):
                // Bridge-side validation/allowlist errors happen before any
                // rpc_result event is published on the stream.
                if !acknowledgedRequestIds.contains(requestId), let code = body.numericCode,
                    [-32600, -32601, -32602].contains(code)
                {
                    turnOverOnStream = true
                }
                finishPrompt(requestId: requestId, result: nil, error: body)
            case .http(let status, _, _) where status < 500:
                // Refused by the bridge (size, bad request) before the agent saw it.
                settle(requestId, message: error.localizedDescription)
            case .unauthorized, .lockedOut:
                settle(requestId, message: error.localizedDescription)
            default:
                // A 5xx from a proxy or an unreadable reply: the bridge may have
                // forwarded the prompt, so wait for its events.
                await waitForAcknowledgement(requestId)
            }
        } catch {
            await waitForAcknowledgement(requestId)
        }
    }

    private func settle(_ requestId: String, message: String) {
        settledRequestIds.insert(requestId)
        lastError = message
        // No turn started, so the stream will not report its end.
        turnOverOnStream = true
        if activePromptRequestId == requestId {
            isRunning = false
            activePromptRequestId = nil
        }
    }

    /// After a network error: if the bridge received the prompt, its
    /// `client_prompt` event arrives and the event stream settles the turn.
    /// If nothing arrives, stop spinning and warn without marking `requestId`
    /// as definitively settled — a late `client_prompt` or `rpc_result` can
    /// still resume or finish the turn once the connection returns.
    private func waitForAcknowledgement(_ requestId: String) async {
        try? await Task.sleep(for: acknowledgementWait)
        if activePromptRequestId == requestId, !acknowledgedRequestIds.contains(requestId), !settledRequestIds.contains(requestId) {
            lastError = "Could not reach your computer. The message may not have been sent."
            turnOverOnStream = true
            isRunning = false
            activePromptRequestId = nil
        }
    }

    public func cancel() async {
        guard let client = app?.client else { return }
        do {
            try await client.call("session/cancel", params: ["sessionId": .string(id)])
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func setMode(_ modeId: String) async {
        guard let client = app?.client else { return }
        let previous = transcript.modes?.currentModeId
        transcript.apply(.currentMode(modeId))
        do {
            try await client.call("session/set_mode", params: ["sessionId": .string(id), "modeId": .string(modeId)])
        } catch {
            if let previous { transcript.apply(.currentMode(previous)) }
            lastError = error.localizedDescription
        }
    }

    public func setModel(_ modelId: String) async {
        guard let client = app?.client else { return }
        let previous = transcript.models?.currentModelId
        transcript.models?.currentModelId = modelId
        do {
            try await client.call("session/set_model", params: ["sessionId": .string(id), "modelId": .string(modelId)])
        } catch {
            if let previous { transcript.models?.currentModelId = previous }
            lastError = error.localizedDescription
        }
    }

    // MARK: Event handling

    func handle(update: SessionUpdate, replayFor: String?) {
        // History replayed for another device, or for an older load of ours.
        if let replayFor, replayFor != latestLoadRequestId {
            if isRunning { resyncAfterTurn = true }  // live updates may be among them
            return
        }
        transcript.apply(update)
    }

    private func resyncIfNeeded() {
        guard resyncAfterTurn, turnOverOnStream, !isRunning, !isLoading else { return }
        resyncAfterTurn = false
        Task { await load() }
    }

    /// Called for each `rpc_result` of a prompt in this session, in stream order.
    func turnEndedOnStream(requestId: String?) {
        turnOverOnStream = true
        // A turn this device never saw start (it opened the session mid-turn):
        // its view of that turn may be incomplete.
        // That includes a session still loading: its replay mixed with the turn.
        if let requestId, !seenPromptRequestIds.contains(requestId), hasLoaded || isLoading { resyncAfterTurn = true }
        resyncIfNeeded()
    }

    func handleClientPrompt(requestId: String?, blocks: [ContentBlock]) {
        if let requestId, ownRequestIds.contains(requestId) {
            acknowledgedRequestIds.insert(requestId)
            // The bridge did get it after all (e.g. after a network drop).
            if !settledRequestIds.contains(requestId), activePromptRequestId == nil {
                activePromptRequestId = requestId
                isRunning = true
                turnOverOnStream = false
                lastError = nil
            }
            return
        }
        transcript.appendUserPrompt(blocks)
        activePromptRequestId = requestId
        if let requestId { seenPromptRequestIds.insert(requestId) }
        turnOverOnStream = false
        isRunning = true
        if isLoading { resyncAfterTurn = true }
    }

    func finishPrompt(requestId: String?, result: JSONValue?, error: RPCErrorBody?) {
        if let requestId {
            if settledRequestIds.contains(requestId) { return }
            settledRequestIds.insert(requestId)
        }
        if requestId == nil || requestId == activePromptRequestId {
            isRunning = false
            activePromptRequestId = nil
        }
        if let error {
            let restarted = error.numericCode == -32099
            lastError = restarted ? "The agent restarted during this turn." : error.message
            transcript.appendNotice(restarted ? "The agent restarted during this turn." : "Turn failed: \(error.message)")
            return
        }
        lastError = nil
        let reason = (try? result?.decode(PromptResult.self))?.stopReason
        lastStopReason = reason
        switch reason {
        case .cancelled: transcript.appendNotice("Stopped.")
        case .maxTokens: transcript.appendNotice("The agent hit its output limit.")
        case .maxTurnRequests: transcript.appendNotice("The agent hit its step limit for this turn.")
        case .refusal: transcript.appendNotice("The agent declined this request.")
        default: break
        }
    }

    func appendNotice(_ text: String) {
        transcript.appendNotice(text)
    }

    /// Clears a stuck "running" state after a resync (e.g. bridge restart).
    func markIdle() {
        isRunning = false
        activePromptRequestId = nil
        turnOverOnStream = true
    }
}

extension SessionModel: Hashable {
    nonisolated public static func == (lhs: SessionModel, rhs: SessionModel) -> Bool { lhs === rhs }
    nonisolated public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
