// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One dispatched Server-Sent Events message.
public struct SSEMessage: Equatable, Sendable {
    /// The message's own `id` field, or nil when it had none. (The stream's
    /// last event id carries over to later messages; that is
    /// `SSEParser.lastEventId`. Deduplication must use the own id, or messages
    /// without one, such as the bridge's `hello`, look already seen.)
    public var id: String?
    public var event: String
    public var data: String
}

/// Incremental Server-Sent Events parser following the WHATWG HTML spec
/// ("Interpreting an event stream"). Feed it lines; it returns dispatched
/// messages. Tracks `lastEventId` and `retry` across messages.
public struct SSEParser: Sendable {
    public private(set) var lastEventId: String?
    public private(set) var retryMilliseconds: Int?
    private var eventType = ""
    private var dataBuffer = ""
    private var hasData = false
    private var lastEventIdBuffer: String?
    private var ownId: String?

    public init(lastEventId: String? = nil) {
        self.lastEventId = lastEventId
        self.lastEventIdBuffer = lastEventId
    }

    /// Processes one line (without its terminator). Returns a message when
    /// the line is blank and an event is ready.
    public mutating func feed(line rawLine: String) -> SSEMessage? {
        var line = Substring(rawLine)
        if line.hasSuffix("\r") { line = line.dropLast() }
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }  // comment / heartbeat
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[line.startIndex..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event": eventType = String(value)
        case "data":
            if hasData { dataBuffer += "\n" }
            dataBuffer += value
            hasData = true
        case "id":
            if !value.contains("\0") {
                lastEventIdBuffer = String(value)
                ownId = String(value)
            }
        case "retry":
            if let ms = Int(value), ms >= 0 { retryMilliseconds = ms }
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> SSEMessage? {
        lastEventId = lastEventIdBuffer
        let messageId = ownId
        defer {
            eventType = ""
            dataBuffer = ""
            hasData = false
            ownId = nil
        }
        guard hasData else { return nil }
        return SSEMessage(id: messageId, event: eventType.isEmpty ? "message" : eventType, data: dataBuffer)
    }
}

/// Splits a byte stream into lines on CR, LF, or CRLF, as SSE requires.
public struct LineSplitter: Sendable {
    private var buffer: [UInt8] = []
    private var lastWasCR = false

    public init() {}

    public mutating func push(_ byte: UInt8) -> String? {
        if byte == 0x0A {
            if lastWasCR {
                lastWasCR = false
                return nil
            }
            return flush()
        }
        lastWasCR = false
        if byte == 0x0D {
            lastWasCR = true
            return flush()
        }
        buffer.append(byte)
        return nil
    }

    private mutating func flush() -> String {
        defer { buffer.removeAll(keepingCapacity: true) }
        return String(decoding: buffer, as: UTF8.self)
    }
}
