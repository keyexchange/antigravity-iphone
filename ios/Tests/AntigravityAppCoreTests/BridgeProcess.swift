// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
#if canImport(Glibc)
import Glibc
#endif

/// Starts the real bridge (bridge/bin/agm-bridge.js) with the test agent
/// (bridge/test/fixtures/fake-agent.js, which replays shapes captured from a
/// real Antigravity agent) on a free port. Needs `node` (see `nodePath()`).
final class BridgeProcess: @unchecked Sendable {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AntigravityAppCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // ios
        .deletingLastPathComponent()  // repository root

    let token: String
    let workspace: String
    let stateDir: String
    let agentStateFile: String
    private let baseDir: URL
    private(set) var port: Int = 0
    private var process: Process?
    private var pipe: Pipe?
    private let lock = NSLock()
    private var output = ""

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(token: String = "test-token-" + String(repeating: "z", count: 40)) throws {
        self.token = token
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("agm-appcore-\(UUID().uuidString)")
        self.baseDir = base
        let ws = base.appendingPathComponent("workspace")
        let state = base.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        // The bridge reports workspaces by their resolved path, as realpath(3)
        // gives it. Foundation's resolvingSymlinksInPath() would not match on
        // macOS: it drops the leading /private of /private/var/folders.
        workspace = Self.resolvedPath(ws.path)
        stateDir = state.path
        agentStateFile = base.appendingPathComponent("agent-sessions.json").path
    }

    /// The path with every symlink resolved, as realpath(3) returns it.
    static func resolvedPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Starts the bridge. Pass `port` to restart on the same address.
    func start(port: Int = 0, extraArgs: [String] = [], agentEnv: [String: String] = [:]) throws {
        let p = Process()
        let node = Self.nodePath()
        p.executableURL = URL(fileURLWithPath: node)
        let cli = Self.repoRoot.appendingPathComponent("bridge/bin/agm-bridge.js").path
        let agent = Self.repoRoot.appendingPathComponent("bridge/test/fixtures/fake-agent.js").path
        p.arguments =
            [cli, "serve", "--port", String(port), "-w", workspace, "--state-dir", stateDir, "--name", "test-bridge"]
            + extraArgs + ["--", node, agent]
        var env = ProcessInfo.processInfo.environment
        env["AGM_TOKEN"] = token
        env["FAKE_AGENT_STATE_FILE"] = agentStateFile
        for (k, v) in agentEnv { env[k] = v }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        lock.lock()
        output = ""
        lock.unlock()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.lock()
            self.output += String(decoding: data, as: UTF8.self)
            self.lock.unlock()
        }
        self.pipe = pipe
        try p.run()
        process = p
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            lock.lock()
            let text = output
            lock.unlock()
            if text.contains("Workspaces:"), let range = text.range(of: #"127\.0\.0\.1:(\d+)"#, options: .regularExpression) {
                self.port = Int(text[range].split(separator: ":").last!)!
                return
            }
            if !p.isRunning { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        stop()
        lock.lock()
        let text = output
        lock.unlock()
        throw NSError(domain: "BridgeProcess", code: 1, userInfo: [NSLocalizedDescriptionKey: "bridge did not start: \(text)"])
    }

    /// node from $NODE_BINARY, $PATH, or the usual install locations.
    static func nodePath() -> String {
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let explicit = env["NODE_BINARY"] { candidates.append(explicit) }
        for dir in (env["PATH"] ?? "").split(separator: ":") { candidates.append("\(dir)/node") }
        candidates += ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/node"
    }

    func stop() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        guard let p = process else { return }
        if p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        process = nil
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(at: baseDir)
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Polls a condition on the main actor until it holds or the timeout passes.
@MainActor
func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { throw TimedOut(what: what) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}
