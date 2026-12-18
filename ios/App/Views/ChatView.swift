// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: SessionModel
    @State private var showPlan = true
    @State private var forkError: String?
    @State private var forked: SessionModel?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if session.isLoading && session.transcript.entries.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView("Loading conversation…")
                            Spacer()
                        }
                        .padding(.top, 40)
                    }
                    ForEach(session.transcript.entries) { entry in
                        row(for: entry).id(entry.id)
                    }
                    if session.isRunning {
                        TypingIndicator().id("typing")
                    }
                    Color.clear.frame(height: 4).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.transcript.entries.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .safeAreaInset(edge: .top) {
                if !session.transcript.plan.isEmpty {
                    PlanView(entries: session.transcript.plan, expanded: $showPlan)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    ForEach(model.pendingRequests(for: session.id), id: \.key) { req in
                        if let perm = req.permission {
                            PermissionCard(request: perm) { optionId in
                                Platform.haptic(.tap)
                                Task { await model.answer(req, optionId: optionId) }
                            }
                        } else {
                            UnsupportedRequestCard(request: req) {
                                Task { await model.dismiss(req) }
                            }
                        }
                    }
                    if let err = session.lastError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ComposerView(session: session)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .background(.bar)
            }
        }
        .navigationTitle(session.displayTitle)
        .inlineTitle()
        .toolbar { toolbar }
        .onAppear {
            // Not .task: leaving the screen must not cancel a load mid-replay.
            if !session.hasLoaded && !session.isLoading { Task { await session.load() } }
        }
        .navigationDestination(item: $forked) { s in ChatView(session: s) }
        .alert("Could not fork", isPresented: Binding(get: { forkError != nil }, set: { if !$0 { forkError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(forkError ?? "")
        }
    }

    @ViewBuilder
    private func row(for entry: TranscriptEntry) -> some View {
        switch entry {
        case .message(_, let msg):
            MessageView(message: msg)
        case .toolCall(_, let id):
            if let call = session.transcript.toolCalls[id] {
                ToolCallView(call: call)
            }
        case .notice(_, let text):
            HStack {
                Spacer()
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                Spacer()
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                if let modes = session.transcript.modes, !modes.availableModes.isEmpty {
                    Picker(selection: Binding(get: { modes.currentModeId }, set: { id in Task { await session.setMode(id) } })) {
                        ForEach(modes.availableModes) { m in
                            Text(m.name).tag(m.id)
                        }
                    } label: {
                        Label("Mode", systemImage: "dial.medium")
                    }
                    .pickerStyle(.menu)
                }
                if let models = session.transcript.models, !models.availableModels.isEmpty {
                    Picker(selection: Binding(get: { models.currentModelId }, set: { id in Task { await session.setModel(id) } })) {
                        ForEach(models.availableModels) { m in
                            Text(m.name).tag(m.modelId)
                        }
                    } label: {
                        Label("Model", systemImage: "cpu")
                    }
                    .pickerStyle(.menu)
                }
                Divider()
                if let fraction = session.transcript.contextFraction {
                    Label("Context used: \(Int((fraction * 100).rounded()))%", systemImage: "gauge.with.dots.needle.33percent")
                }
                if let usage = session.transcript.lastTurnUsage, let total = usage.totalTokens {
                    Label("Last turn: \(total.formatted()) tokens", systemImage: "number")
                }
                Divider()
                if model.info?.agent.initialize?.supportsSession("fork") ?? false {
                    Button {
                        Task {
                            do { forked = try await model.fork(session) } catch { forkError = error.localizedDescription }
                        }
                    } label: {
                        Label("Fork session", systemImage: "arrow.triangle.branch")
                    }
                }
                Button {
                    Task { await session.load() }
                } label: {
                    Label("Reload from computer", systemImage: "arrow.clockwise")
                }
                Button {
                    Platform.copy(session.id)
                } label: {
                    Label("Copy session ID", systemImage: "doc.on.doc")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("Session options")
        }
    }
}

struct TypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3) { i in
                    Circle()
                        .fill(Theme.gradient)
                        .frame(width: 7, height: 7)
                        .opacity(reduceMotion ? 0.8 : 0.35 + 0.65 * abs(sin(t * 2.5 + Double(i) * 0.6)))
                }
                Text("Working").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("The agent is working")
    }
}
