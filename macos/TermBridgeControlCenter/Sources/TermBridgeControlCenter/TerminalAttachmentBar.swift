import AppKit
import SwiftUI

struct TerminalAttachmentBar: View {
    @ObservedObject var attachments: TerminalAttachments
    let send: () -> Void
    let focusTerminal: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(attachments.items) { item in
                        HStack(spacing: 6) {
                            if let data = item.image?.data, let image = NSImage(data: data) {
                                Image(nsImage: image).resizable().scaledToFit().frame(width: 42, height: 42)
                            } else { Image(systemName: "photo").frame(width: 42, height: 42) }
                            VStack(alignment: .leading) {
                                Text(item.state.label).font(.caption).lineLimit(2)
                                if case .failed = item.state {
                                    Button("重试") { attachments.retry(item.id); focusTerminal() }.font(.caption)
                                }
                            }
                            Button { attachments.remove(item.id); focusTerminal() } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).help("移除图片")
                        }.padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    }
                    if let error = attachments.error { Text(error).font(.caption).foregroundStyle(.red) }
                }
            }
            if !attachments.items.isEmpty || !attachments.draft.isEmpty {
                VStack(alignment: .trailing, spacing: 6) {
                    Button(action: send) {
                        HStack(spacing: 6) {
                            if attachments.pendingSubmission != nil { ProgressView().controlSize(.small) }
                            else { Image(systemName: "arrow.up") }
                            Text(attachments.pendingSubmission == nil ? "发送" : "等待上传")
                        }
                        .frame(minWidth: 76)
                    }
                    .disabled(attachments.pendingSubmission != nil || !attachments.canQueueSubmission)
                    .help("回车发送；图片上传完成后自动提交。Shift+回车换行。")
                    if attachments.pendingSubmission != nil {
                        Button("取消发送") { attachments.cancelSubmission(); focusTerminal() }
                            .buttonStyle(.plain).font(.caption)
                    }
                }
            }
        }.padding(.horizontal, 12).frame(height: 76)
            .background(Color.clear)
    }
}

/// Draft text stays on this Mac while the upload occupies the terminal socket.
/// Reuses the chat editor's paste, IME and Return handling.
@MainActor
final class TerminalAttachmentComposer: NSView, NSTextViewDelegate {
    let input = MacChatTextView()
    var onChange: (() -> Void)?
    private let inputContainer = NSView()
    private let scroll = NSScrollView()
    private let placeholder = NSTextField(labelWithString: "添加说明… 上传时也可输入")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Own rounded translucent capsule layer on a plain NSView because NSScrollView clears
        // its own backing layer background whenever `drawsBackground == false`.
        inputContainer.wantsLayer = true
        inputContainer.layer?.cornerRadius = 8
        inputContainer.layer?.masksToBounds = true
        inputContainer.layer?.borderWidth = 1
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        input.isRichText = false; input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false; input.isAutomaticTextReplacementEnabled = false
        input.font = .systemFont(ofSize: 13); input.textColor = .labelColor
        input.drawsBackground = false
        input.backgroundColor = .clear
        input.insertionPointColor = .labelColor
        input.textContainerInset = NSSize(width: 8, height: 7)
        input.isVerticallyResizable = true; input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]; input.textContainer?.widthTracksTextView = true
        input.delegate = self
        input.onCompositionEnd = { [weak self] in self?.onChange?() }
        input.setAccessibilityLabel("图片说明，上传时也可输入")
        scroll.documentView = input
        placeholder.textColor = .placeholderTextColor; placeholder.font = .systemFont(ofSize: 13)
        inputContainer.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(inputContainer)
        inputContainer.addSubview(scroll)
        inputContainer.addSubview(placeholder)
        NSLayoutConstraint.activate([
            inputContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            inputContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            inputContainer.topAnchor.constraint(equalTo: topAnchor),
            inputContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            scroll.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: inputContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: inputContainer.bottomAnchor),
            placeholder.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 13),
            placeholder.topAnchor.constraint(equalTo: inputContainer.topAnchor, constant: 7),
        ])
        applyTheme(MacTerminalAppearanceSettings.load().resolved(for: NSApp?.effectiveAppearance))
    }
    required init?(coder: NSCoder) { nil }

    func applyTheme(_ theme: ResolvedMacTerminalTheme) {
        appearance = theme.surfaceAppearance
        inputContainer.appearance = theme.surfaceAppearance
        scroll.appearance = theme.surfaceAppearance
        input.appearance = theme.surfaceAppearance
        inputContainer.layer?.backgroundColor = theme.composerFill.cgColor
        inputContainer.layer?.borderColor = theme.composerBorder.cgColor
        input.textColor = theme.foregroundColor
        input.insertionPointColor = theme.caretColor
        var typing = input.typingAttributes
        typing[.foregroundColor] = theme.foregroundColor
        typing[.font] = NSFont.systemFont(ofSize: 13)
        input.typingAttributes = typing
        if let storage = input.textStorage, storage.length > 0 {
            storage.addAttribute(.foregroundColor, value: theme.foregroundColor, range: NSRange(location: 0, length: storage.length))
        }
        placeholder.textColor = theme.composerPlaceholder
    }
    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !input.string.isEmpty
        onChange?()
    }
    func sync(_ text: String) {
        if input.string != text, !input.hasMarkedText() { input.string = text }
        placeholder.isHidden = !input.string.isEmpty
    }
}
