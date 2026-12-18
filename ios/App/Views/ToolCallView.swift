// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import SwiftUI

struct ToolCallView: View {
    var call: ToolCallState
    @State private var expanded = false

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.snappy) { expanded.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: Theme.symbol(for: call.kind))
                            .foregroundStyle(Theme.color(for: call.status))
                            .frame(width: 20)
                        Text(call.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(expanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 6)
                        statusBadge
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .buttonStyle(.plain)

                if !call.locations.isEmpty {
                    ForEach(Array(call.locations.enumerated()), id: \.offset) { _, loc in
                        Label(loc.line.map { "\(loc.path):\($0)" } ?? loc.path, systemImage: "doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                if expanded {
                    ForEach(Array(call.content.enumerated()), id: \.offset) { _, item in
                        contentView(item)
                    }
                    if call.content.isEmpty, let output = call.rawOutput {
                        OutputBlock(text: output["output"]?.stringValue ?? output.jsonString(pretty: true))
                    }
                    if let input = call.rawInput {
                        DisclosureGroup("Input") {
                            OutputBlock(text: input.jsonString(pretty: true))
                        }
                        .font(.caption)
                    }
                }
            }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 4) {
            if call.status == .inProgress { ProgressView().controlSize(.mini) }
            Text(Theme.label(for: call.status))
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Theme.color(for: call.status))
    }

    @ViewBuilder
    private func contentView(_ item: ToolCallContent) -> some View {
        switch item {
        case .content(let block):
            if case .text(let t) = block {
                OutputBlock(text: t)
            } else {
                AttachmentView(block: block)
            }
        case .diff(let path, let oldText, let newText):
            DiffView(path: path, oldText: oldText ?? "", newText: newText)
        case .terminal(let id):
            Label("Terminal \(id) (output streams on the computer)", systemImage: "terminal").font(.caption)
        case .unknown(let raw):
            OutputBlock(text: raw.jsonString(pretty: true))
        }
    }
}

struct OutputBlock: View {
    var text: String
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(text.count > 20_000 ? String(text.prefix(20_000)) + "\n… (truncated on phone)" : text)
                .font(Theme.mono)
                .textSelection(.enabled)
                .padding(10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Line diff of a file edit (longest-common-subsequence on lines).
struct DiffView: View {
    var path: String
    var oldText: String
    var newText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label((path as NSString).lastPathComponent, systemImage: "doc.badge.ellipsis")
                .font(.caption.weight(.semibold))
                .padding(8)
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(LineDiff.compute(old: oldText, new: newText).enumerated()), id: \.offset) { _, line in
                        Text(line.prefix + line.text)
                            .font(Theme.mono)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.color.opacity(0.15))
                    }
                }
            }
        }
        .background(.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension DiffLine {
    var prefix: String {
        switch kind {
        case .same: return "  "
        case .added: return "+ "
        case .removed: return "- "
        }
    }
    var color: Color {
        switch kind {
        case .same: return .clear
        case .added: return .green
        case .removed: return .red
        }
    }
}
