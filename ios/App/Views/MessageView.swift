// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityKit
import SwiftUI

struct MessageView: View {
    var message: TranscriptMessage
    @State private var thoughtExpanded = false

    var body: some View {
        switch message.role {
        case .user: userBubble
        case .agent: agentBody
        case .thought: thought
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, block in
                    AttachmentView(block: block)
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
        .contextMenu { Button("Copy") { Platform.copy(message.text) } }
    }

    private var agentBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            MarkdownText(source: message.text)
            ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, block in
                AttachmentView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { Button("Copy") { Platform.copy(message.text) } }
    }

    private var thought: some View {
        DisclosureGroup(isExpanded: $thoughtExpanded) {
            Text(message.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            Label("Thinking", systemImage: "brain")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Renders agent Markdown: paragraphs and lists with inline styling via
/// `AttributedString`, and fenced code blocks as scrollable monospaced cards.
struct MarkdownText: View {
    var source: String

    private enum Block: Hashable {
        case prose(String)
        case code(language: String, body: String)
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var prose: [Substring] = []
        var code: [Substring] = []
        var lang = ""
        var inCode = false
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode {
                    out.append(.code(language: lang, body: code.joined(separator: "\n")))
                    code = []
                    inCode = false
                } else {
                    if !prose.isEmpty { out.append(.prose(prose.joined(separator: "\n"))) }
                    prose = []
                    lang = line.trimmingCharacters(in: .whitespaces).dropFirst(3).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else if inCode {
                code.append(line)
            } else {
                prose.append(line)
            }
        }
        if inCode { out.append(.code(language: lang, body: code.joined(separator: "\n"))) }
        if !prose.isEmpty { out.append(.prose(prose.joined(separator: "\n"))) }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let text):
                    let trimmed = text.trimmingCharacters(in: .newlines)
                    if !trimmed.isEmpty {
                        Text(Self.attributed(trimmed))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .code(let language, let body):
                    CodeBlock(language: language, code: body)
                }
            }
        }
    }

    static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

struct CodeBlock: View {
    var language: String
    var code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    Platform.copy(code)
                    Platform.haptic(.tap)
                } label: {
                    Image(systemName: "doc.on.doc").font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.6))
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(Theme.mono)
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(.quaternary.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct AttachmentView: View {
    var block: ContentBlock

    var body: some View {
        switch block {
        case .image(let data, _, _):
            if let bytes = Data(base64Encoded: data), let image = PlatformImage.make(bytes) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 220, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                Label("Image", systemImage: "photo")
            }
        case .audio:
            Label("Audio clip", systemImage: "waveform")
        case .resourceLink(let uri, let name, let title, _, _):
            Label(title ?? (name.isEmpty ? uri : name), systemImage: "link").font(.callout)
        case .resource(let r):
            Label((r.uri as NSString).lastPathComponent, systemImage: "doc.text").font(.callout)
        case .text, .unknown:
            EmptyView()
        }
    }
}

enum PlatformImage {
    static func make(_ data: Data) -> Image? {
        #if canImport(UIKit)
            return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
            return NSImage(data: data).map { Image(nsImage: $0) }
        #else
            return nil
        #endif
    }
}
