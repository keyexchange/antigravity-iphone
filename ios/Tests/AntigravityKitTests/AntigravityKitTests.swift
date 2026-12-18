// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import AntigravityKit

/// Lines captured from a real Antigravity ACP Server 1.5.30 session.
private func captureLines() throws -> [JSONValue] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AntigravityKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // ios
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("bridge/test/fixtures/acp-capture.jsonl")
    let text = try String(contentsOf: url, encoding: .utf8)
    return try text.split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
}

final class ACPDecodingTests: XCTestCase {
    func testEveryCapturedUpdateDecodesToAKnownCase() throws {
        let updates = try captureLines().compactMap { $0["params"]?["update"] }
        XCTAssertGreaterThan(updates.count, 10)
        for raw in updates {
            let u = try raw.decode(SessionUpdate.self)
            if case .unknown(let kind, _) = u { XCTFail("unmodelled update kind: \(kind)") }
        }
    }

    func testInitializeAndNewSessionResultsDecode() throws {
        let lines = try captureLines()
        let initRaw = try XCTUnwrap(lines.first { $0["id"]?.intValue == 1 }?["result"])
        let initResult = try initRaw.decode(InitializeResult.self)
        XCTAssertEqual(initResult.protocolVersion, 1)
        XCTAssertEqual(initResult.agentInfo?.name, "Antigravity ACP Server")
        XCTAssertEqual(initResult.agentCapabilities?.loadSession, true)
        XCTAssertEqual(initResult.agentCapabilities?.promptCapabilities?.image, true)
        XCTAssertTrue(initResult.supportsSession("list"))
        XCTAssertTrue(initResult.supportsSession("fork"))
        XCTAssertFalse(initResult.supportsSession("teleport"))

        let newRaw = try XCTUnwrap(lines.first { $0["id"]?.intValue == 2 }?["result"])
        let created = try newRaw.decode(NewSessionResult.self)
        XCTAssertFalse(created.sessionId.isEmpty)
        XCTAssertEqual(created.modes?.availableModes.map(\.id), ["default", "accept-edits", "auto", "plan"])
        XCTAssertTrue(created.models?.availableModels.contains { $0.modelId == "auto" } ?? false)
    }

    func testPermissionRequestDecodes() throws {
        let raw = try XCTUnwrap(try captureLines().first { $0["method"]?.stringValue == "session/request_permission" })
        let req = try XCTUnwrap(raw["params"]).decode(PermissionRequest.self)
        XCTAssertEqual(req.options.map(\.optionId), ["allow", "deny"])
        XCTAssertTrue(req.options[0].isAllow)
        XCTAssertFalse(req.options[1].isAllow)
        XCTAssertEqual(req.toolCall.kind, .execute)
        XCTAssertEqual(req.toolCall.name, "run_command")
    }

    func testUsageUpdateReadsAntigravityTurnUsage() throws {
        let raw: JSONValue = [
            "sessionUpdate": "usage_update", "used": 30670, "size": 1_048_576,
            "_meta": ["antigravity": ["turnUsage": ["inputTokens": 10, "outputTokens": 2, "totalTokens": 12]]],
        ]
        guard case .usage(let used, let size, let turn) = try raw.decode(SessionUpdate.self) else { return XCTFail() }
        XCTAssertEqual(used, 30670)
        XCTAssertEqual(size, 1_048_576)
        XCTAssertEqual(turn?.totalTokens, 12)
    }

    func testUnknownKindsAreKeptNotDropped() throws {
        let raw: JSONValue = ["sessionUpdate": "future_thing", "x": 1]
        guard case .unknown(let kind, let payload) = try raw.decode(SessionUpdate.self) else { return XCTFail() }
        XCTAssertEqual(kind, "future_thing")
        XCTAssertEqual(payload["x"]?.intValue, 1)
    }

    func testContentBlocksRoundTrip() throws {
        let blocks: [ContentBlock] = [
            .text("hi"), .image(data: "AAAA", mimeType: "image/png", uri: nil), .audio(data: "BB", mimeType: "audio/wav"),
            .resourceLink(uri: "file:///a.swift", name: "a.swift", title: nil, mimeType: "text/x-swift", size: 12),
            .resource(ResourceContents(uri: "file:///b.txt", mimeType: "text/plain", text: "body")),
        ]
        let data = try JSONEncoder().encode(blocks)
        XCTAssertEqual(try JSONDecoder().decode([ContentBlock].self, from: data), blocks)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(json[0]?["type"]?.stringValue, "text")
        XCTAssertEqual(json[3]?["type"]?.stringValue, "resource_link")
    }

    func testToolCallContentDiffAndTerminal() throws {
        let raw: JSONValue = [
            ["type": "diff", "path": "/a.txt", "oldText": "a", "newText": "b"],
            ["type": "terminal", "terminalId": "t1"],
            ["type": "content", "content": ["type": "text", "text": "out"]],
        ]
        let items = try raw.decode([ToolCallContent].self)
        XCTAssertEqual(items[0], .diff(path: "/a.txt", oldText: "a", newText: "b"))
        XCTAssertEqual(items[1], .terminal(terminalId: "t1"))
        XCTAssertEqual(items[2], .content(.text("out")))
    }

    func testUnknownEnumValuesFallBack() throws {
        XCTAssertEqual(try JSONValue.string("weird").decode(ToolKind.self), .other)
        XCTAssertEqual(try JSONValue.string("weird").decode(ToolCallStatus.self), .pending)
        XCTAssertEqual(try JSONValue.string("weird").decode(StopReason.self), .unknown)
    }
}

final class TranscriptTests: XCTestCase {
    func testReplayingTheCaptureBuildsTheExpectedTranscript() throws {
        var t = Transcript()
        for raw in try captureLines().compactMap({ $0["params"]?["update"] }) {
            t.apply(try raw.decode(SessionUpdate.self))
        }
        XCTAssertEqual(t.title, "Run Shell Command Probe")
        XCTAssertEqual(t.toolCalls.count, 1)
        let call = try XCTUnwrap(t.toolCalls.values.first)
        XCTAssertEqual(call.status, .completed)
        XCTAssertEqual(call.kind, .execute)
        XCTAssertEqual(call.rawOutput?["exit_code"]?.intValue, 0)
        XCTAssertEqual(call.content.first, .content(.text("Command exited with code 0.\n\nNo output from the command.")))
        XCTAssertFalse(t.commands.isEmpty)
        XCTAssertEqual(t.contextSize, 1_048_576)
        XCTAssertNotNil(t.lastTurnUsage?.totalTokens)
        XCTAssertEqual(t.currentModelId, "model-fast")
        // Two agent messages with different message ids stay separate.
        let agentTexts = t.entries.compactMap { e -> String? in
            if case .message(_, let m) = e, m.role == .agent { return m.text }
            return nil
        }
        XCTAssertEqual(agentTexts, ["done", "\n\ndone"])
    }

    func testStreamingChunksCoalesceIntoOneMessage() {
        var t = Transcript()
        t.apply(.agentMessageChunk(.text("Hel"), messageId: "m1"))
        t.apply(.agentMessageChunk(.text("lo"), messageId: "m1"))
        t.apply(.agentThoughtChunk(.text("hmm"), messageId: nil))
        t.apply(.agentMessageChunk(.text("Next"), messageId: "m2"))
        t.apply(.agentMessageChunk(.text("!"), messageId: "m3"))
        let texts = t.entries.compactMap { e -> String? in
            if case .message(_, let m) = e { return "\(m.role.rawValue):\(m.text)" }
            return nil
        }
        XCTAssertEqual(texts, ["agent:Hello", "thought:hmm", "agent:Next", "agent:!"])
    }

    func testToolCallUpdatesMergeFieldByField() {
        var t = Transcript()
        t.apply(.toolCall(ToolCallFields(toolCallId: "c1", title: "Edit a.swift", kind: .edit, status: .pending)))
        t.apply(.toolCallUpdate(ToolCallFields(toolCallId: "c1", status: .inProgress)))
        t.apply(
            .toolCallUpdate(
                ToolCallFields(toolCallId: "c1", status: .completed, content: [.diff(path: "/a.swift", oldText: "x", newText: "y")])))
        let c = t.toolCalls["c1"]!
        XCTAssertEqual(c.title, "Edit a.swift")
        XCTAssertEqual(c.kind, .edit)
        XCTAssertEqual(c.status, .completed)
        XCTAssertEqual(c.content.count, 1)
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertTrue(t.pendingToolCalls.isEmpty)
    }

    func testUpdateForUnseenToolCallStillShows() {
        var t = Transcript()
        t.apply(.toolCallUpdate(ToolCallFields(toolCallId: "late", status: .inProgress)))
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertEqual(t.toolCalls["late"]?.title, "Tool call")
        XCTAssertEqual(t.pendingToolCalls.count, 1)
    }

    func testModeModelPlanAndReset() {
        var t = Transcript()
        t.setInitial(
            modes: SessionModeState(currentModeId: "default", availableModes: [SessionMode(id: "plan", name: "Plan", description: nil)]),
            models: SessionModelState(currentModelId: "auto", availableModels: []), configOptions: nil)
        t.apply(.currentMode("plan"))
        XCTAssertEqual(t.currentModeId, "plan")
        XCTAssertEqual(t.currentModelId, "auto")
        t.apply(.plan([PlanEntry(content: "Step", priority: .high, status: .inProgress)]))
        XCTAssertEqual(t.plan.count, 1)
        t.appendUserPrompt([.text("hi")])
        t.resetHistory()
        XCTAssertTrue(t.entries.isEmpty)
        XCTAssertTrue(t.plan.isEmpty)
        XCTAssertEqual(t.currentModeId, "plan")
    }

    func testContextFraction() {
        var t = Transcript()
        XCTAssertNil(t.contextFraction)
        t.apply(.usage(used: 250, size: 1000, turn: nil))
        XCTAssertEqual(t.contextFraction, 0.25)
    }
}

final class SSEParserTests: XCTestCase {
    private func parse(_ text: String, lastEventId: String? = nil) -> ([SSEMessage], SSEParser) {
        var splitter = LineSplitter()
        var parser = SSEParser(lastEventId: lastEventId)
        var out: [SSEMessage] = []
        for byte in Array(text.utf8) {
            if let line = splitter.push(byte), let m = parser.feed(line: line) { out.append(m) }
        }
        return (out, parser)
    }

    func testBridgeFramesParse() {
        let (msgs, parser) = parse("retry: 3000\nevent: hello\ndata: {\"a\":1}\n\n: ping\n\nid: ep:1\ndata: {\"kind\":\"x\"}\n\n")
        XCTAssertEqual(msgs.count, 2)
        XCTAssertEqual(msgs[0].event, "hello")
        XCTAssertNil(msgs[0].id)
        XCTAssertEqual(msgs[1].event, "message")
        XCTAssertEqual(msgs[1].id, "ep:1")
        XCTAssertEqual(parser.lastEventId, "ep:1")
        XCTAssertEqual(parser.retryMilliseconds, 3000)
    }

    func testMultilineDataCRLFAndNoSpace() {
        let (msgs, _) = parse("data:a\r\ndata: b\r\n\r\ndata\n\n")
        XCTAssertEqual(msgs.map(\.data), ["a\nb", ""])
    }

    func testEventWithoutDataIsNotDispatchedButIdSticks() {
        let (msgs, parser) = parse("id: e:5\n\n")
        XCTAssertTrue(msgs.isEmpty)
        XCTAssertEqual(parser.lastEventId, "e:5")
    }

    func testMessagesWithoutTheirOwnIdHaveNoId() {
        // The stream's last event id carries over, but a message's own id does not.
        let (msgs, parser) = parse("id: e:5\ndata: a\n\ndata: b\n\n")
        XCTAssertEqual(msgs.map(\.id), ["e:5", nil])
        XCTAssertEqual(parser.lastEventId, "e:5")
    }

    func testHelloAfterReconnectHasNoId() {
        // Regression: a parser seeded with the last id used to stamp it on hello,
        // so the app dropped hello as already seen.
        let (msgs, parser) = parse("retry: 3000\nevent: hello\ndata: {}\n\n", lastEventId: "e:5")
        XCTAssertEqual(msgs.count, 1)
        XCTAssertNil(msgs[0].id)
        XCTAssertEqual(parser.lastEventId, "e:5")
    }

    func testBareCRLineEndings() {
        let (msgs, _) = parse("data: x\r\rdata: y\r\r")
        XCTAssertEqual(msgs.map(\.data), ["x", "y"])
    }

    func testUTF8SplitAcrossBytes() {
        let (msgs, _) = parse("data: café ✓\n\n")
        XCTAssertEqual(msgs.first?.data, "café ✓")
    }
}

final class BridgeEventTests: XCTestCase {
    func testDecodesEveryEnvelopeKind() throws {
        let note = try BridgeEventDecoder.decode(
            event: "message",
            data: #"{"kind":"notification","ts":"t","data":{"method":"session/update","replayFor":"load-1","params":{"sessionId":"s1","update":{"sessionUpdate":"current_mode_update","currentModeId":"plan"}}}}"#
        )
        guard case .notification(let sid, let update, _, _, let replayFor) = note else { return XCTFail() }
        XCTAssertEqual(sid, "s1")
        XCTAssertEqual(update, .currentMode("plan"))
        XCTAssertEqual(replayFor, "load-1")

        let req = try BridgeEventDecoder.decode(
            event: "message",
            data: #"{"kind":"agent_request","data":{"id":"2","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"c","title":"ls"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"}]}}}"#
        )
        guard case .agentRequest(let pending) = req else { return XCTFail() }
        XCTAssertEqual(pending.key, "\"2\"")
        XCTAssertEqual(pending.permission?.options.first?.optionId, "allow")

        let result = try BridgeEventDecoder.decode(
            event: "message",
            data: #"{"kind":"rpc_result","data":{"requestId":"r1","method":"session/prompt","sessionId":"s1","error":{"code":-32099,"message":"agent process exited"}}}"#
        )
        guard case .rpcResult(let rid, let method, _, _, let error) = result else { return XCTFail() }
        XCTAssertEqual(rid, "r1")
        XCTAssertEqual(method, "session/prompt")
        XCTAssertEqual(error?.numericCode, -32099)

        let gap = try BridgeEventDecoder.decode(event: "replay_gap", data: #"{"reason":"bridge_restarted"}"#)
        guard case .replayGap(let reason) = gap else { return XCTFail() }
        XCTAssertEqual(reason, "bridge_restarted")

        let prompt = try BridgeEventDecoder.decode(
            event: "message", data: #"{"kind":"client_prompt","data":{"requestId":"r9","sessionId":"s1","prompt":[{"type":"text","text":"hi"}],"client":"ipad"}}"#)
        guard case .clientPrompt(_, _, let blocks, let client) = prompt else { return XCTFail() }
        XCTAssertEqual(blocks, [.text("hi")])
        XCTAssertEqual(client, "ipad")

        let other = try BridgeEventDecoder.decode(event: "message", data: #"{"kind":"brand_new","data":{"x":1}}"#)
        guard case .unknown(let kind, _) = other else { return XCTFail() }
        XCTAssertEqual(kind, "brand_new")
    }

    func testOneMalformedEntryDoesNotBreakHello() throws {
        let hello = try BridgeEventDecoder.decode(
            event: "hello",
            data: #"{"bridge":{"name":"mac","version":"0.2.1","protocolVersion":1,"epoch":"abc"},"agent":{"state":"ready","initialize":{"protocolVersion":1,"authMethods":[{"id":"x"}]}},"workspaces":[{"path":"/w","name":"w"},42],"pendingAgentRequests":[{"id":"a"},"junk",{"id":"b","method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"t"},"options":[{"optionId":"o","name":"Maybe","kind":"ask_later"}]}}]}"#
        )
        guard case .hello(let info) = hello else { return XCTFail() }
        XCTAssertEqual(info.workspaces.map(\.path), ["/w"])
        XCTAssertEqual(info.pendingAgentRequests.map(\.key), ["\"a\"", "\"b\""])
        XCTAssertEqual(info.pendingAgentRequests[0].params, .null)
        XCTAssertEqual(info.pendingAgentRequests[1].permission?.options.first?.kind, .other)
        XCTAssertEqual(info.agent.initialize?.authMethods?.first?.displayName, "x")
    }

    func testHelloDecodesBridgeInfo() throws {
        let hello = try BridgeEventDecoder.decode(
            event: "hello",
            data: #"{"bridge":{"name":"mac","version":"0.1.0","protocolVersion":1,"epoch":"abc","lastEventId":null,"connectedClients":0},"agent":{"state":"ready","restarts":0,"agentInfo":{"name":"Antigravity ACP Server","version":"1.5.30"},"initialize":null},"workspaces":[{"path":"/Users/dev/p","name":"p"}],"pendingAgentRequests":[]}"#
        )
        guard case .hello(let info) = hello else { return XCTFail() }
        XCTAssertEqual(info.bridge.epoch, "abc")
        XCTAssertEqual(info.agent.agentInfo?.version, "1.5.30")
        XCTAssertEqual(info.workspaces.first?.name, "p")
    }
}

final class PairingAndPolicyTests: XCTestCase {
    let token = String(repeating: "a", count: 43)

    func testParsesTheLinkTheBridgePrints() throws {
        let link = try PairingLink.parse("agm://pair?u=https%3A%2F%2Fmac.example.ts.net&t=\(token)&n=My+Mac")
        XCTAssertEqual(link.url.absoluteString, "https://mac.example.ts.net")
        XCTAssertEqual(link.token, token)
        XCTAssertEqual(link.name, "My Mac")
    }

    func testRejectsBadLinks() {
        XCTAssertThrowsError(try PairingLink.parse("https://x")) { XCTAssertEqual($0 as? PairingLink.ParseError, .notAPairingLink) }
        XCTAssertThrowsError(try PairingLink.parse("agm://pair?t=\(token)")) { XCTAssertEqual($0 as? PairingLink.ParseError, .missingURL) }
        XCTAssertThrowsError(try PairingLink.parse("agm://pair?u=ftp%3A%2F%2Fx&t=\(token)")) {
            XCTAssertEqual($0 as? PairingLink.ParseError, .invalidURL)
        }
        XCTAssertThrowsError(try PairingLink.parse("agm://pair?u=https%3A%2F%2Fx")) { XCTAssertEqual($0 as? PairingLink.ParseError, .missingToken) }
        XCTAssertThrowsError(try PairingLink.parse("agm://pair?u=https%3A%2F%2Fx&t=short")) {
            XCTAssertEqual($0 as? PairingLink.ParseError, .tokenTooShort)
        }
    }

    func testBackoffGrowsAndCaps() {
        let p = ConnectionPolicy(base: 1, cap: 30)
        XCTAssertEqual(p.delay(forAttempt: 0, jitter: 0), 1)
        XCTAssertEqual(p.delay(forAttempt: 3, jitter: 0), 8)
        XCTAssertEqual(p.delay(forAttempt: 20, jitter: 0), 30)
        XCTAssertEqual(p.delay(forAttempt: 1, jitter: 0.2), 2.4, accuracy: 0.0001)
    }

    func testEventIDOrdering() {
        XCTAssertTrue(EventID.isNew("e:5", after: nil))
        XCTAssertTrue(EventID.isNew("e:5", after: "e:4"))
        XCTAssertFalse(EventID.isNew("e:4", after: "e:5"))
        XCTAssertFalse(EventID.isNew("e:5", after: "e:5"))
        XCTAssertTrue(EventID.isNew("f:1", after: "e:9"), "a new epoch means the bridge restarted")
        XCTAssertTrue(EventID.isNew("garbage", after: "e:1"))
        XCTAssertTrue(EventID.isNew("e:10", after: "e:9"), "compares numbers, not strings")
    }

    func testJSONValueRoundTripsIntegersExactly() throws {
        let v: JSONValue = ["id": 7, "f": 1.5, "s": "x", "n": nil, "b": true, "a": [1, 2]]
        XCTAssertEqual(v.jsonString(), #"{"a":[1,2],"b":true,"f":1.5,"id":7,"n":null,"s":"x"}"#)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data(v.jsonString().utf8)), v)
    }
}

final class LineDiffTests: XCTestCase {
    func testMarksAddedRemovedAndSameLines() {
        let lines = LineDiff.compute(old: "a\nb\nc", new: "a\nB\nc\nd")
        XCTAssertEqual(lines.map(\.kind), [.same, .removed, .added, .same, .added])
        XCTAssertEqual(lines.map(\.text), ["a", "b", "B", "c", "d"])
    }

    func testNewAndDeletedFiles() {
        XCTAssertEqual(LineDiff.compute(old: "", new: "x\ny").map(\.kind), [.added, .added])
        XCTAssertEqual(LineDiff.compute(old: "x\ny", new: "").map(\.kind), [.removed, .removed])
        XCTAssertTrue(LineDiff.compute(old: "", new: "").isEmpty)
    }

    func testHugeInputsFallBackToAddedOnly() {
        let big = (0..<1000).map(String.init).joined(separator: "\n")
        let lines = LineDiff.compute(old: big, new: big + "\nextra")
        XCTAssertEqual(lines.count, 1001)
        XCTAssertTrue(lines.allSatisfy { $0.kind == .added })
    }

    func testManualPairingValidationAndEmptyHost() throws {
        let tok = String(repeating: "a", count: 32)
        let ok = try PairingLink.manual(url: "  https://mac.example.ts.net \n", token: " \(tok)\n", name: "  Mac  ")
        XCTAssertEqual(ok.url.absoluteString, "https://mac.example.ts.net")
        XCTAssertEqual(ok.token, tok)
        XCTAssertEqual(ok.name, "Mac")
        XCTAssertNil(try PairingLink.manual(url: "http://127.0.0.1:8787", token: tok, name: "   ").name)
        XCTAssertThrowsError(try PairingLink.manual(url: "ftp://mac.example", token: tok, name: nil))
        XCTAssertThrowsError(try PairingLink.manual(url: "file:///etc/passwd", token: tok, name: nil))
        XCTAssertThrowsError(try PairingLink.manual(url: "https:///no-host", token: tok, name: nil))
        XCTAssertThrowsError(try PairingLink.parse("agm://pair?u=https%3A%2F%2F%2Ffoo&t=\(tok)"))
        XCTAssertThrowsError(try PairingLink.manual(url: "https://mac.example", token: String(repeating: " ", count: 40), name: nil))
        XCTAssertThrowsError(try PairingLink.manual(url: "https://mac.example", token: String(repeating: "a", count: 20) + " " + String(repeating: "b", count: 20), name: nil))
    }

    func testTranscriptClampsNegativeContextAndReadsModelCategory() {
        var t = Transcript()
        t.apply(.usage(used: -10, size: 100, turn: nil))
        XCTAssertEqual(t.contextFraction, 0)
        t.apply(.usage(used: 200, size: 100, turn: nil))
        XCTAssertEqual(t.contextFraction, 1)
    }
}
