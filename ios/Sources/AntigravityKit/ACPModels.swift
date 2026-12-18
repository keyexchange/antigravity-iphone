// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

// Agent Client Protocol (ACP) v1 types used by the app. Field names follow the
// wire format exactly. Shapes were checked against Antigravity ACP Server
// 1.5.30 (see bridge/test/fixtures/acp-capture.jsonl).

// MARK: - Content

public struct ResourceContents: Codable, Hashable, Sendable {
    public var uri: String
    public var mimeType: String?
    public var text: String?
    public var blob: String?

    public init(uri: String, mimeType: String? = nil, text: String? = nil, blob: String? = nil) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
        self.blob = blob
    }
}

/// A block of content in a prompt, a message, or a tool result.
public enum ContentBlock: Hashable, Sendable {
    case text(String)
    case image(data: String, mimeType: String, uri: String?)
    case audio(data: String, mimeType: String)
    case resourceLink(uri: String, name: String, title: String?, mimeType: String?, size: Int?)
    case resource(ResourceContents)
    case unknown(JSONValue)

    /// Plain-text rendering used for previews and copy.
    public var plainText: String {
        switch self {
        case .text(let t): return t
        case .image: return "[image]"
        case .audio: return "[audio]"
        case .resourceLink(let uri, let name, let title, _, _): return title ?? (name.isEmpty ? uri : name)
        case .resource(let r): return r.text ?? r.uri
        case .unknown: return ""
        }
    }
}

extension ContentBlock: Codable {
    private enum Keys: String, CodingKey { case type, text, data, mimeType, uri, name, title, size, resource }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "text":
            self = .text(try c.decode(String.self, forKey: .text))
        case "image":
            self = .image(
                data: try c.decode(String.self, forKey: .data),
                mimeType: try c.decode(String.self, forKey: .mimeType),
                uri: try c.decodeIfPresent(String.self, forKey: .uri))
        case "audio":
            self = .audio(data: try c.decode(String.self, forKey: .data), mimeType: try c.decode(String.self, forKey: .mimeType))
        case "resource_link":
            self = .resourceLink(
                uri: try c.decode(String.self, forKey: .uri),
                name: (try c.decodeIfPresent(String.self, forKey: .name)) ?? "",
                title: try c.decodeIfPresent(String.self, forKey: .title),
                mimeType: try c.decodeIfPresent(String.self, forKey: .mimeType),
                size: try c.decodeIfPresent(Int.self, forKey: .size))
        case "resource":
            self = .resource(try c.decode(ResourceContents.self, forKey: .resource))
        default:
            self = .unknown(try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .text(let t):
            try c.encode("text", forKey: .type)
            try c.encode(t, forKey: .text)
        case .image(let data, let mime, let uri):
            try c.encode("image", forKey: .type)
            try c.encode(data, forKey: .data)
            try c.encode(mime, forKey: .mimeType)
            try c.encodeIfPresent(uri, forKey: .uri)
        case .audio(let data, let mime):
            try c.encode("audio", forKey: .type)
            try c.encode(data, forKey: .data)
            try c.encode(mime, forKey: .mimeType)
        case .resourceLink(let uri, let name, let title, let mime, let size):
            try c.encode("resource_link", forKey: .type)
            try c.encode(uri, forKey: .uri)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encodeIfPresent(mime, forKey: .mimeType)
            try c.encodeIfPresent(size, forKey: .size)
        case .resource(let r):
            try c.encode("resource", forKey: .type)
            try c.encode(r, forKey: .resource)
        case .unknown(let v):
            try v.encode(to: encoder)
        }
    }
}

// MARK: - Tool calls

public enum ToolCallStatus: String, Codable, Hashable, Sendable {
    case pending, inProgress = "in_progress", completed, failed

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ToolCallStatus(rawValue: raw) ?? .pending
    }
}

/// What a tool does, used to pick an icon. Unknown kinds map to `.other`.
public enum ToolKind: String, Codable, Hashable, Sendable {
    case read, edit, delete, move, search, execute, think, fetch, switchMode = "switch_mode", other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ToolKind(rawValue: raw) ?? .other
    }
}

public struct ToolCallLocation: Codable, Hashable, Sendable {
    public var path: String
    public var line: Int?
}

public enum ToolCallContent: Hashable, Sendable {
    case content(ContentBlock)
    case diff(path: String, oldText: String?, newText: String)
    case terminal(terminalId: String)
    case unknown(JSONValue)
}

extension ToolCallContent: Codable {
    private enum Keys: String, CodingKey { case type, content, path, oldText, newText, terminalId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch (try? c.decode(String.self, forKey: .type)) ?? "" {
        case "content":
            self = .content(try c.decode(ContentBlock.self, forKey: .content))
        case "diff":
            self = .diff(
                path: try c.decode(String.self, forKey: .path),
                oldText: try c.decodeIfPresent(String.self, forKey: .oldText),
                newText: try c.decode(String.self, forKey: .newText))
        case "terminal":
            self = .terminal(terminalId: try c.decode(String.self, forKey: .terminalId))
        default:
            self = .unknown(try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .content(let b):
            try c.encode("content", forKey: .type)
            try c.encode(b, forKey: .content)
        case .diff(let path, let old, let new):
            try c.encode("diff", forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(old, forKey: .oldText)
            try c.encode(new, forKey: .newText)
        case .terminal(let id):
            try c.encode("terminal", forKey: .type)
            try c.encode(id, forKey: .terminalId)
        case .unknown(let v):
            try v.encode(to: encoder)
        }
    }
}

/// Fields of a `tool_call` / `tool_call_update`. In an update every field is optional.
public struct ToolCallFields: Codable, Hashable, Sendable {
    public var toolCallId: String
    public var title: String?
    public var kind: ToolKind?
    public var status: ToolCallStatus?
    public var content: [ToolCallContent]?
    public var locations: [ToolCallLocation]?
    public var rawInput: JSONValue?
    public var rawOutput: JSONValue?
    /// Antigravity extension: the underlying tool name (e.g. `run_command`).
    public var name: String?

    public init(
        toolCallId: String, title: String? = nil, kind: ToolKind? = nil, status: ToolCallStatus? = nil,
        content: [ToolCallContent]? = nil, locations: [ToolCallLocation]? = nil, rawInput: JSONValue? = nil,
        rawOutput: JSONValue? = nil, name: String? = nil
    ) {
        self.toolCallId = toolCallId
        self.title = title
        self.kind = kind
        self.status = status
        self.content = content
        self.locations = locations
        self.rawInput = rawInput
        self.rawOutput = rawOutput
        self.name = name
    }
}

// MARK: - Plans, commands, modes, models, config

public struct PlanEntry: Codable, Hashable, Sendable {
    public enum Priority: String, Codable, Sendable { case high, medium, low }
    public enum Status: String, Codable, Sendable { case pending, inProgress = "in_progress", completed }
    public var content: String
    public var priority: Priority?
    public var status: Status
}

public struct AvailableCommand: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var description: String
    public var input: JSONValue?
    public var id: String { name }
}

public struct SessionMode: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var description: String?
}

public struct SessionModeState: Codable, Hashable, Sendable {
    public var currentModeId: String
    public var availableModes: [SessionMode]
}

public struct ModelInfo: Codable, Hashable, Sendable, Identifiable {
    public var modelId: String
    public var name: String
    public var description: String?
    public var id: String { modelId }
}

public struct SessionModelState: Codable, Hashable, Sendable {
    public var currentModelId: String
    public var availableModels: [ModelInfo]
}

public struct ConfigOptionChoice: Codable, Hashable, Sendable, Identifiable {
    public var value: String
    public var name: String
    public var description: String?
    public var id: String { value }
}

public struct ConfigOption: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var category: String?
    public var type: String
    public var currentValue: JSONValue?
    public var options: [ConfigOptionChoice]?
}

public struct TurnUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedReadTokens: Int?
    public var cachedWriteTokens: Int?
    public var thoughtTokens: Int?
    public var totalTokens: Int?
}

// MARK: - Session updates

public enum SessionUpdate: Hashable, Sendable {
    case userMessageChunk(ContentBlock, messageId: String?)
    case agentMessageChunk(ContentBlock, messageId: String?)
    case agentThoughtChunk(ContentBlock, messageId: String?)
    case toolCall(ToolCallFields)
    case toolCallUpdate(ToolCallFields)
    case plan([PlanEntry])
    case availableCommands([AvailableCommand])
    case currentMode(String)
    case configOptions([ConfigOption])
    case sessionInfo(title: String?, updatedAt: String?)
    /// Context window use: `used` of `size` tokens, plus Antigravity per-turn usage when present.
    case usage(used: Int, size: Int, turn: TurnUsage?)
    case unknown(kind: String, raw: JSONValue)
}

extension SessionUpdate: Decodable {
    private enum Keys: String, CodingKey {
        case sessionUpdate, content, messageId, entries, availableCommands, currentModeId, configOptions, title, updatedAt
        case used, size, _meta
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .sessionUpdate)
        switch kind {
        case "user_message_chunk":
            self = .userMessageChunk(try c.decode(ContentBlock.self, forKey: .content), messageId: try c.decodeIfPresent(String.self, forKey: .messageId))
        case "agent_message_chunk":
            self = .agentMessageChunk(try c.decode(ContentBlock.self, forKey: .content), messageId: try c.decodeIfPresent(String.self, forKey: .messageId))
        case "agent_thought_chunk":
            self = .agentThoughtChunk(try c.decode(ContentBlock.self, forKey: .content), messageId: try c.decodeIfPresent(String.self, forKey: .messageId))
        case "tool_call":
            self = .toolCall(try ToolCallFields(from: decoder))
        case "tool_call_update":
            self = .toolCallUpdate(try ToolCallFields(from: decoder))
        case "plan":
            self = .plan(try c.decode([PlanEntry].self, forKey: .entries))
        case "available_commands_update":
            self = .availableCommands(try c.decode([AvailableCommand].self, forKey: .availableCommands))
        case "current_mode_update":
            self = .currentMode(try c.decode(String.self, forKey: .currentModeId))
        case "config_option_update":
            self = .configOptions(try c.decode([ConfigOption].self, forKey: .configOptions))
        case "session_info_update":
            self = .sessionInfo(title: try c.decodeIfPresent(String.self, forKey: .title), updatedAt: try c.decodeIfPresent(String.self, forKey: .updatedAt))
        case "usage_update":
            let meta = try c.decodeIfPresent(JSONValue.self, forKey: ._meta)
            let turn = try meta?["antigravity"]?["turnUsage"].map { try $0.decode(TurnUsage.self) }
            self = .usage(used: try c.decode(Int.self, forKey: .used), size: try c.decode(Int.self, forKey: .size), turn: turn)
        default:
            self = .unknown(kind: kind, raw: try JSONValue(from: decoder))
        }
    }
}

// MARK: - Permission requests

public struct PermissionOption: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case allowOnce = "allow_once", allowAlways = "allow_always", rejectOnce = "reject_once", rejectAlways = "reject_always"
        /// A kind this app does not know. Shown as a neutral button.
        case other

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .other
        }
    }
    public var optionId: String
    public var name: String
    public var kind: Kind
    public var id: String { optionId }

    public var isAllow: Bool { kind == .allowOnce || kind == .allowAlways }
}

public struct PermissionRequest: Codable, Hashable, Sendable {
    public var sessionId: String
    public var toolCall: ToolCallFields
    public var options: [PermissionOption]
}

// MARK: - Method results

public struct NewSessionResult: Decodable, Sendable {
    public var sessionId: String
    public var modes: SessionModeState?
    public var models: SessionModelState?
    public var configOptions: [ConfigOption]?
}

/// Result of `session/load` and `session/resume` (no session id).
public struct LoadSessionResult: Decodable, Sendable {
    public var modes: SessionModeState?
    public var models: SessionModelState?
    public var configOptions: [ConfigOption]?
}

public struct SessionSummary: Codable, Hashable, Sendable, Identifiable {
    public var sessionId: String
    public var cwd: String
    public var title: String?
    public var updatedAt: String?
    public var id: String { sessionId }
}

public struct ListSessionsResult: Decodable, Sendable {
    public var sessions: [SessionSummary]
    public var nextCursor: String?
}

public enum StopReason: String, Codable, Sendable {
    case endTurn = "end_turn", maxTokens = "max_tokens", maxTurnRequests = "max_turn_requests", refusal, cancelled, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = StopReason(rawValue: raw) ?? .unknown
    }
}

public struct PromptResult: Decodable, Sendable {
    public var stopReason: StopReason
    public var usage: TurnUsage?
}

public struct AgentInfo: Codable, Hashable, Sendable {
    public var name: String
    public var title: String?
    public var version: String?
}

public struct InitializeResult: Decodable, Sendable {
    public struct PromptCapabilities: Decodable, Sendable {
        public var image: Bool?
        public var audio: Bool?
        public var embeddedContext: Bool?
    }
    public struct AgentCapabilities: Decodable, Sendable {
        public var loadSession: Bool?
        public var promptCapabilities: PromptCapabilities?
        public var sessionCapabilities: JSONValue?
    }
    public struct AuthMethod: Decodable, Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String?
        public var description: String?

        public var displayName: String { name ?? id }
    }
    public var protocolVersion: Int
    public var agentCapabilities: AgentCapabilities?
    public var agentInfo: AgentInfo?
    public var authMethods: [AuthMethod]?

    public func supportsSession(_ capability: String) -> Bool {
        agentCapabilities?.sessionCapabilities?[capability] != nil
    }
}
