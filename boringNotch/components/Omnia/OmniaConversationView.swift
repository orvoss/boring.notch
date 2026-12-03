//
//  OmniaConversationView.swift
//  boringNotch
//
//  Compact in-notch conversation for a single omnia chat: header actions (verification code,
//  mark as read, snooze, open in omnia), a mini-timeline with quick reactions, and a quick reply composer.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Conversation View

struct OmniaConversationView: View {
    let chat: OmniaChat

    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = OmniaManager.shared

    @State private var showSnoozePopover: Bool = false
    @State private var hoveredMessageID: String?
    @State private var isDropTargeted: Bool = false

    private static let bottomAnchorID = "omnia-timeline-bottom"

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    // MARK: Derived state

    /// The snooze end date, only while it is still in the future.
    private var activeSnooze: Date? {
        if let until = chat.snoozedUntil, until > Date() { return until }
        return nil
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { manager.draft(for: chat.id) },
            set: { manager.setDraft($0, for: chat.id) }
        )
    }

    private var isDraftBlank: Bool {
        manager.draft(for: chat.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            thinDivider
            timeline
            if let err = manager.sendError {
                sendErrorBar(err)
            }
            thinDivider
            composerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { dropOverlay }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onAppear {
            if manager.selectedChatID != chat.id {
                manager.selectChat(chat.id)
            }
        }
        .onChange(of: chat.effectiveSendRoomID) { oldRoomID, _ in
            manager.stopTypingIfNeeded(inRoomID: oldRoomID)
        }
        .onDisappear {
            manager.stopTypingIfNeeded(inRoomID: chat.effectiveSendRoomID)
            if manager.isComposing {
                manager.endComposing()
            }
            if showSnoozePopover {
                showSnoozePopover = false
                vm.setOmniaPopover("snooze", active: false)
            }
        }
    }

    private var thinDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.08))
            .frame(height: 1)
    }

    // MARK: Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            OmniaAvatarView(
                name: chat.displayName,
                image: chat.avatarMXC.flatMap { manager.avatarImages[$0] },
                networks: chat.networks,
                size: 22
            )

            VStack(alignment: .leading, spacing: 0) {
                Text(chat.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                subtitle
            }

            Spacer(minLength: 4)

            if let code = chat.verificationCode {
                Button {
                    manager.copyVerificationCode(code, for: chat)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 8, weight: .semibold))
                        Text(code)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(manager.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(manager.accentColor.opacity(0.2)))
                    .overlay(Capsule().strokeBorder(manager.accentColor.opacity(0.4), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Copy verification code")
            }

            if chat.isUnread {
                OmniaHeaderIconButton(systemName: "checkmark.circle", help: "Mark as read") {
                    Task { await manager.markAsRead(chat) }
                }
            }

            OmniaHeaderIconButton(
                systemName: activeSnooze != nil ? "moon.zzz.fill" : "clock",
                tint: activeSnooze != nil ? manager.accentColor : nil,
                help: activeSnooze != nil ? "Snoozed — change or remove" : "Snooze"
            ) {
                showSnoozePopover.toggle()
            }
            .popover(isPresented: $showSnoozePopover, arrowEdge: .bottom) {
                snoozePopoverContent
            }
            .onChange(of: showSnoozePopover) { _, isShown in
                vm.setOmniaPopover("snooze", active: isShown)
            }

            OmniaHeaderIconButton(systemName: "arrow.up.forward.square", help: "Open in omnia") {
                manager.openOmniaApp(roomID: chat.effectiveSendRoomID)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    @ViewBuilder
    private var subtitle: some View {
        if let until = activeSnooze {
            Text("Snoozed until \(Self.snoozeLabel(for: until))")
                .font(.system(size: 9.5))
                .foregroundStyle(Color.white.opacity(0.5))
                .lineLimit(1)
        } else if !chat.networks.isEmpty {
            HStack(spacing: 3) {
                if chat.isEncryptedRoom {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 7.5))
                }
                Text(chat.networks.map(\.displayName).joined(separator: " · "))
                    .lineLimit(1)
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Color.white.opacity(0.5))
        } else if chat.isEncryptedRoom {
            HStack(spacing: 3) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 7.5))
                Text("Encrypted")
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Color.white.opacity(0.5))
        }
    }

    private static func snoozeLabel(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    // MARK: Snooze popover

    private var snoozePopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            OmniaSnoozeOptionRow(title: "In 30 minutes", systemName: "clock") {
                snooze(until: Date().addingTimeInterval(30 * 60))
            }
            OmniaSnoozeOptionRow(title: "In 1 hour", systemName: "clock") {
                snooze(until: Date().addingTimeInterval(60 * 60))
            }
            OmniaSnoozeOptionRow(title: "In 3 hours", systemName: "clock") {
                snooze(until: Date().addingTimeInterval(3 * 60 * 60))
            }
            OmniaSnoozeOptionRow(title: "Tomorrow at 9:00 AM", systemName: "sunrise") {
                snooze(until: Self.tomorrowAtNine())
            }
            if activeSnooze != nil {
                Divider().padding(.vertical, 2)
                OmniaSnoozeOptionRow(title: "Remove snooze", systemName: "bell", isDestructive: true) {
                    showSnoozePopover = false
                    Task { await manager.unsnoozeChat(chat) }
                }
            }
        }
        .padding(6)
        .frame(width: 180)
    }

    private func snooze(until date: Date) {
        showSnoozePopover = false
        Task { await manager.snoozeChat(chat, until: date) }
    }

    /// 9:00 AM tomorrow in the current calendar.
    private static func tomorrowAtNine() -> Date {
        let calendar = Calendar.current
        let now = Date()
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(24 * 60 * 60)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
            ?? tomorrow
    }

    // MARK: Timeline

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 5) {
                    let messages = manager.activeMessages
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, msg in
                        messageRow(msg, previous: index > 0 ? messages[index - 1] : nil)
                    }

                    if !chat.typingUsers.isEmpty {
                        typingRow
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorID)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .overlay {
                if manager.isLoadingMessages && manager.activeMessages.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                } else if manager.activeMessages.isEmpty {
                    Text("No recent messages")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.5))
                }
            }
            .onAppear { scrollToBottom(proxy, animated: false) }
            .onChange(of: chat.id) { scrollToBottom(proxy, animated: false) }
            .onChange(of: manager.activeMessages.last?.id) { scrollToBottom(proxy, animated: true) }
            .onChange(of: chat.typingUsers) { scrollToBottom(proxy, animated: true) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private var typingRow: some View {
        let names = chat.typingUsers.joined(separator: ", ")
        let verb = chat.typingUsers.count == 1 ? "is" : "are"
        return Text("\(names) \(verb) typing…")
            .font(.system(size: 10))
            .italic()
            .foregroundStyle(Color.white.opacity(0.5))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Message row

    @ViewBuilder
    private func messageRow(_ msg: OmniaMessage, previous: OmniaMessage?) -> some View {
        let showSender = !chat.isDirect && !msg.isFromMe && previous?.senderID != msg.senderID
        let canReact = !msg.isRedacted && !msg.isLocalEcho

        VStack(alignment: msg.isFromMe ? .trailing : .leading, spacing: 2) {
            if showSender {
                Text(msg.senderName)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
                    .padding(.horizontal, 4)
            }

            bubble(for: msg)

            if !msg.reactions.isEmpty {
                reactionsStrip(for: msg)
            }

            if manager.accountData.appearanceShowMessageTimes {
                Text(Self.timeFormatter.string(from: msg.timestamp))
                    .font(.system(size: 8.5))
                    .foregroundStyle(Color.white.opacity(0.35))
                    .padding(.horizontal, 4)
            }
        }
        .padding(msg.isFromMe ? .leading : .trailing, 36)
        .frame(maxWidth: .infinity, alignment: msg.isFromMe ? .trailing : .leading)
        .contentShape(Rectangle())
        .overlay(alignment: msg.isFromMe ? .topLeading : .topTrailing) {
            if canReact && hoveredMessageID == msg.id {
                quickReactBar(for: msg)
                    .transition(.opacity)
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredMessageID = msg.id
            } else if hoveredMessageID == msg.id {
                hoveredMessageID = nil
            }
        }
    }

    private func bubble(for msg: OmniaMessage) -> some View {
        let isMuted = msg.isRedacted || msg.isEncrypted
        let fill: Color = msg.isFromMe
            ? manager.myBubbleColor.opacity(msg.isLocalEcho ? 0.65 : 0.92)
            : manager.otherBubbleColor
        let text = msg.body.isEmpty ? msg.previewText : msg.body

        return VStack(alignment: .leading, spacing: 4) {
            if let replyBody = msg.replyToBody {
                replyQuote(sender: msg.replyToSender, body: replyBody)
            }

            if let mxc = msg.mediaThumbnailMXC, let thumb = manager.mediaImages[mxc] {
                Image(nsImage: thumb)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 130, maxHeight: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if isMuted {
                Text(msg.previewText)
                    .font(.system(size: 11.5))
                    .italic()
                    .foregroundStyle(Color.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !text.isEmpty {
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(fill)
        )
    }

    private func replyQuote(sender: String?, body: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(manager.accentColor)
                .frame(width: 2)
            VStack(alignment: .leading, spacing: 0) {
                if let sender, !sender.isEmpty {
                    Text(sender)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .lineLimit(1)
                }
                Text(body)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.black.opacity(0.2))
        )
    }

    // MARK: Reactions

    private func quickReactBar(for msg: OmniaMessage) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(manager.favouriteReactions.prefix(6).enumerated()), id: \.offset) { _, emoji in
                Button {
                    Task { await manager.toggleReaction(on: msg, emoji: emoji) }
                } label: {
                    Text(emoji)
                        .font(.system(size: 12))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 3)
        .background(Capsule().fill(Color.black.opacity(0.85)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
    }

    private func reactionsStrip(for msg: OmniaMessage) -> some View {
        HStack(spacing: 4) {
            ForEach(msg.reactions) { r in
                Button {
                    Task { await manager.toggleReaction(on: msg, emoji: r.emoji) }
                } label: {
                    Text(Self.reactionLabel(r))
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(r.includesMe ? manager.accentColor.opacity(0.28) : Color.white.opacity(0.1))
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                r.includesMe ? manager.accentColor.opacity(0.7) : Color.white.opacity(0.08),
                                lineWidth: 0.5
                            )
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private static func reactionLabel(_ r: OmniaReactionSummary) -> String {
        r.count > 1 ? "\(r.emoji) \(r.count)" : r.emoji
    }

    // MARK: Error bar

    private func sendErrorBar(_ message: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
            Text(message)
                .font(.system(size: 10))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.14))
    }

    // MARK: Composer

    @ViewBuilder
    private var composerBar: some View {
        if chat.isEncryptedRoom {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                Text("Encrypted chat — reply in omnia")
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    manager.openOmniaApp(roomID: chat.effectiveSendRoomID)
                } label: {
                    Text("Open in omnia")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(manager.accentColor)
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(Color.white.opacity(0.55))
            .padding(.horizontal, 10)
            .frame(height: 34)
        } else {
            let sendingHere = manager.isSending(in: chat)

            HStack(spacing: 6) {
                OmniaReplyTextField(
                    text: draftBinding,
                    placeholder: "Reply…",
                    isComposing: manager.isComposing,
                    accentColor: NSColor(manager.accentColor),
                    onTextChange: { newText in
                        let hasContent = !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        manager.notifyTyping(in: chat, typing: hasContent)
                    },
                    onSubmit: { submitReply() },
                    onEscape: {
                        manager.notifyTyping(in: chat, typing: false)
                        manager.endComposing()
                    },
                    onFocusChange: { focused in
                        if focused {
                            manager.beginComposing()
                        } else {
                            manager.endComposing()
                            manager.notifyTyping(in: chat, typing: false)
                        }
                    }
                )
                .frame(height: 18)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.08)))

                Button {
                    submitReply()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(manager.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(isDraftBlank || sendingHere)
                .opacity(isDraftBlank || sendingHere ? 0.4 : 1)
                .help("Send reply")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
        }
    }

    private func submitReply() {
        let text = manager.draft(for: chat.id)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !manager.isSending(in: chat) else { return }
        manager.notifyTyping(in: chat, typing: false)
        Task { await manager.sendReply(to: chat, text: text) }
    }

    // MARK: Drag and drop

    @ViewBuilder
    private var dropOverlay: some View {
        if isDropTargeted {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.55))
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        manager.accentColor.opacity(0.85),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                    )
                Text("Drop file to send")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(2)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        // Keep the notch open while the drop is processed.
        vm.dropEvent = true

        let chat = chat
        let manager = manager
        for provider in fileProviders {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else if let nsurl = item as? NSURL {
                    url = nsurl as URL
                } else {
                    url = nil
                }
                guard let url else { return }
                Task { @MainActor in
                    await manager.sendFile(to: chat, fileURL: url)
                }
            }
        }
        return true
    }
}

// MARK: - Header icon button

private struct OmniaHeaderIconButton: View {
    let systemName: String
    var tint: Color? = nil
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint ?? Color.white.opacity(isHovering ? 0.95 : 0.7))
                .frame(width: 22, height: 22)
                .background(
                    Circle().fill(Color.white.opacity(isHovering ? 0.12 : 0))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

// MARK: - Snooze option row

private struct OmniaSnoozeOptionRow: View {
    let title: String
    let systemName: String
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemName)
                    .font(.system(size: 11))
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDestructive ? Color.red : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(isHovering ? 0.1 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - AppKit Reply Field for Non-Activating Notch Panel

private struct OmniaReplyTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isComposing: Bool
    let accentColor: NSColor
    var onTextChange: (String) -> Void
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusableOmniaReplyField {
        let field = FocusableOmniaReplyField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        field.textColor = NSColor.white.withAlphaComponent(0.95)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.4),
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
            ]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.stringValue = text
        field.caretColor = accentColor
        field.onFocusChange = { focused in
            context.coordinator.parent.onFocusChange(focused)
        }
        return field
    }

    func updateNSView(_ nsView: FocusableOmniaReplyField, context: Context) {
        context.coordinator.parent = self
        nsView.caretColor = accentColor
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastIsComposing && !isComposing && nsView.currentEditor() != nil {
            nsView.blurInsideNotchPanel()
        }
        context.coordinator.lastIsComposing = isComposing
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OmniaReplyTextField
        var lastIsComposing: Bool = false

        init(_ parent: OmniaReplyTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let newValue = field.stringValue
            if parent.text != newValue {
                parent.text = newValue
            }
            parent.onTextChange(newValue)
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? FocusableOmniaReplyField,
               let editor = field.currentEditor() as? NSTextView {
                editor.insertionPointColor = field.caretColor
            }
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if let field = control as? FocusableOmniaReplyField {
                    field.blurInsideNotchPanel()
                }
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

private final class FocusableOmniaReplyField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?
    var caretColor: NSColor = NSColor(red: 0.569, green: 0.443, blue: 0.976, alpha: 1.0)

    override func mouseDown(with event: NSEvent) {
        focusInsideNotchPanel()
        super.mouseDown(with: event)
    }

    @MainActor
    func focusInsideNotchPanel() {
        guard let window = self.window else { return }
        if let sky = window as? BoringNotchSkyLightWindow {
            sky.allowsKeyInput = true
        } else if let notch = window as? BoringNotchWindow {
            notch.allowsKeyInput = true
        }
        onFocusChange?(true)
        window.makeKey()
        window.makeFirstResponder(self)
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = caretColor
        }
    }

    @MainActor
    func blurInsideNotchPanel() {
        guard let window = self.window else { return }
        if currentEditor() != nil {
            window.makeFirstResponder(nil)
        }
    }
}
