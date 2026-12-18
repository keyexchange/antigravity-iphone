// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import SwiftUI

/// Visual language: deep space background, a violet-to-cyan accent, soft
/// glass cards, and SF Symbols. Everything adapts to light and dark mode.
enum Theme {
    static let accent = Color(red: 0.42, green: 0.36, blue: 0.98)
    static let accent2 = Color(red: 0.18, green: 0.78, blue: 0.96)
    static let gradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let corner: CGFloat = 16
    static let mono = Font.system(.footnote, design: .monospaced)

    static func color(for status: ToolCallStatus) -> Color {
        switch status {
        case .pending: return .orange
        case .inProgress: return accent2
        case .completed: return .green
        case .failed: return .red
        }
    }

    static func symbol(for kind: ToolKind) -> String {
        switch kind {
        case .read: return "doc.text.magnifyingglass"
        case .edit: return "pencil.line"
        case .delete: return "trash"
        case .move: return "arrow.right.doc.on.clipboard"
        case .search: return "magnifyingglass"
        case .execute: return "terminal"
        case .think: return "brain"
        case .fetch: return "globe"
        case .switchMode: return "arrow.triangle.branch"
        case .other: return "wrench.and.screwdriver"
        }
    }

    static func label(for status: ToolCallStatus) -> String {
        switch status {
        case .pending: return "Waiting"
        case .inProgress: return "Running"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
    }
}

struct StatusPill: View {
    var text: String
    var color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color.opacity(0.14), in: Capsule())
    }
}

/// Small cross-platform helpers so the shared code also type-checks on macOS.
@MainActor
enum Platform {
    static func copy(_ text: String) {
        #if os(iOS)
            UIPasteboard.general.string = text
        #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    static func pasteboardString() -> String? {
        #if os(iOS)
            return UIPasteboard.general.string
        #elseif os(macOS)
            return NSPasteboard.general.string(forType: .string)
        #else
            return nil
        #endif
    }

    static func haptic(_ kind: HapticKind) {
        #if os(iOS)
            switch kind {
            case .tap: UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .warning: UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        #endif
    }

    enum HapticKind { case tap, success, warning }
}

extension View {
    /// Inline navigation titles on iOS; no-op elsewhere.
    @ViewBuilder func inlineTitle() -> some View {
        #if os(iOS)
            self.navigationBarTitleDisplayMode(.inline)
        #else
            self
        #endif
    }

    /// Plain keyboard for URLs and tokens on iOS; no-op elsewhere.
    @ViewBuilder func plainTextEntry() -> some View {
        #if os(iOS)
            self.textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
        #else
            self.autocorrectionDisabled()
        #endif
    }
}

func relativeTime(_ iso: String?) -> String {
    guard let iso else { return "" }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let date = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    guard let date else { return "" }
    return date.formatted(.relative(presentation: .named))
}
