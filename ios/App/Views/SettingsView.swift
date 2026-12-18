// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var showPair = false
    @State private var confirmRemove: BridgeEndpoint?
    @State private var signInError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Computers") {
                    ForEach(model.endpoints) { ep in
                        Button {
                            if ep.id != model.activeEndpoint?.id { model.activate(ep) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(ep.name).foregroundStyle(.primary)
                                    Text(ep.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.activeEndpoint?.id == ep.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Forget", role: .destructive) { confirmRemove = ep }
                        }
                    }
                    Button {
                        showPair = true
                    } label: {
                        Label("Pair another computer", systemImage: "plus.circle")
                    }
                }

                if let info = model.info {
                    Section("This computer") {
                        LabeledContent("Bridge", value: "\(info.bridge.name) · \(info.bridge.version)")
                        if let agent = info.agent.agentInfo {
                            LabeledContent("Agent", value: [agent.name, agent.version].compactMap { $0 }.joined(separator: " "))
                        }
                        let rawState = model.agentStatus?.state ?? info.agent.state
                        LabeledContent("Agent state", value: rawState == "backoff" ? "restarting" : rawState)
                        LabeledContent("Devices connected", value: "\(info.bridge.connectedClients ?? 0)")
                    }
                    Section("Workspaces") {
                        ForEach(info.workspaces) { ws in
                            VStack(alignment: .leading) {
                                Text(ws.name)
                                Text(ws.path).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let methods = info.agent.initialize?.authMethods, !methods.isEmpty {
                        Section {
                            ForEach(methods) { m in
                                Button(m.displayName) {
                                    Task {
                                        do {
                                            _ = try await model.client?.call("authenticate", params: ["methodId": .string(m.id)], timeout: 600)
                                        } catch {
                                            signInError = error.localizedDescription
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("Sign-in on the computer")
                        } footer: {
                            Text("Starts sign-in on the computer running the bridge. Use this only if the agent reports that it is signed out.")
                        }
                    }
                }

                Section("About") {
                    LabeledContent("App version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    Text("Antigravity Mobile is an unofficial companion app, licensed under Apache 2.0. Antigravity is a Google product; this app talks to it through its Agent Client Protocol interface.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showPair) { NavigationStack { PairingView(prefill: nil) } }
            .alert("Sign-in failed", isPresented: Binding(get: { signInError != nil }, set: { if !$0 { signInError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(signInError ?? "")
            }
            .confirmationDialog(
                "Forget \(confirmRemove?.name ?? "")?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                titleVisibility: .visible
            ) {
                Button("Forget", role: .destructive) {
                    if let ep = confirmRemove { model.remove(ep) }
                    confirmRemove = nil
                }
            } message: {
                Text("The token is deleted from this device. Sessions on the computer are not affected.")
            }
        }
    }
}
