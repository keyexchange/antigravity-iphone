// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

// Types for the agm-bridge HTTP protocol (docs/PROTOCOL.md).

public struct BridgeWorkspace: Codable, Hashable, Sendable, Identifiable {
    public var path: String
    public var name: String
    public var id: String { path }
}

public struct PendingAgentRequest: Codable, Hashable, Sendable, Identifiable {
    public var id: JSONValue
    public var method: String
    public var params: JSONValue
    public var receivedAt: String?

    public init(id: JSONValue, method: String, params: JSONValue, receivedAt: String?) {
        self.id = id
        self.method = method
        self.params = params
        self.receivedAt = receivedAt
    }

    private enum CodingKeys: String, CodingKey { case id, method, params, receivedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(JSONValue.self, forKey: .id)
        method = (try? c.decode(String.self, forKey: .method)) ?? ""
        params = (try? c.decode(JSONValue.self, forKey: .params)) ?? .null
        receivedAt = try? c.decode(String.self, forKey: .receivedAt)
    }

    public var sessionId: String? { params["sessionId"]?.stringValue }

    /// Stable string key for an id that may be a number or a string.
    public var key: String { id.jsonString() }

    public var permission: PermissionRequest? {
        guard method == "session/request_permission" else { return nil }
        return try? params.decode(PermissionRequest.self)
    }
}

public struct AgentStatus: Codable, Hashable, Sendable {
    public var state: String
    public var restarts: Int?
    public var startedAt: String?
    public var agentInfo: AgentInfo?

    public init(state: String, restarts: Int?, startedAt: String?, agentInfo: AgentInfo?) {
        self.state = state
        self.restarts = restarts
        self.startedAt = startedAt
        self.agentInfo = agentInfo
    }
}

public struct BridgeInfo: Decodable, Sendable {
    public struct Bridge: Decodable, Sendable {
        public var name: String
        public var version: String
        public var protocolVersion: Int
        public var epoch: String
        public var lastEventId: String?
        public var connectedClients: Int?
    }
    public struct Agent: Decodable, Sendable {
        public var state: String
        public var restarts: Int?
        public var agentInfo: AgentInfo?
        public var initialize: InitializeResult?

        private enum CodingKeys: String, CodingKey { case state, restarts, agentInfo, initialize }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            state = try c.decode(String.self, forKey: .state)
            restarts = try? c.decode(Int.self, forKey: .restarts)
            agentInfo = try? c.decode(AgentInfo.self, forKey: .agentInfo)
            initialize = try? c.decode(InitializeResult.self, forKey: .initialize)
        }
    }
    public var bridge: Bridge
    public var agent: Agent
    public var workspaces: [BridgeWorkspace]
    public var pendingAgentRequests: [PendingAgentRequest]

    private enum CodingKeys: String, CodingKey { case bridge, agent, workspaces, pendingAgentRequests }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bridge = try c.decode(Bridge.self, forKey: .bridge)
        agent = try c.decode(Agent.self, forKey: .agent)
        // One malformed entry must not hide the rest.
        workspaces = ((try? c.decode([Lossy<BridgeWorkspace>].self, forKey: .workspaces)) ?? []).compactMap(\.value)
        pendingAgentRequests = ((try? c.decode([Lossy<PendingAgentRequest>].self, forKey: .pendingAgentRequests)) ?? []).compactMap(\.value)
    }
}

/// Decodes an element if it can, and yields nil instead of failing the array.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// One event from `GET /v1/events`.
public enum BridgeEvent: Sendable {
    /// Sent first on every connection (not replayable).
    case hello(BridgeInfo)
    /// The bridge could not replay everything since `Last-Event-ID`.
    case replayGap(reason: String)
    case agentState(AgentStatus)
    /// `replayFor` is set when the update is history replayed by a `session/load`
    /// (its value is the request id of that load).
    case notification(sessionId: String?, update: SessionUpdate?, method: String, params: JSONValue, replayFor: String?)
    case agentRequest(PendingAgentRequest)
    case agentRequestResolved(id: JSONValue, method: String, sessionId: String?, client: String?)
    case agentRequestsCleared(ids: [JSONValue])
    case clientPrompt(requestId: String?, sessionId: String?, prompt: [ContentBlock], client: String?)
    case rpcResult(requestId: String?, method: String, sessionId: String?, result: JSONValue?, error: RPCErrorBody?)
    case unknown(kind: String, data: JSONValue)
}

public struct RPCErrorBody: Codable, Hashable, Sendable, Error {
    public var code: JSONValue
    public var message: String
    public var data: JSONValue?

    public var numericCode: Int? { code.intValue }
}

public enum BridgeEventDecoder {
    /// Decodes one SSE message into a `BridgeEvent`.
    public static func decode(event: String, data: String) throws -> BridgeEvent {
        let bytes = Data(data.utf8)
        let decoder = JSONDecoder()
        switch event {
        case "hello":
            return .hello(try decoder.decode(BridgeInfo.self, from: bytes))
        case "replay_gap":
            let v = try decoder.decode(JSONValue.self, from: bytes)
            return .replayGap(reason: v["reason"]?.stringValue ?? "unknown")
        default:
            break
        }
        let envelope = try decoder.decode(JSONValue.self, from: bytes)
        let kind = envelope["kind"]?.stringValue ?? ""
        let d = envelope["data"] ?? .null
        switch kind {
        case "agent_state":
            return .agentState(try d.decode(AgentStatus.self))
        case "notification":
            let method = d["method"]?.stringValue ?? ""
            let params = d["params"] ?? .null
            var update: SessionUpdate?
            if method == "session/update", let u = params["update"] {
                update = try? u.decode(SessionUpdate.self)
            }
            return .notification(
                sessionId: params["sessionId"]?.stringValue, update: update, method: method, params: params,
                replayFor: d["replayFor"]?.stringValue)
        case "agent_request":
            return .agentRequest(try d.decode(PendingAgentRequest.self))
        case "agent_request_resolved":
            return .agentRequestResolved(
                id: d["id"] ?? .null, method: d["method"]?.stringValue ?? "", sessionId: d["sessionId"]?.stringValue,
                client: d["client"]?.stringValue)
        case "agent_requests_cleared":
            return .agentRequestsCleared(ids: d["ids"]?.arrayValue ?? [])
        case "client_prompt":
            let prompt = (try? (d["prompt"] ?? .array([])).decode([ContentBlock].self)) ?? []
            return .clientPrompt(
                requestId: d["requestId"]?.stringValue, sessionId: d["sessionId"]?.stringValue, prompt: prompt,
                client: d["client"]?.stringValue)
        case "rpc_result":
            let err = try d["error"].flatMap { $0.isNull ? nil : try $0.decode(RPCErrorBody.self) }
            return .rpcResult(
                requestId: d["requestId"]?.stringValue, method: d["method"]?.stringValue ?? "",
                sessionId: d["sessionId"]?.stringValue, result: d["result"], error: err)
        default:
            return .unknown(kind: kind, data: d)
        }
    }
}

/// Bridge event ids have the form `<epoch>:<seq>`.
public enum EventID {
    /// True when the event `id` has not been handled yet, given the last
    /// handled id. Ids from a different epoch (the bridge restarted) and
    /// malformed ids are always new; within one epoch only a higher sequence
    /// number is new. Used to drop duplicates when a stream is restarted.
    public static func isNew(_ id: String, after last: String?) -> Bool {
        guard let last else { return true }
        let a = last.split(separator: ":", maxSplits: 1)
        let b = id.split(separator: ":", maxSplits: 1)
        guard a.count == 2, b.count == 2, a[0] == b[0], let la = Int(a[1]), let lb = Int(b[1]) else { return true }
        return lb > la
    }
}

/// A parsed `agm://pair?u=<url>&t=<token>&n=<name>` link.
public struct PairingLink: Hashable, Sendable {
    public var url: URL
    public var token: String
    public var name: String?

    public enum ParseError: Error, Equatable {
        case notAPairingLink, missingURL, invalidURL, missingToken, tokenTooShort
    }

    public init(url: URL, token: String, name: String?) {
        self.url = url
        self.token = token
        self.name = name
    }

    public static func parse(_ text: String) throws -> PairingLink {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed), comps.scheme?.lowercased() == "agm", comps.host == "pair" else {
            throw ParseError.notAPairingLink
        }
        // The bridge builds links with WHATWG URLSearchParams, which encodes a
        // space as "+". URLComponents does not decode "+", so decode it here.
        let items = comps.percentEncodedQueryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value?
                .replacingOccurrences(of: "+", with: "%20")
                .removingPercentEncoding
        }
        guard let rawURL = value("u"), !rawURL.isEmpty else { throw ParseError.missingURL }
        guard let token = value("t"), !token.isEmpty else { throw ParseError.missingToken }
        return try validate(url: rawURL, token: token, name: value("n"))
    }

    /// Validates a manually entered bridge URL, token, and optional display name.
    public static func manual(url rawURL: String, token rawToken: String, name rawName: String?) throws -> PairingLink {
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { throw ParseError.missingURL }
        let trimmedToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw ParseError.missingToken }
        let trimmedName = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try validate(url: trimmedURL, token: trimmedToken, name: trimmedName)
    }

    private static func validate(url rawURL: String, token: String, name: String?) throws -> PairingLink {
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
            let host = url.host, !host.isEmpty
        else { throw ParseError.invalidURL }
        guard token.count >= 32, !token.contains(where: \.isWhitespace) else { throw ParseError.tokenTooShort }
        let cleanName = name.flatMap { $0.isEmpty ? nil : $0 }
        return PairingLink(url: url, token: token, name: cleanName)
    }
}
