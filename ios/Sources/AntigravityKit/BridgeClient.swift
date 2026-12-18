// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public enum BridgeError: Error, LocalizedError, Equatable {
    case unauthorized
    case lockedOut(String)
    case http(status: Int, code: String, message: String)
    case rpc(RPCErrorBody)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "The bridge rejected the pairing token. Pair this device again."
        case .lockedOut(let m): return "Too many failed attempts. \(m)"
        case .http(let status, _, let message): return "Bridge error \(status): \(message)"
        case .rpc(let body): return body.message
        case .invalidResponse(let m): return "Unexpected response from the bridge: \(m)"
        }
    }

    /// True when the agent process restarted under an in-flight call.
    public var isAgentRestart: Bool {
        if case .rpc(let b) = self { return b.numericCode == -32099 }
        return false
    }
}

/// Thin, stateless client for one bridge. Safe to share across tasks.
public final class BridgeClient: Sendable {
    public let baseURL: URL
    private let token: String
    private let clientName: String
    private let session: URLSession
    private let ownsSession: Bool

    /// Connection settings for one bridge. Every running prompt keeps an HTTP
    /// request open, and plain HTTP/1.1 allows only a few connections per
    /// host by default, so the limit is raised; otherwise approvals could
    /// queue behind running prompts.
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    public init(baseURL: URL, token: String, clientName: String, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.token = token
        self.clientName = clientName
        self.ownsSession = session == nil
        self.session = session ?? URLSession(configuration: Self.configuration())
    }

    deinit {
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    // MARK: Requests

    private func request(_ path: String, method: String, body: Data? = nil, timeout: TimeInterval = 60) -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(clientName, forHTTPHeaderField: "X-AGM-Client")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> (JSONValue, Int) {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse("not HTTP") }
        let json = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
        switch http.statusCode {
        case 401: throw BridgeError.unauthorized
        case 429: throw BridgeError.lockedOut(json["error"]?["message"]?.stringValue ?? "")
        default: break
        }
        if http.statusCode >= 400 {
            if let err = json["error"], let body = try? err.decode(RPCErrorBody.self), err["code"]?.doubleValue != nil {
                throw BridgeError.rpc(body)
            }
            throw BridgeError.http(
                status: http.statusCode, code: json["error"]?["code"]?.stringValue ?? "error",
                message: json["error"]?["message"]?.stringValue ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        return (json, http.statusCode)
    }

    /// `GET /v1/health` (no auth). Returns true when the bridge answers.
    public func health() async throws -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/health"))
        req.timeoutInterval = 10
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return (try? JSONDecoder().decode(JSONValue.self, from: data))?["ok"]?.boolValue == true
    }

    public func info() async throws -> BridgeInfo {
        let (json, _) = try await send(request("v1/info", method: "GET", timeout: 20))
        do { return try json.decode(BridgeInfo.self) } catch { throw BridgeError.invalidResponse(String(describing: error)) }
    }

    /// Calls an ACP method through `POST /v1/rpc` and returns its raw result.
    @discardableResult
    public func call(_ method: String, params: JSONValue, requestId: String? = nil, timeout: TimeInterval = 120) async throws -> JSONValue {
        var body: [String: JSONValue] = ["method": .string(method), "params": params]
        if let requestId { body["requestId"] = .string(requestId) }
        let data = try JSONEncoder().encode(JSONValue.object(body))
        let (json, status) = try await send(request("v1/rpc", method: "POST", body: data, timeout: timeout))
        if status == 202 { return .null }
        if let err = json["error"], !err.isNull {
            throw BridgeError.rpc((try? err.decode(RPCErrorBody.self)) ?? RPCErrorBody(code: .number(-32603), message: "error", data: nil))
        }
        return json["result"] ?? .null
    }

    public func call<T: Decodable>(_ method: String, params: JSONValue, as type: T.Type, requestId: String? = nil, timeout: TimeInterval = 120)
        async throws -> T
    {
        let result = try await call(method, params: params, requestId: requestId, timeout: timeout)
        do { return try result.decode(T.self) } catch { throw BridgeError.invalidResponse("\(method): \(error)") }
    }

    /// Answers an agent request (e.g. a permission prompt).
    public func respond(id: JSONValue, result: JSONValue) async throws {
        let data = try JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
        _ = try await send(request("v1/respond", method: "POST", body: data, timeout: 30))
    }

    /// Declines an agent request this app cannot handle.
    public func respondError(id: JSONValue, code: Int, message: String) async throws {
        let error: JSONValue = ["code": .number(Double(code)), "message": .string(message)]
        let data = try JSONEncoder().encode(JSONValue.object(["id": id, "error": error]))
        _ = try await send(request("v1/respond", method: "POST", body: data, timeout: 30))
    }

    // MARK: Events

    /// Opens `GET /v1/events` and yields parsed events until the stream ends.
    /// The caller owns reconnection (see `ConnectionPolicy`).
    public func events(lastEventId: String?) -> AsyncThrowingStream<(SSEMessage, BridgeEvent), Error> {
        // Idle timeout: the bridge sends a comment line every 15 s, so 45 s of
        // silence means the connection is dead and should be reopened.
        var req = request("v1/events", method: "GET", timeout: 45)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let lastEventId { req.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID") }
        let finalReq = req
        return AsyncThrowingStream { continuation in
            let reader = EventStreamReader(lastEventId: lastEventId, continuation: continuation)
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: Self.configuration(), delegate: reader, delegateQueue: queue)
            let task = session.dataTask(with: finalReq)
            continuation.onTermination = { _ in
                task.cancel()
                session.invalidateAndCancel()
            }
            task.resume()
        }
    }
}

/// Receives the event stream in chunks as they arrive (on a serial delegate
/// queue) and yields parsed events. Works on Apple platforms and Linux.
final class EventStreamReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<(SSEMessage, BridgeEvent), Error>.Continuation
    private var splitter = LineSplitter()
    private var parser: SSEParser
    private var failed = false

    init(lastEventId: String?, continuation: AsyncThrowingStream<(SSEMessage, BridgeEvent), Error>.Continuation) {
        self.parser = SSEParser(lastEventId: lastEventId)
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(BridgeError.invalidResponse("not HTTP"), completionHandler)
            return
        }
        switch http.statusCode {
        case 200: completionHandler(.allow)
        case 401: fail(BridgeError.unauthorized, completionHandler)
        case 429: fail(BridgeError.lockedOut(""), completionHandler)
        default: fail(BridgeError.http(status: http.statusCode, code: "events", message: "event stream refused"), completionHandler)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        for byte in data {
            guard let line = splitter.push(byte), let message = parser.feed(line: line) else { continue }
            // Skip one malformed event rather than dropping the stream.
            guard let event = try? BridgeEventDecoder.decode(event: message.event, data: message.data) else { continue }
            continuation.yield((message, event))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if failed { return }
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    private func fail(_ error: Error, _ completionHandler: (URLSession.ResponseDisposition) -> Void) {
        failed = true
        continuation.finish(throwing: error)
        completionHandler(.cancel)
    }
}

/// Reconnect backoff: 1 s, 2 s, 4 s ... capped, with ±20 % jitter.
public struct ConnectionPolicy: Sendable {
    public var base: TimeInterval = 1
    public var cap: TimeInterval = 30

    public init(base: TimeInterval = 1, cap: TimeInterval = 30) {
        self.base = base
        self.cap = cap
    }

    public func delay(forAttempt attempt: Int, jitter: Double = Double.random(in: -0.2...0.2)) -> TimeInterval {
        let raw = min(cap, base * pow(2, Double(max(0, attempt))))
        return max(0.1, raw * (1 + jitter))
    }
}
