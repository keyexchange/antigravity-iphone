// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

/// Start a session in one of the bridge's workspaces, optionally with a
/// first prompt and a starting mode.
struct NewSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onCreated: (SessionModel) -> Void

    @State private var workspace: String = ""
    @State private var modeId: String?
    @State private var prompt = ""
    @State private var isWorking = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Folder", selection: $workspace) {
                        ForEach(model.info?.workspaces ?? []) { ws in
                            VStack(alignment: .leading) {
                                Text(ws.name)
                                Text(ws.path).font(.caption2).foregroundStyle(.secondary)
                            }
                            .tag(ws.path)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Workspace")
                } footer: {
                    if model.knownModes.isEmpty {
                        Text("The session starts in the agent's default mode. You can change the mode and model from the session menu.")
                    }
                }
                if !model.knownModes.isEmpty {
                    Section("Mode") {
                        Picker("Mode", selection: $modeId) {
                            Text("Agent default").tag(String?.none)
                            ForEach(model.knownModes) { m in
                                VStack(alignment: .leading) {
                                    Text(m.name)
                                    if let d = m.description, !d.isEmpty {
                                        Text(d).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .tag(String?.some(m.id))
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                Section("First message (optional)") {
                    TextField("What should the agent do?", text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
            }
            .navigationTitle("New session")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button("Start") { Task { await start() } }.bold().disabled(workspace.isEmpty)
                    }
                }
            }
            .onAppear {
                if workspace.isEmpty { workspace = model.info?.workspaces.first?.path ?? "" }
            }
            .onChange(of: model.info?.workspaces.first?.path) { _, firstPath in
                if workspace.isEmpty, let firstPath { workspace = firstPath }
            }
        }
    }

    private func start() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let session = try await model.createSession(in: workspace, modeId: modeId, modelId: nil)
            Platform.haptic(.success)
            dismiss()
            onCreated(session)
            if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let text = prompt
                Task { await session.send(text: text, attachments: []) }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
