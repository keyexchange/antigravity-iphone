// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import Foundation
import Observation

#if canImport(UIKit)
    import UIKit
#endif

/// App-wide state: paired bridges, the live connection, sessions, and
/// pending agent requests such as permission prompts.
@MainActor
@Observable
public final class AppModel {
    public enum Connection: Equatable, Sendable {
        case idle
        case connecting
        case live
        case reconnecting(attempt: Int, message: String)
        case failed(String)

        public var isLive: Bool { self == .live }
    }

    // Paired bridges
    public private(set) var endpoints: [BridgeEndpoint] = []
    public private(set) var activeEndpoint: BridgeEndpoint?
    @ObservationIgnored private let store: EndpointStore
    @ObservationIgnored private let tokens: any TokenStore
    @ObservationIgnored private let notify: NotificationPoster?

    // Connection
    public private(set) var client: BridgeClient?
    public private(set) var connection: Connection = .idle
    public private(set) var info: BridgeInfo?
    public private(set) var agentStatus: AgentStatus?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var lastEventId: String?
    @ObservationIgnored private var epoch: String?
    @ObservationIgnored private var knownRestarts: Int?
    @ObservationIgnored private let policy: ConnectionPolicy

    // Sessions
    public private(set) var sessions: [SessionSummary] = []
    public private(set) var isLoadingSessions = false
    public var sessionsError: String?
    public private(set) var openSessions: [String: SessionModel] = [:]
    /// Modes the agent reported for the most recent session. ACP reports modes
    /// per session only, so this is empty until a session has been opened.
    public private(set) var knownModes: [SessionMode] = []

    /// Agent -> client requests, keyed by `PendingAgentRequest.key`.
    public private(set) var pending: [String: PendingAgentRequest] = [:]

    public var isForeground = true
    @ObservationIgnored private var wasInBackground = false
    public let clientName: String

    public init(
        store: EndpointStore, tokens: any TokenStore, notify: NotificationPoster?, clientName: String,
        policy: ConnectionPolicy = ConnectionPolicy()
    ) {
        self.store = store
        self.tokens = tokens
        self.notify = notify
        self.clientName = clientName
        self.policy = policy
        endpoints = store.load()
        if let id = store.activeID, let ep = endpoints.first(where: { $0.id == id }) {
            activate(ep)
        } else if let first = endpoints.first {
            activate(first)
        }
    }

    #if canImport(Security)
        /// The app's configuration: Keychain tokens, UserDefaults, system notifications.
        public convenience init() {
            #if canImport(UIKit)
                let name = "\(UIDevice.current.name) (iOS)"
            #else
                let name = "\(ProcessInfo.processInfo.hostName) (Mac)"
            #endif
            #if canImport(UserNotifications)
                let poster: NotificationPoster? = { title, body, sessionId in
                    SystemNotifier.post(title: title, body: body, sessionId: sessionId)
                }
            #else
                let poster: NotificationPoster? = nil
            #endif
            self.init(store: EndpointStore(), tokens: KeychainTokenStore(), notify: poster, clientName: name)
        }
    #endif

    // MARK: Pairing

    /// Verifies a pairing link against the bridge, then saves and connects.
    public func pair(with link: PairingLink) async throws {
        let probe = BridgeClient(baseURL: link.url, token: link.token, clientName: clientName)
        let info = try await probe.info()
        let endpoint = BridgeEndpoint(id: UUID(), name: link.name ?? info.bridge.name, url: link.url)
        try tokens.save(token: link.token, for: endpoint.id)
        // Re-pairing the same address replaces the old entry and its token.
        let normalized = Self.normalizeURL(endpoint.url)
        for old in endpoints where Self.normalizeURL(old.url) == normalized { tokens.delete(for: old.id) }
        endpoints.removeAll { Self.normalizeURL($0.url) == normalized }
        endpoints.append(endpoint)
        store.save(endpoints)
        activate(endpoint)
    }

    public func remove(_ endpoint: BridgeEndpoint) {
        tokens.delete(for: endpoint.id)
        endpoints.removeAll { $0.id == endpoint.id }
        store.save(endpoints)
        if activeEndpoint?.id == endpoint.id {
            disconnect()
            client = nil
            activeEndpoint = nil
            store.activeID = nil
            if let next = endpoints.first { activate(next) }
        }
    }

    public func activate(_ endpoint: BridgeEndpoint) {
        disconnect()
        activeEndpoint = endpoint
        sessions = []
        openSessions = [:]
        knownModes = []
        pending = [:]
        info = nil
        agentStatus = nil
        lastEventId = nil
        epoch = nil
        knownRestarts = nil
        guard let token = tokens.token(for: endpoint.id) else {
            client = nil
            connection = .failed("The token for this bridge is missing. Pair it again.")
            return
        }
        store.activeID = endpoint.id
        client = BridgeClient(baseURL: endpoint.url, token: token, clientName: clientName)
        startStream()
        Task { await refreshSessions() }
    }

    // MARK: Connection

    public func disconnect() {
        streamTask?.cancel()
        streamTask = nil
        connection = .idle
    }

    public func didEnterBackground() {
        wasInBackground = true
    }

    /// Called when the app becomes active. After time in the background the
    /// stream is restarted even if it looks live, because iOS may have closed
    /// the socket without reporting an error. Replay fills the gap.
    public func reconnectIfNeeded() {
        guard client != nil else { return }
        if case .failed = connection { return }  // Auth failures wait for the user.
        let resumed = wasInBackground
        wasInBackground = false
        switch connection {
        case .connecting: return
        case .live: if resumed { startStream() }
        default: startStream()
        }
    }

    public func retry() {
        guard let ep = activeEndpoint else { return }
        if client == nil { activate(ep) } else { startStream() }
    }

    private func startStream() {
        streamTask?.cancel()
        guard let client else { return }
        connection = .connecting
        streamTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    for try await (message, event) in client.events(lastEventId: self.lastEventId) {
                        // A replaced stream may still deliver a buffered event, and a
                        // restarted stream replays from lastEventId: handle each event
                        // once. Messages without their own id (hello, replay_gap) are
                        // never replays.
                        if Task.isCancelled { return }
                        if let id = message.id {
                            guard EventID.isNew(id, after: self.lastEventId) else { continue }
                            self.lastEventId = id
                        }
                        if self.connection != .live { self.connection = .live }
                        attempt = 0
                        self.handle(event)
                    }
                } catch BridgeError.unauthorized {
                    self.connection = .failed("The bridge rejected this device's token. Pair it again.")
                    return
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    self.connection = .reconnecting(attempt: attempt + 1, message: error.localizedDescription)
                }
                if Task.isCancelled { return }
                if case .live = self.connection { self.connection = .reconnecting(attempt: 1, message: "Connection closed") }
                let delay = self.policy.delay(forAttempt: attempt)
                attempt += 1
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    // MARK: Events

    private func handle(_ event: BridgeEvent) {
        switch event {
        case .hello(let info):
            let epochChanged = epoch != nil && epoch != info.bridge.epoch
            self.info = info
            epoch = info.bridge.epoch
            agentStatus = AgentStatus(
                state: info.agent.state, restarts: info.agent.restarts, startedAt: nil, agentInfo: info.agent.agentInfo)
            // A restarted bridge counts agent restarts from zero again.
            if knownRestarts == nil || epochChanged { knownRestarts = info.agent.restarts }
            // The hello snapshot is authoritative for what is still pending.
            pending = Dictionary(info.pendingAgentRequests.map { ($0.key, $0) }, uniquingKeysWith: { _, b in b })
            if epochChanged {
                lastEventId = nil
                resyncOpenSessions(reason: "The bridge restarted.")
            }

        case .replayGap:
            resyncOpenSessions(reason: "Some live updates were missed. Reloading.")

        case .agentState(let status):
            agentStatus = status
            if status.state == "ready", let restarts = status.restarts {
                if let known = knownRestarts, restarts > known {
                    resyncOpenSessions(reason: "The agent restarted.")
                }
                knownRestarts = restarts
            }
            // A hello sent while the agent was starting has no handshake result
            // (capabilities such as images and fork). Fetch it now that the
            // agent is ready, and after every restart.
            if status.state == "ready" { Task { await refreshInfo() } }

        case .notification(let sessionId, let update, _, _, let replayFor):
            guard let sessionId, let update, let session = openSessions[sessionId] else {
                if case .sessionInfo? = update { Task { await refreshSessions() } }
                return
            }
            session.handle(update: update, replayFor: replayFor)

        case .agentRequest(let request):
            pending[request.key] = request
            if !isForeground {
                let body = request.permission?.toolCall.title ?? "The agent is waiting for an answer."
                notify?("Approval needed", body, request.sessionId)
            }

        case .agentRequestResolved(let id, _, _, _):
            pending[id.jsonString()] = nil

        case .agentRequestsCleared(let ids):
            for id in ids { pending[id.jsonString()] = nil }

        case .clientPrompt(let requestId, let sessionId, let prompt, _):
            guard let sessionId, let session = openSessions[sessionId] else { return }
            session.handleClientPrompt(requestId: requestId, blocks: prompt)

        case .rpcResult(let requestId, let method, let sessionId, let result, let error):
            guard method == "session/prompt", let sessionId else { return }
            if let session = openSessions[sessionId] {
                let wasRunning = session.isRunning
                session.finishPrompt(requestId: requestId, result: result, error: error)
                session.turnEndedOnStream(requestId: requestId)
                if wasRunning, !isForeground {
                    notify?(session.displayTitle, error == nil ? "Finished." : "Stopped with an error.", sessionId)
                }
            }
            Task { await refreshSessions() }

        case .unknown:
            break
        }
    }

    private func refreshInfo() async {
        guard let client else { return }
        guard let fresh = try? await client.info(), client === self.client else { return }
        info = fresh
    }

    private func resyncOpenSessions(reason: String) {
        for session in openSessions.values where session.hasLoaded {
            session.markIdle()
            Task {
                if await session.load() { session.appendNotice(reason) }
            }
        }
    }

    private static func normalizeURL(_ url: URL) -> String {
        url.absoluteString.hasSuffix("/") ? String(url.absoluteString.dropLast()) : url.absoluteString
    }

    // MARK: Sessions

    public func refreshSessions() async {
        guard let client else { return }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            var all: [SessionSummary] = []
            var cursor: String?
            var seenCursors = Set<String>()
            repeat {
                var params: [String: JSONValue] = [:]
                if let cursor {
                    guard seenCursors.insert(cursor).inserted else { break }
                    params["cursor"] = .string(cursor)
                }
                let page = try await client.call("session/list", params: .object(params), as: ListSessionsResult.self)
                all.append(contentsOf: page.sessions)
                cursor = page.nextCursor
            } while cursor != nil && all.count < 1000
            // The user may have switched to another computer meanwhile.
            guard client === self.client else { return }
            sessions = all.sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
            for s in sessions { openSessions[s.sessionId]?.learnCwd(s.cwd) }
            sessionsError = nil
        } catch {
            if client === self.client { sessionsError = error.localizedDescription }
        }
    }

    /// The model for a session, created on first use. `cwd` may be empty when
    /// it is not known yet; a later call with the folder fills it in.
    public func session(id: String, cwd: String) -> SessionModel {
        if let s = openSessions[id] {
            s.learnCwd(cwd)
            return s
        }
        let s = SessionModel(id: id, cwd: cwd, app: self)
        openSessions[id] = s
        return s
    }

    public func createSession(in workspace: String, modeId: String?, modelId: String?) async throws -> SessionModel {
        guard let client else { throw BridgeError.invalidResponse("not connected") }
        let result = try await client.call(
            "session/new", params: ["cwd": .string(workspace), "mcpServers": []], as: NewSessionResult.self)
        guard client === self.client else { throw BridgeError.invalidResponse("the active computer changed") }
        let s = session(id: result.sessionId, cwd: workspace)
        s.transcript.setInitial(modes: result.modes, models: result.models, configOptions: result.configOptions)
        s.hasLoaded = true
        rememberModes(result.modes?.availableModes)
        // Only request modes and models this agent actually offers.
        if let modeId, modeId != result.modes?.currentModeId,
            result.modes?.availableModes.contains(where: { $0.id == modeId }) == true
        {
            await s.setMode(modeId)
        }
        if let modelId, modelId != result.models?.currentModelId,
            result.models?.availableModels.contains(where: { $0.modelId == modelId }) == true
        {
            await s.setModel(modelId)
        }
        Task { await refreshSessions() }
        return s
    }

    func rememberModes(_ modes: [SessionMode]?) {
        if let modes, !modes.isEmpty { knownModes = modes }
    }

    public func fork(_ session: SessionModel) async throws -> SessionModel {
        guard let client else { throw BridgeError.invalidResponse("not connected") }
        let result = try await client.call(
            "session/fork", params: ["sessionId": .string(session.id), "cwd": .string(session.cwd), "mcpServers": []],
            as: NewSessionResult.self)
        guard client === self.client else { throw BridgeError.invalidResponse("the active computer changed") }
        let s = self.session(id: result.sessionId, cwd: session.cwd)
        await s.load()
        Task { await refreshSessions() }
        return s
    }

    public func close(_ summary: SessionSummary) async {
        guard let client else { return }
        do {
            try await client.call("session/close", params: ["sessionId": .string(summary.sessionId)])
            guard client === self.client else { return }
            openSessions[summary.sessionId] = nil
            await refreshSessions()
        } catch {
            if client === self.client { sessionsError = error.localizedDescription }
        }
    }

    // MARK: Agent requests

    public func pendingRequests(for sessionId: String) -> [PendingAgentRequest] {
        pending.values.filter { $0.sessionId == sessionId }.sorted { ($0.receivedAt ?? "") < ($1.receivedAt ?? "") }
    }

    public var pendingCount: Int { pending.count }

    /// Answers a permission prompt with one of its options, or cancels it (nil).
    public func answer(_ request: PendingAgentRequest, optionId: String?) async {
        let outcome: JSONValue =
            optionId.map { ["outcome": "selected", "optionId": .string($0)] } ?? ["outcome": "cancelled"]
        await resolve(request) { client in try await client.respond(id: request.id, result: ["outcome": outcome]) }
    }

    /// Dismisses a request this app cannot show: permission prompts are
    /// cancelled, anything else is declined, so the agent is never left waiting.
    public func dismiss(_ request: PendingAgentRequest) async {
        if request.method == "session/request_permission" {
            await answer(request, optionId: nil)
        } else {
            await resolve(request) { client in
                try await client.respondError(id: request.id, code: -32601, message: "This client cannot handle \(request.method)")
            }
        }
    }

    private func resolve(_ request: PendingAgentRequest, _ send: (BridgeClient) async throws -> Void) async {
        guard let client else { return }
        pending[request.key] = nil
        do {
            try await send(client)
        } catch BridgeError.http(let status, _, _) where status == 409 {
            // Already answered, possibly by another device.
        } catch {
            guard client === self.client else { return }
            pending[request.key] = request
            let message = "Could not send the answer: \(error.localizedDescription)"
            if let sessionId = request.sessionId, let session = openSessions[sessionId] {
                session.lastError = message
            } else {
                sessionsError = message
            }
        }
    }
}
