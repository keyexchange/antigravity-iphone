// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

struct SessionListView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var showNew = false
    @State private var showSettings = false
    @State private var path: [String] = []

    private var grouped: [(String, [SessionSummary])] {
        let filtered = model.sessions.filter {
            search.isEmpty || ($0.title ?? "").localizedCaseInsensitiveContains(search) || $0.cwd.localizedCaseInsensitiveContains(search)
        }
        let groups = Dictionary(grouping: filtered, by: \.cwd)
        return groups.map { ($0.key, $0.value) }.sorted { ($0.1.first?.updatedAt ?? "") > ($1.1.first?.updatedAt ?? "") }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section { ConnectionHeader() }

                if model.pendingCount > 0 {
                    Section {
                        ForEach(model.pending.values.sorted { ($0.receivedAt ?? "") < ($1.receivedAt ?? "") }, id: \.key) { req in
                            Button {
                                if let sessionId = req.sessionId { openSession(id: sessionId) }
                            } label: {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(req.permission != nil ? "Approval needed" : "The agent is waiting for you")
                                            .font(.subheadline.bold())
                                        Text(req.permission?.toolCall.title ?? req.method)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                } icon: {
                                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }

                if let err = model.sessionsError {
                    Section { Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout) }
                }

                if model.sessions.isEmpty && !model.isLoadingSessions {
                    Section {
                        ContentUnavailableView {
                            Label("No sessions yet", systemImage: "sparkles.rectangle.stack")
                        } description: {
                            Text("Start a session to give the agent a task in one of your workspaces.")
                        } actions: {
                            Button("New session") { showNew = true }.buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("sessions.empty.new")
                                .disabled(!model.connection.isLive)
                        }
                    }
                }

                ForEach(grouped, id: \.0) { cwd, items in
                    Section((cwd as NSString).lastPathComponent) {
                        ForEach(items) { s in
                            NavigationLink(value: s.sessionId) {
                                SessionRow(summary: s, running: model.openSessions[s.sessionId]?.isRunning ?? false)
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    Task { await model.close(s) }
                                } label: {
                                    Label("Close", systemImage: "xmark.circle")
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Search sessions")
            .refreshable { await model.refreshSessions() }
            .navigationTitle(model.activeEndpoint?.name ?? "Antigravity")
            .navigationDestination(for: String.self) { id in
                SessionDestination(id: id)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNew = true
                    } label: {
                        Label("New session", systemImage: "square.and.pencil")
                    }
                    .disabled(!model.connection.isLive)
                }
                ToolbarItem(placement: .navigation) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showNew) {
                NewSessionView { session in
                    path.append(session.id)
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private func openSession(id: String) {
        path = [id]
    }
}

/// Resolves a session id to its model outside of view updates, so opening a
/// session never mutates observable state while SwiftUI is rendering. If the
/// session's folder is not known yet (for example when an approval is opened
/// right after launch), the session list is refreshed first.
struct SessionDestination: View {
    @Environment(AppModel.self) private var model
    let id: String
    @State private var session: SessionModel?

    var body: some View {
        Group {
            if let session {
                ChatView(session: session)
            } else {
                ProgressView()
            }
        }
        .task {
            guard session == nil else { return }
            if let cwd = knownCwd() {
                session = model.session(id: id, cwd: cwd)
                return
            }
            await model.refreshSessions()
            // Open it even if the folder is still unknown (for example when the
            // agent cannot list sessions): its approvals can still be answered,
            // and loading history explains what is missing.
            session = model.session(id: id, cwd: knownCwd() ?? "")
        }
    }

    private func knownCwd() -> String? {
        if let cwd = model.sessions.first(where: { $0.sessionId == id })?.cwd { return cwd }
        if let cwd = model.openSessions[id]?.cwd, !cwd.isEmpty { return cwd }
        return nil
    }
}

struct SessionRow: View {
    var summary: SessionSummary
    var running: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.gradient.opacity(0.18))
                Image(systemName: running ? "waveform" : "bubble.left.and.text.bubble.right")
                    .foregroundStyle(Theme.accent)
                    .symbolEffect(.variableColor.iterative, isActive: running)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled session")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(relativeTime(summary.updatedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct ConnectionHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                switch model.connection {
                case .live:
                    StatusPill(text: agentLine, color: model.agentStatus?.state == "ready" ? .green : .orange)
                case .connecting:
                    StatusPill(text: "Connecting…", color: .orange)
                case .reconnecting(let attempt, _):
                    StatusPill(text: "Reconnecting (try \(attempt))", color: .orange)
                case .failed:
                    StatusPill(text: "Not connected", color: .red)
                case .idle:
                    StatusPill(text: "Offline", color: .gray)
                }
                Spacer()
                if model.isLoadingSessions { ProgressView().controlSize(.small) }
            }
            switch model.connection {
            case .failed(let message), .reconnecting(_, let message):
                Text(message).font(.caption).foregroundStyle(.secondary)
                Button("Retry now") { model.retry() }.font(.caption.bold())
            default:
                EmptyView()
            }
        }
    }

    private var agentLine: String {
        let state = model.agentStatus?.state ?? "unknown"
        if state == "ready" {
            let v = model.agentStatus?.agentInfo?.version.map { " \($0)" } ?? ""
            return "Agent ready\(v)"
        }
        switch state {
        case "starting": return "Agent starting"
        case "backoff": return "Agent restarting"
        case "failed": return "Agent failed to start"
        default: return "Agent \(state)"
        }
    }
}
