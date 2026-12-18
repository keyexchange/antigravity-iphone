// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import AntigravityAppCore
import AntigravityKit
import PhotosUI
import SwiftUI

private struct DraftAttachment: Identifiable {
    let id = UUID()
    let pickerItem: PhotosPickerItem
    let block: ContentBlock
}

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: SessionModel
    @State private var text = ""
    @State private var attachments: [DraftAttachment] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var loadGeneration = 0
    @State private var ignorePickerChange = false
    @FocusState private var focused: Bool

    private var canAttachImages: Bool {
        model.info?.agent.initialize?.agentCapabilities?.promptCapabilities?.image ?? false
    }

    /// Slash commands and skills the agent advertised, filtered by what is typed.
    private var suggestions: [AvailableCommand] {
        guard text.hasPrefix("/"), !text.contains(" ") else { return [] }
        let q = text.dropFirst().lowercased()
        return session.transcript.commands
            .filter { q.isEmpty || $0.name.lowercased().hasPrefix(q) }
            .prefix(8)
            .map { $0 }
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    var body: some View {
        VStack(spacing: 6) {
            if !suggestions.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions) { cmd in
                            Button {
                                text = "/\(cmd.name) "
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("/\(cmd.name)").font(.callout.weight(.semibold).monospaced())
                                    Text(cmd.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 220)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(Array(attachments.enumerated()), id: \.element.id) { index, item in
                            ZStack(alignment: .topTrailing) {
                                AttachmentView(block: item.block).frame(height: 64)
                                Button {
                                    removeAttachment(at: index)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove attachment")
                            }
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                if canAttachImages {
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: 4, matching: .images) {
                        Image(systemName: "photo.badge.plus").font(.title3)
                    }
                    .accessibilityLabel("Attach photo")
                    .onChange(of: pickerItems) { _, items in
                        if ignorePickerChange {
                            ignorePickerChange = false
                            return
                        }
                        loadGeneration += 1
                        let generation = loadGeneration
                        Task { await loadImages(items, generation: generation) }
                    }
                }
                TextField(session.isRunning ? "The agent is working. Stop it to send a new message." : "Message the agent, or type / for commands", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .accessibilityIdentifier("composer.text")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .onSubmit(send)

                if session.isRunning {
                    Button {
                        Platform.haptic(.warning)
                        Task { await session.cancel() }
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 30)).foregroundStyle(.red)
                    }
                    .accessibilityLabel("Stop")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                            .foregroundStyle(canSend && model.connection.isLive ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(.tertiary))
                    }
                    .disabled(!canSend || !model.connection.isLive)
                    .accessibilityLabel("Send")
                }
            }
        }
    }

    private func removeAttachment(at index: Int) {
        let removed = attachments.remove(at: index)
        loadGeneration += 1
        if let pickerIndex = pickerItems.firstIndex(of: removed.pickerItem) {
            ignorePickerChange = true
            pickerItems.remove(at: pickerIndex)
        }
    }

    private func send() {
        // One turn at a time, as in ACP: a new prompt waits for the current turn to end.
        guard canSend, !session.isRunning, model.connection.isLive else { return }
        let t = text
        let a = attachments.map(\.block)
        loadGeneration += 1
        if !pickerItems.isEmpty { ignorePickerChange = true }
        text = ""
        attachments = []
        pickerItems = []
        Platform.haptic(.tap)
        Task { await session.send(text: t, attachments: a) }
    }

    private func loadImages(_ items: [PhotosPickerItem], generation: Int) async {
        var loaded: [DraftAttachment] = []
        for item in items {
            guard loadGeneration == generation else { return }
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            if let block = ImageEncoder.block(from: data) { loaded.append(DraftAttachment(pickerItem: item, block: block)) }
        }
        guard loadGeneration == generation else { return }
        attachments = loaded
    }
}

/// Prepares photos for the agent: downscale to 2048 px and JPEG-encode on
/// iOS so prompts stay well under the bridge's request size limit.
@MainActor
enum ImageEncoder {
    static let maxDimension: CGFloat = 2048

    static func block(from data: Data) -> ContentBlock? {
        #if canImport(UIKit)
            guard let image = UIImage(data: data) else { return nil }
            let longest = max(image.size.width, image.size.height)
            let scale = longest > maxDimension ? maxDimension / longest : 1
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1  // pixels, not points: the default scale would multiply by 2-3
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            guard let jpeg = resized.jpegData(compressionQuality: 0.82) else { return nil }
            return .image(data: jpeg.base64EncodedString(), mimeType: "image/jpeg", uri: nil)
        #else
            return .image(data: data.base64EncodedString(), mimeType: mimeType(for: data), uri: nil)
        #endif
    }

    static func mimeType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        return "image/jpeg"
    }
}
