// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// End-to-end tests of the app's model layer (AppModel, SessionModel) against
// the real bridge process and the test agent. Everything except the SwiftUI
// views runs here: pairing, the event stream, reconnects, approvals, history
// replay, and multi-device behavior.

import AntigravityAppCore
import AntigravityKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

/// In-memory UserDefaults for tests so macOS cfprefsd never writes empty
/// `agm-tests-*.plist` files into `~/Library/Preferences`.
private final class InMemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override init?(suiteName: String?) {
        super.init(suiteName: suiteName)
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[defaultName]
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        values[defaultName] = value
    }

    override func removeObject(forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: defaultName)
    }
}

@MainActor
private func makeApp(_ name: String = "test-phone") -> (AppModel, InMemoryTokenStore) {
    let defaults = InMemoryDefaults(suiteName: "agm-tests-ephemeral")!
    let tokens = InMemoryTokenStore()
    // Short backoff so reconnect tests run quickly.
    let app = AppModel(
        store: EndpointStore(defaults: defaults), tokens: tokens, notify: nil, clientName: name,
        policy: ConnectionPolicy(base: 0.2, cap: 1))
    return (app, tokens)
}

@MainActor
private func pairAndWait(_ app: AppModel, _ bridge: BridgeProcess) async throws {
    try await app.pair(with: PairingLink(url: bridge.url, token: bridge.token, name: nil))
    try await waitUntil("live connection") { app.connection == .live }
}

@MainActor
private func texts(_ s: SessionModel, _ role: TranscriptRole? = nil) -> [String] {
    s.transcript.entries.compactMap { entry in
        if case .message(_, let m) = entry, role == nil || m.role == role { return m.text }
        return nil
    }
}

@MainActor
private func notices(_ s: SessionModel) -> [String] {
    s.transcript.entries.compactMap { entry in
        if case .notice(_, let text) = entry { return text }
        return nil
    }
}

@MainActor
private func approve(_ app: AppModel, _ s: SessionModel, _ optionId: String) async throws {
    try await waitUntil("approval for \(s.id)") {
        app.pendingRequests(for: s.id).contains { $0.method == "session/request_permission" }
    }
    let request = app.pendingRequests(for: s.id).first { $0.method == "session/request_permission" }!
    await app.answer(request, optionId: optionId)
}

final class AppCoreIntegrationTests: XCTestCase {
    @MainActor
    func testPairsConnectsAndListsOnlyWorkspaceSessions() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, tokens) = makeApp()
        defer { app.disconnect() }

        try await pairAndWait(app, bridge)
        XCTAssertEqual(app.activeEndpoint?.name, "test-bridge")
        XCTAssertEqual(tokens.count, 1)
        // The hello may arrive before the agent finishes starting; the app then
        // fetches the handshake when the agent reports ready.
        try await waitUntil("agent handshake") { app.info?.agent.initialize != nil }
        XCTAssertEqual(app.info?.agent.agentInfo?.name, "Antigravity ACP Server")
        XCTAssertEqual(app.info?.workspaces.map(\.path), [bridge.workspace])

        let s = try await app.createSession(in: bridge.workspace, modeId: "plan", modelId: nil)
        XCTAssertEqual(s.transcript.currentModeId, "plan")
        XCTAssertEqual(app.knownModes.map(\.id), ["default", "accept-edits", "auto", "plan"])
        try await waitUntil("session listed") { app.sessions.contains { $0.sessionId == s.id } }
        XCTAssertFalse(app.sessions.contains { $0.sessionId == "outside-1" }, "sessions outside the workspaces are hidden")
    }

    @MainActor
    func testFullTurnWithApproval() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        let turn = Task { await s.send(text: "hello", attachments: []) }
        try await waitUntil("approval") { !app.pendingRequests(for: s.id).isEmpty }
        let request = app.pendingRequests(for: s.id)[0]
        XCTAssertEqual(request.permission?.options.map(\.optionId), ["allow", "deny"])
        XCTAssertTrue(s.isRunning)
        await app.answer(request, optionId: "allow")
        await turn.value

        XCTAssertFalse(s.isRunning)
        XCTAssertEqual(s.lastStopReason, .endTurn)
        try await waitUntil("agent reply") { texts(s, .agent).contains("permission:allow") }
        XCTAssertEqual(texts(s, .user), ["hello"], "the own prompt is shown once")
        XCTAssertEqual(s.transcript.toolCalls.values.first?.status, .completed)
        try await waitUntil("prompt cleared") { app.pending.isEmpty }
    }

    @MainActor
    func testCancelEndsTheTurnAndClearsThePrompt() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        let turn = Task { await s.send(text: "stop me", attachments: []) }
        try await waitUntil("approval") { !app.pendingRequests(for: s.id).isEmpty }
        await s.cancel()
        await turn.value

        XCTAssertFalse(s.isRunning)
        XCTAssertEqual(s.lastStopReason, .cancelled)
        XCTAssertEqual(notices(s), ["Stopped."])
        try await waitUntil("prompt cleared by the bridge") { app.pending.isEmpty }
    }

    @MainActor
    func testTwoDevicesStayInSync() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (phone, _) = makeApp("phone")
        let (tablet, _) = makeApp("tablet")
        defer {
            phone.disconnect()
            tablet.disconnect()
        }
        try await pairAndWait(phone, bridge)
        try await pairAndWait(tablet, bridge)

        let onPhone = try await phone.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let onTablet = tablet.session(id: onPhone.id, cwd: bridge.workspace)
        await onTablet.load()
        try await waitUntil("history on the tablet") { texts(onTablet) == ["earlier prompt", "earlier answer"] }

        let turn = Task { await onPhone.send(text: "from the phone", attachments: []) }
        try await waitUntil("tablet sees the prompt and the approval") {
            texts(onTablet, .user).contains("from the phone") && !tablet.pendingRequests(for: onPhone.id).isEmpty
        }
        XCTAssertTrue(onTablet.isRunning)
        try await approve(tablet, onTablet, "deny")
        await turn.value

        try await waitUntil("phone's card cleared") { phone.pending.isEmpty }
        try await waitUntil("both show the reply") {
            texts(onPhone, .agent).contains("permission:deny") && texts(onTablet, .agent).contains("permission:deny")
        }
        try await waitUntil("tablet idle") { !onTablet.isRunning }
        XCTAssertFalse(texts(onPhone).contains("earlier prompt"), "the tablet's history replay is not shown on the phone")
    }

    @MainActor
    func testReconnectAfterBackgroundGoesLiveAndReplaysMissedEventsOnce() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let first = Task { await s.send(text: "first", attachments: []) }
        try await approve(app, s, "allow")
        await first.value
        try await waitUntil("first reply") { texts(s, .agent).contains("permission:allow") }
        let before = s.transcript.entries.count

        // Back from the background: the stream restarts, and the bridge's hello
        // must be handled (it used to be dropped as already seen). Only hello
        // replaces `info`, and its lastEventId has moved on since pairing.
        try await Task.sleep(nanoseconds: 300_000_000)
        let helloAtPairing = app.info?.bridge.lastEventId
        app.didEnterBackground()
        app.reconnectIfNeeded()
        XCTAssertEqual(app.connection, .connecting)
        try await waitUntil("the new hello", timeout: 5) { app.info?.bridge.lastEventId != helloAtPairing }
        try await waitUntil("live again", timeout: 5) { app.connection == .live }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(s.transcript.entries.count, before, "nothing is applied twice")

        // Events from while the app was disconnected are replayed exactly once.
        app.disconnect()
        let (other, _) = makeApp("other")
        defer { other.disconnect() }
        try await pairAndWait(other, bridge)
        let elsewhere = other.session(id: s.id, cwd: bridge.workspace)
        let second = Task { await elsewhere.send(text: "while away", attachments: []) }
        try await approve(other, elsewhere, "allow")
        await second.value

        app.reconnectIfNeeded()
        try await waitUntil("missed turn replayed") { texts(s, .user).contains("while away") }
        try await waitUntil("missed reply replayed") { texts(s, .agent).filter { $0 == "permission:allow" }.count == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(texts(s, .user), ["first", "while away"])
    }

    @MainActor
    func testBridgeRestartReloadsOpenSessions() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        let port = bridge.port
        bridge.stop()
        try await waitUntil("noticed the bridge went away") {
            if case .reconnecting = app.connection { return true }
            return false
        }
        try bridge.start(port: port)
        try await waitUntil("live on the restarted bridge", timeout: 15) { app.connection == .live }
        try await waitUntil("session reloaded", timeout: 10) { notices(s).contains("The bridge restarted.") }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(notices(s).filter { $0.contains("restarted") || $0.contains("missed") }, ["The bridge restarted."])
        XCTAssertEqual(texts(s), ["earlier prompt", "earlier answer"])
    }

    @MainActor
    func testAgentCrashDuringATurnIsReportedAndTheSessionReloads() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_CRASH_ON_PROMPT": "1"])
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        await s.send(text: "crash", attachments: [])
        XCTAssertFalse(s.isRunning)
        XCTAssertEqual(s.lastError, "The agent restarted during this turn.")
        try await waitUntil("agent back") { app.agentStatus?.state == "ready" && (app.agentStatus?.restarts ?? 0) >= 1 }
        try await waitUntil("session reloaded") { notices(s).contains("The agent restarted.") }
        XCTAssertFalse(s.isRunning)
    }

    @MainActor
    func testPromptRefusedByTheBridgeDoesNotSpin() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(extraArgs: ["--max-body-mb", "1"])
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        await s.send(text: String(repeating: "x", count: 2_000_000), attachments: [])
        XCTAssertFalse(s.isRunning)
        XCTAssertTrue(s.lastError?.contains("413") ?? false, s.lastError ?? "no error")
    }

    @MainActor
    func testWrongTokenIsRejectedAndNothingIsSaved() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, tokens) = makeApp()
        defer { app.disconnect() }
        do {
            try await app.pair(with: PairingLink(url: bridge.url, token: String(repeating: "w", count: 43), name: nil))
            XCTFail("pairing with a wrong token must fail")
        } catch let error as BridgeError {
            XCTAssertEqual(error, .unauthorized)
        }
        XCTAssertTrue(app.endpoints.isEmpty)
        XCTAssertEqual(tokens.count, 0)
    }

    @MainActor
    func testRePairingReplacesTheOldToken() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, tokens) = makeApp()
        defer { app.disconnect() }
        let link = PairingLink(url: bridge.url, token: bridge.token, name: "Mac")
        try await app.pair(with: link)
        try await app.pair(with: link)
        XCTAssertEqual(app.endpoints.count, 1)
        XCTAssertEqual(tokens.count, 1)
    }

    @MainActor
    func testPromptsRaisedBeforeConnectingArriveWithHello() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (tablet, _) = makeApp("tablet")
        defer { tablet.disconnect() }
        try await pairAndWait(tablet, bridge)
        let s = try await tablet.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let turn = Task { await s.send(text: "waiting", attachments: []) }
        try await waitUntil("approval on the tablet") { !tablet.pendingRequests(for: s.id).isEmpty }

        let (phone, _) = makeApp("phone")
        defer { phone.disconnect() }
        try await pairAndWait(phone, bridge)
        try await waitUntil("phone has the prompt from the hello snapshot") { !phone.pendingRequests(for: s.id).isEmpty }
        await phone.answer(phone.pendingRequests(for: s.id)[0], optionId: "allow")
        await turn.value
        XCTAssertEqual(s.lastStopReason, .endTurn)
    }

    @MainActor
    func testLoadingAgainDoesNotDuplicateHistory() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        await s.load()
        await s.load()
        try await waitUntil("history") { texts(s) == ["earlier prompt", "earlier answer"] }
        async let a = s.load()
        async let b = s.load()
        _ = await (a, b)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(texts(s), ["earlier prompt", "earlier answer"])
    }

    @MainActor
    func testAReplayFromAnAbandonedLoadIsIgnored() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_SLOW_LOAD_MS": "600"])
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        // The user opens the session and backs out mid-replay; the bridge keeps
        // replaying that first load. Reopening must show the history once.
        let first = Task { await s.load() }
        try await waitUntil("first replayed message") { texts(s) == ["earlier prompt"] }
        first.cancel()
        await first.value
        XCTAssertFalse(s.isLoading)
        await s.load()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(texts(s), ["earlier prompt", "earlier answer"])
    }

    @MainActor
    func testTwoDevicesLoadingTheSameSessionTogetherEachSeeHistoryOnce() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (phone, _) = makeApp("phone")
        let (tablet, _) = makeApp("tablet")
        defer {
            phone.disconnect()
            tablet.disconnect()
        }
        try await pairAndWait(phone, bridge)
        try await pairAndWait(tablet, bridge)
        let created = try await phone.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let onPhone = phone.session(id: created.id, cwd: bridge.workspace)
        let onTablet = tablet.session(id: created.id, cwd: bridge.workspace)
        for _ in 0..<5 {
            async let a = onPhone.load()
            async let b = onTablet.load()
            _ = await (a, b)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(texts(onPhone), ["earlier prompt", "earlier answer"])
            XCTAssertEqual(texts(onTablet), ["earlier prompt", "earlier answer"])
        }
    }

    @MainActor
    func testCapabilitiesArriveWhenTheAgentStartsAfterTheHello() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_SLOW_INIT_MS": "800"])
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        try await waitUntil("handshake after the agent is ready", timeout: 10) {
            app.info?.agent.initialize?.agentCapabilities?.promptCapabilities?.image == true
        }
        XCTAssertTrue(app.info?.agent.initialize?.supportsSession("fork") ?? false)
    }

    @MainActor
    func testLiveUpdatesHiddenByAnotherDevicesLoadAreRecoveredAfterTheTurn() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_SLOW_LOAD_MS": "800"])
        defer { bridge.stop() }
        let (phone, _) = makeApp("phone")
        let (tablet, _) = makeApp("tablet")
        defer {
            phone.disconnect()
            tablet.disconnect()
        }
        try await pairAndWait(phone, bridge)
        try await pairAndWait(tablet, bridge)
        let s = try await phone.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        let turn = Task { await s.send(text: "run", attachments: []) }
        try await waitUntil("approval") { !phone.pendingRequests(for: s.id).isEmpty }
        // The tablet starts loading the session; while its replay is in flight,
        // the phone's turn finishes, so its live updates are tagged as replay.
        let onTablet = tablet.session(id: s.id, cwd: bridge.workspace)
        let tabletLoad = Task { await onTablet.load() }
        try await waitUntil("tablet replay started") { texts(onTablet) == ["earlier prompt"] }
        await phone.answer(phone.pendingRequests(for: s.id)[0], optionId: "allow")
        await turn.value
        await tabletLoad.value

        // The phone reloads once the stream reports the turn's end, so nothing
        // stays stuck and no late update lands on top of the reloaded history.
        try await waitUntil("phone resynced", timeout: 10) {
            !s.isRunning && !s.isLoading && texts(s).contains("earlier answer")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(texts(s), ["earlier prompt", "earlier answer"])
        XCTAssertFalse(s.transcript.toolCalls.values.contains { $0.status == .inProgress || $0.status == .pending })
    }

    @MainActor
    func testResyncWaitsForTheTurnsEndOnTheStream() async throws {
        let bridge = try BridgeProcess()
        try bridge.start()
        defer { bridge.stop() }
        let (phone, _) = makeApp()
        defer { phone.disconnect() }
        try await pairAndWait(phone, bridge)
        let s = try await phone.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let turn = Task { await s.send(text: "run", attachments: []) }
        try await waitUntil("approval") { !phone.pendingRequests(for: s.id).isEmpty }
        // Reloading during the turn mixes replay with live updates, so the
        // session must reload again after the turn.
        await s.load()
        // Hold the event stream back so the HTTP reply ends the turn first, as
        // it often does on a real network. Reloading at that point would put
        // the turn's last updates on top of the reloaded history.
        phone.disconnect()
        await phone.answer(phone.pendingRequests(for: s.id)[0], optionId: "allow")
        await turn.value
        XCTAssertFalse(s.isRunning)
        try await Task.sleep(nanoseconds: 300_000_000)
        phone.reconnectIfNeeded()
        try await waitUntil("live again") { phone.connection == .live }
        try await Task.sleep(nanoseconds: 800_000_000)
        try await waitUntil("reload settled") { !s.isLoading }
        XCTAssertEqual(texts(s), ["earlier prompt", "earlier answer"])
    }

    @MainActor
    func testADeviceThatOpensASessionMidTurnReloadsAfterTheTurn() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_SLOW_LOAD_MS": "800"])
        defer { bridge.stop() }
        let (phone, _) = makeApp("phone")
        let (tablet, _) = makeApp("tablet")
        defer {
            phone.disconnect()
            tablet.disconnect()
        }
        try await pairAndWait(phone, bridge)
        try await pairAndWait(tablet, bridge)
        let s = try await phone.createSession(in: bridge.workspace, modeId: nil, modelId: nil)
        let turn = Task { await s.send(text: "run", attachments: []) }
        try await waitUntil("approval") { !phone.pendingRequests(for: s.id).isEmpty }

        // The tablet opens the session while the turn runs: its replay and the
        // turn's live updates mix. After the turn it reloads to a clean history.
        let joiner = tablet.session(id: s.id, cwd: bridge.workspace)
        let load = Task { await joiner.load() }
        try await waitUntil("joiner replay started") { texts(joiner) == ["earlier prompt"] }
        await phone.answer(phone.pendingRequests(for: s.id)[0], optionId: "allow")
        await turn.value
        await load.value
        try await waitUntil("joiner resynced", timeout: 10) { !joiner.isLoading && texts(joiner) == ["earlier prompt", "earlier answer"] }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(texts(joiner), ["earlier prompt", "earlier answer"])
    }

    @MainActor
    func testARequestTheAppCannotShowCanBeDismissed() async throws {
        let bridge = try BridgeProcess()
        try bridge.start(agentEnv: ["FAKE_AGENT_ELICIT": "1"])
        defer { bridge.stop() }
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await pairAndWait(app, bridge)
        let s = try await app.createSession(in: bridge.workspace, modeId: nil, modelId: nil)

        let turn = Task { await s.send(text: "ask me", attachments: []) }
        try await waitUntil("unknown request") { app.pendingRequests(for: s.id).contains { $0.method == "session/elicitation" } }
        let request = app.pendingRequests(for: s.id).first { $0.method == "session/elicitation" }!
        XCTAssertNil(request.permission)
        await app.dismiss(request)
        try await waitUntil("agent continued") { texts(s, .agent).contains("elicitation:declined") }
        try await approve(app, s, "allow")
        await turn.value
        XCTAssertEqual(s.lastStopReason, .endTurn)
    }

    @MainActor
    func testLateClientPromptAndResultResumeAfterAckTimeout() async throws {
        // A tiny local HTTP server that returns 502 on session/prompt, then emits
        // client_prompt and rpc_result over SSE only when triggered by the test.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agm-ack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("stub.mjs")
        let token = "ack-test-token-" + String(repeating: "a", count: 35)
        let js = """
            import { createServer } from 'node:http';
            let sse = null;
            let seq = 0;
            let lastReqId = null;
            const info = {
              bridge: { name: 'ack-stub', version: '0.2.3', protocolVersion: 1, epoch: 'ep1', lastEventId: null, connectedClients: 1 },
              agent: { state: 'ready', restarts: 0, agentInfo: { name: 'stub', version: '1' }, initialize: null },
              workspaces: [{ path: '/tmp/ws', name: 'ws' }],
              pendingAgentRequests: [],
            };
            const sendEvent = (kind, data) => {
              if (!sse) return;
              seq += 1;
              sse.write(`id: ep1:${seq}\\ndata: ${JSON.stringify({ kind, ts: new Date().toISOString(), data })}\\n\\n`);
            };
            const srv = createServer(async (req, res) => {
              const chunks = [];
              for await (const c of req) chunks.push(c);
              const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
              if (req.url === '/v1/info') {
                res.writeHead(200, { 'content-type': 'application/json' });
                res.end(JSON.stringify(info));
              } else if (req.url.startsWith('/v1/events')) {
                res.writeHead(200, { 'content-type': 'text/event-stream' });
                res.write(`event: hello\\ndata: ${JSON.stringify(info)}\\n\\n`);
                sse = res;
              } else if (req.url === '/v1/rpc' && body.method === 'session/list') {
                res.writeHead(200, { 'content-type': 'application/json' });
                res.end(JSON.stringify({ result: { sessions: [] } }));
              } else if (req.url === '/v1/rpc' && body.method === 'session/new') {
                res.writeHead(200, { 'content-type': 'application/json' });
                res.end(JSON.stringify({ result: { sessionId: 's-ack' } }));
              } else if (req.url === '/v1/rpc' && body.method === 'session/prompt') {
                lastReqId = body.requestId;
                res.writeHead(502, { 'content-type': 'application/json' });
                res.end(JSON.stringify({ error: { code: 'bad_gateway', message: 'proxy timeout' } }));
              } else if (req.url === '/test/prompt') {
                sendEvent('client_prompt', { requestId: lastReqId, sessionId: 's-ack', prompt: [{ type: 'text', text: 'delayed' }] });
                res.writeHead(200); res.end('ok');
              } else if (req.url === '/test/result') {
                sendEvent('rpc_result', { requestId: lastReqId, method: 'session/prompt', sessionId: 's-ack', result: { stopReason: 'end_turn' } });
                res.writeHead(200); res.end('ok');
              } else {
                res.writeHead(404); res.end();
              }
            });
            srv.listen(0, '127.0.0.1', () => process.stdout.write(`PORT=${srv.address().port}\\n`));
            """
        try js.write(to: script, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: BridgeProcess.nodePath())
        proc.arguments = [script.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
        }
        var buf = ""
        let port: Int = try {
            while !buf.contains("\n") {
                let d = pipe.fileHandleForReading.availableData
                if d.isEmpty { break }
                buf += String(decoding: d, as: UTF8.self)
            }
            guard let p = buf.split(separator: "=").last?.trimmingCharacters(in: .whitespacesAndNewlines), let n = Int(p) else {
                throw TimedOut(what: "stub port: \(buf)")
            }
            return n
        }()

        let base = URL(string: "http://127.0.0.1:\(port)")!
        let (app, _) = makeApp()
        defer { app.disconnect() }
        try await app.pair(with: PairingLink(url: base, token: token, name: nil))
        try await waitUntil("live") { app.connection == .live }
        let s = try await app.createSession(in: "/tmp/ws", modeId: nil, modelId: nil)
        s.acknowledgementWait = .milliseconds(100)

        await s.send(text: "delayed", attachments: [])
        XCTAssertFalse(s.isRunning)
        XCTAssertEqual(s.lastError, "Could not reach your computer. The message may not have been sent.")

        // Late client_prompt must resume running and clear the timeout warning.
        _ = try await URLSession.shared.data(from: base.appendingPathComponent("test/prompt"))
        try await waitUntil("resumed after late client_prompt") { s.isRunning && s.lastError == nil }

        // Late rpc_result must settle the turn and record stopReason.
        _ = try await URLSession.shared.data(from: base.appendingPathComponent("test/result"))
        try await waitUntil("finished after late rpc_result") { !s.isRunning && s.lastStopReason == .endTurn && s.lastError == nil }
    }
}
