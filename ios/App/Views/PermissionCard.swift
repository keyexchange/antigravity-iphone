// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import SwiftUI

/// The agent is asking before it runs a tool. Shows what it wants to do and
/// the options the agent offered (for example Allow / Deny).
struct PermissionCard: View {
    var request: PermissionRequest
    var onAnswer: (String?) -> Void
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Approval needed").font(.subheadline.bold())
                Spacer()
                Image(systemName: Theme.symbol(for: request.toolCall.kind ?? .other)).foregroundStyle(.secondary)
            }
            Text(request.toolCall.title ?? request.toolCall.name ?? "Tool call")
                .font(Theme.mono)
                .lineLimit(showDetails ? nil : 4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if let input = request.toolCall.rawInput {
                DisclosureGroup("Details", isExpanded: $showDetails) {
                    OutputBlock(text: input.jsonString(pretty: true))
                }
                .font(.caption)
            }
            HStack(spacing: 8) {
                ForEach(request.options) { option in
                    switch option.kind {
                    case .allowOnce, .allowAlways:
                        Button(option.name) { onAnswer(option.optionId) }
                            .buttonStyle(.borderedProminent)
                    case .rejectOnce, .rejectAlways:
                        Button(option.name, role: .destructive) { onAnswer(option.optionId) }
                            .buttonStyle(.bordered)
                    case .other:
                        Button(option.name) { onAnswer(option.optionId) }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .controlSize(.regular)
        }
        .padding(12)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(.orange.opacity(0.35)))
    }
}

/// A request from the agent that this app cannot show, such as a newer kind
/// of question. Dismissing it answers the agent so it is not left waiting.
struct UnsupportedRequestCard: View {
    var request: PendingAgentRequest
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The agent is waiting for an answer this app cannot show", systemImage: "questionmark.bubble")
                .font(.subheadline.bold())
            Text(request.method).font(Theme.mono).foregroundStyle(.secondary)
            Button("Dismiss", role: .destructive, action: onDismiss).buttonStyle(.bordered)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }
}

struct PlanView: View {
    var entries: [PlanEntry]
    @Binding var expanded: Bool

    private var done: Int { entries.filter { $0.status == .completed }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack {
                    Label("Plan", systemImage: "checklist").font(.caption.weight(.semibold))
                    ProgressView(value: Double(done), total: Double(max(entries.count, 1)))
                        .frame(maxWidth: 120)
                    Text("\(done)/\(entries.count)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: icon(e.status)).foregroundStyle(color(e.status)).font(.caption)
                        Text(e.content)
                            .font(.caption)
                            .strikethrough(e.status == .completed, color: .secondary)
                            .foregroundStyle(e.status == .completed ? .secondary : .primary)
                    }
                }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func icon(_ s: PlanEntry.Status) -> String {
        switch s {
        case .pending: return "circle"
        case .inProgress: return "circle.dotted.circle"
        case .completed: return "checkmark.circle.fill"
        }
    }

    private func color(_ s: PlanEntry.Status) -> Color {
        switch s {
        case .pending: return .secondary
        case .inProgress: return Theme.accent2
        case .completed: return .green
        }
    }
}
