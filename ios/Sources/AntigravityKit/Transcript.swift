// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A rendered tool call, built from a `tool_call` and folded `tool_call_update`s.
public struct ToolCallState: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var kind: ToolKind
    public var status: ToolCallStatus
    public var content: [ToolCallContent]
    public var locations: [ToolCallLocation]
    public var rawInput: JSONValue?
    public var rawOutput: JSONValue?
    public var name: String?

    init(_ f: ToolCallFields) {
        id = f.toolCallId
        title = f.title ?? f.name ?? "Tool call"
        kind = f.kind ?? .other
        status = f.status ?? .pending
        content = f.content ?? []
        locations = f.locations ?? []
        rawInput = f.rawInput
        rawOutput = f.rawOutput
        name = f.name
    }

    /// ACP semantics: fields present in an update replace the stored value;
    /// absent fields are left unchanged. `content` and `locations` replace wholesale.
    mutating func apply(_ f: ToolCallFields) {
        if let v = f.title { title = v }
        if let v = f.kind { kind = v }
        if let v = f.status { status = v }
        if let v = f.content { content = v }
        if let v = f.locations { locations = v }
        if let v = f.rawInput { rawInput = v }
        if let v = f.rawOutput { rawOutput = v }
        if let v = f.name { name = v }
    }
}

public enum TranscriptRole: String, Hashable, Sendable {
    case user, agent, thought
}

public struct TranscriptMessage: Hashable, Sendable {
    public var role: TranscriptRole
    public var messageId: String?
    public var blocks: [ContentBlock]

    /// Text blocks are concatenated so streaming chunks render as one message.
    public var text: String {
        blocks.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined()
    }

    public var attachments: [ContentBlock] {
        blocks.filter { if case .text = $0 { return false } else { return true } }
    }
}

public enum TranscriptEntry: Hashable, Sendable, Identifiable {
    case message(id: Int, TranscriptMessage)
    case toolCall(id: Int, toolCallId: String)
    case notice(id: Int, String)

    public var id: Int {
        switch self {
        case .message(let id, _), .toolCall(let id, _), .notice(let id, _): return id
        }
    }
}

/// Pure, testable state for one session. The app's view model owns one per
/// open session and feeds it every update from the bridge.
public struct Transcript: Sendable {
    public private(set) var entries: [TranscriptEntry] = []
    public private(set) var toolCalls: [String: ToolCallState] = [:]
    public private(set) var plan: [PlanEntry] = []
    public private(set) var commands: [AvailableCommand] = []
    public private(set) var configOptions: [ConfigOption] = []
    public var modes: SessionModeState?
    public var models: SessionModelState?
    public private(set) var title: String?
    public private(set) var contextUsed: Int?
    public private(set) var contextSize: Int?
    public private(set) var lastTurnUsage: TurnUsage?
    private var nextId = 0

    public init() {}

    public var currentModeId: String? { modes?.currentModeId }

    /// Current model: the `model` config option wins over the legacy models state.
    public var currentModelId: String? {
        if let v = configOptions.first(where: { $0.id == "model" || $0.category == "model" })?.currentValue?.stringValue {
            return v
        }
        return models?.currentModelId
    }

    public var contextFraction: Double? {
        guard let used = contextUsed, let size = contextSize, size > 0 else { return nil }
        return min(1, max(0, Double(used) / Double(size)))
    }

    public mutating func apply(_ update: SessionUpdate) {
        switch update {
        case .userMessageChunk(let block, let mid): appendChunk(.user, block, mid)
        case .agentMessageChunk(let block, let mid): appendChunk(.agent, block, mid)
        case .agentThoughtChunk(let block, let mid): appendChunk(.thought, block, mid)
        case .toolCall(let f):
            if var existing = toolCalls[f.toolCallId] {
                existing.apply(f)
                toolCalls[f.toolCallId] = existing
            } else {
                toolCalls[f.toolCallId] = ToolCallState(f)
                append(.toolCall(id: takeId(), toolCallId: f.toolCallId))
            }
        case .toolCallUpdate(let f):
            if var existing = toolCalls[f.toolCallId] {
                existing.apply(f)
                toolCalls[f.toolCallId] = existing
            } else {
                // An update for a call we never saw (e.g. joined mid-turn): show it anyway.
                toolCalls[f.toolCallId] = ToolCallState(f)
                append(.toolCall(id: takeId(), toolCallId: f.toolCallId))
            }
        case .plan(let entries): plan = entries
        case .availableCommands(let c): commands = c
        case .currentMode(let id):
            if modes != nil { modes?.currentModeId = id } else { modes = SessionModeState(currentModeId: id, availableModes: []) }
        case .configOptions(let opts):
            configOptions = opts
            if let model = opts.first(where: { $0.id == "model" || $0.category == "model" })?.currentValue?.stringValue { models?.currentModelId = model }
            if let mode = opts.first(where: { $0.id == "mode" })?.currentValue?.stringValue { modes?.currentModeId = mode }
        case .sessionInfo(let t, _):
            if let t, !t.isEmpty { title = t }
        case .usage(let used, let size, let turn):
            contextUsed = used
            contextSize = size
            if let turn { lastTurnUsage = turn }
        case .unknown: break
        }
    }

    /// Adds the user's own prompt (the agent does not echo live prompts).
    public mutating func appendUserPrompt(_ blocks: [ContentBlock]) {
        append(.message(id: takeId(), TranscriptMessage(role: .user, messageId: nil, blocks: blocks)))
    }

    public mutating func appendNotice(_ text: String) {
        append(.notice(id: takeId(), text))
    }

    /// Clears history before a `session/load` replay; keeps session settings.
    public mutating func resetHistory() {
        entries.removeAll()
        toolCalls.removeAll()
        plan.removeAll()
    }

    public mutating func setInitial(modes: SessionModeState?, models: SessionModelState?, configOptions: [ConfigOption]?) {
        if let modes { self.modes = modes }
        if let models { self.models = models }
        if let configOptions { self.configOptions = configOptions }
    }

    public var pendingToolCalls: [ToolCallState] {
        toolCalls.values.filter { $0.status == .pending || $0.status == .inProgress }
    }

    private mutating func takeId() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    private mutating func append(_ e: TranscriptEntry) {
        entries.append(e)
    }

    private mutating func appendChunk(_ role: TranscriptRole, _ block: ContentBlock, _ messageId: String?) {
        if case .message(let id, var msg)? = entries.last, msg.role == role,
            messageId == nil || msg.messageId == nil || msg.messageId == messageId
        {
            if case .text(let new) = block, case .text(let old)? = msg.blocks.last {
                msg.blocks[msg.blocks.count - 1] = .text(old + new)
            } else {
                msg.blocks.append(block)
            }
            if msg.messageId == nil { msg.messageId = messageId }
            entries[entries.count - 1] = .message(id: id, msg)
            return
        }
        append(.message(id: takeId(), TranscriptMessage(role: role, messageId: messageId, blocks: [block])))
    }
}
