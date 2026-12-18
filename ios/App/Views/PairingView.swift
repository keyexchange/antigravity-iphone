// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

/// Pair this device with a bridge using the link from `agm-bridge pair`,
/// or by entering the address and token by hand.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var prefill: PairingLink?

    @State private var linkText = ""
    @State private var manualURL = ""
    @State private var manualToken = ""
    @State private var manualName = ""
    @State private var showManual = false
    @State private var isWorking = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: "arrow.up.forward.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Theme.gradient)
                    Text("Connect to your computer")
                        .font(.title2.bold())
                    Text(
                        "Antigravity runs on your computer. This app connects to it through the bridge. On the computer, run **agm-bridge serve**, then **agm-bridge pair --url <address>** and open the link it prints on this phone."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }

            Section("Pairing link") {
                TextField("agm://pair?…", text: $linkText, axis: .vertical)
                    .plainTextEntry()
                    .font(Theme.mono)
                    .accessibilityIdentifier("pairing.link")
                Button {
                    if let s = Platform.pasteboardString() { linkText = s }
                } label: {
                    Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                }
            }

            Section {
                DisclosureGroup("Enter address and token instead", isExpanded: $showManual) {
                    TextField("https://my-mac.example.ts.net", text: $manualURL).plainTextEntry()
                    SecureField("Token (agm-bridge token show)", text: $manualToken).plainTextEntry()
                    TextField("Name (optional)", text: $manualName)
                }
            }

            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            }

            Section {
                Button {
                    Task { await connect() }
                } label: {
                    HStack {
                        Spacer()
                        if isWorking { ProgressView() } else { Text("Connect").bold() }
                        Spacer()
                    }
                }
                .disabled(isWorking || (linkText.isEmpty && (manualURL.isEmpty || manualToken.isEmpty)))
                .accessibilityIdentifier("pairing.connect")
            } footer: {
                Text("The token is stored in this device's Keychain and is never synced.")
            }
        }
        .navigationTitle("Pair")
        .inlineTitle()
        .toolbar {
            if !model.endpoints.isEmpty {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onAppear {
            if let prefill, linkText.isEmpty {
                // Encode everything outside the unreserved set, including "+",
                // which the parser reads as a space.
                let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
                func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }
                var link = "agm://pair?u=\(enc(prefill.url.absoluteString))&t=\(enc(prefill.token))"
                if let name = prefill.name { link += "&n=\(enc(name))" }
                linkText = link
            }
        }
    }

    private func connect() async {
        error = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let link: PairingLink
            if !linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                link = try PairingLink.parse(linkText)
            } else {
                link = try PairingLink.manual(url: manualURL, token: manualToken, name: manualName)
            }
            try await model.pair(with: link)
            Platform.haptic(.success)
            dismiss()
        } catch let e as PairingLink.ParseError {
            error = Self.message(for: e)
            Platform.haptic(.warning)
        } catch {
            self.error = error.localizedDescription
            Platform.haptic(.warning)
        }
    }

    static func message(for e: PairingLink.ParseError) -> String {
        switch e {
        case .notAPairingLink: return "That is not a pairing link. It should start with agm://pair."
        case .missingURL: return "The link has no bridge address."
        case .invalidURL: return "The bridge address must start with https:// (or http:// on your local network)."
        case .missingToken: return "The link has no token."
        case .tokenTooShort: return "The token is too short. Copy it again with: agm-bridge token show"
        }
    }
}
