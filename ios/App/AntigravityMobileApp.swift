// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import SwiftUI

@main
struct AntigravityMobileApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Theme.accent)
                .onAppear { SystemNotifier.requestAuthorization() }
                .onChange(of: scenePhase) { _, phase in
                    model.isForeground = phase == .active
                    switch phase {
                    case .background: model.didEnterBackground()
                    case .active: model.reconnectIfNeeded()
                    default: break
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var incomingLink: PairingLink?

    var body: some View {
        Group {
            if model.endpoints.isEmpty {
                NavigationStack { PairingView(prefill: nil) }
            } else {
                SessionListView()
            }
        }
        .onOpenURL { url in
            if let link = try? PairingLink.parse(url.absoluteString) { incomingLink = link }
        }
        .sheet(item: $incomingLink) { link in
            NavigationStack { PairingView(prefill: link) }
        }
    }
}

extension PairingLink: @retroactive Identifiable {
    public var id: String { url.absoluteString + token }
}
