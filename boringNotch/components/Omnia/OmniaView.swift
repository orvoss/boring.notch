//
//  OmniaView.swift
//  boringNotch
//
//  The open-notch omnia tab: a compact master-detail inbox (chat list on the left,
//  conversation on the right) with sign-in, loading and error states.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Palette

private enum OmniaViewPalette {
    static let errorRed = Color(red: 0.88, green: 0.42, blue: 0.46)
    static let warningAmber = Color(red: 0.90, green: 0.75, blue: 0.48)
    static let divider = Color.white.opacity(0.08)
    static let cardFill = Color.white.opacity(0.04)
    static let cardStroke = Color.white.opacity(0.08)
}

// MARK: - OmniaView

struct OmniaView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = OmniaManager.shared

    @State private var showBridgePopover = false

    private let listWidth: CGFloat = 232

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if let copied = manager.copiedCodeFeedback {
                    copiedToast(copied)
                        .padding(.top, 6)
                        .padding(.trailing, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .animation(.smooth, value: manager.copiedCodeFeedback)
            .onAppear {
                manager.startIfEnabled()
            }
            .onChange(of: showBridgePopover) { _, isShown in
                vm.setOmniaPopover("bridge", active: isShown)
            }
            .onDisappear {
                if showBridgePopover {
                    showBridgePopover = false
                    vm.setOmniaPopover("bridge", active: false)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if !manager.isSignedIn {
            signedOutState
        } else if !manager.hasCompletedInitialSync && manager.chats.isEmpty {
            connectingState
        } else {
            inbox
        }
    }

    // MARK: - Toast

    private func copiedToast(_ code: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(manager.accentColor)
            Text("Copied \(code)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.85))
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
        )
    }

    // MARK: - Signed Out

    private var signedOutState: some View {
        VStack(spacing: 10) {
            OmniaLogoIcon(size: 24, color: OmniaBrand.purple)

            VStack(spacing: 4) {
                Text("Connect to omnia")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                Text("Sign in to your omnia homeserver in Settings to view and reply to messages.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                SettingsWindowController.shared.showWindow()
            } label: {
                Text("Open settings")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(OmniaBrand.purpleBadge))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(width: 320)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(OmniaViewPalette.cardFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(OmniaViewPalette.cardStroke, lineWidth: 1)
                )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Connecting

    @ViewBuilder
    private var connectingState: some View {
        if let error = manager.connectionError {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(OmniaViewPalette.warningAmber)
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(maxWidth: 300)
                Button {
                    manager.reconnect()
                } label: {
                    Text("Retry")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting to omnia…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Inbox (master-detail)

    private var inbox: some View {
        HStack(spacing: 0) {
            listColumn
                .frame(width: listWidth)
                .frame(maxHeight: .infinity)

            Rectangle()
                .fill(OmniaViewPalette.divider)
                .frame(width: 1)
                .frame(maxHeight: .infinity)

            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let selected = manager.selectedChat {
            OmniaConversationView(chat: selected)
        } else {
            VStack(spacing: 8) {
                OmniaLogoIcon(size: 22, color: .white.opacity(0.25))
                Text("Select a conversation")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.4))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - List column

    private var listColumn: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 8)
                .padding(.vertical, 5)

            if let error = manager.connectionError {
                connectionStrip(error)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            }

            chatList
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 3) {
            ForEach(OmniaInboxFilter.allCases) { filter in
                filterPill(filter)
            }

            Spacer(minLength: 2)

            if let noteID = manager.noteToSelfChatID {
                toolbarIconButton(systemName: "note.text", help: "Note to self") {
                    if !manager.filteredChats.contains(where: { $0.id == noteID }) {
                        manager.activeFilter = .all
                    }
                    manager.selectChat(noteID)
                }
            }

            if !manager.bridgeIssues.isEmpty {
                bridgeHealthButton
            }

            if manager.isOmniaAppInstalled {
                toolbarIconButton(systemName: "arrow.up.forward.square", help: "Open omnia") {
                    manager.openOmniaApp()
                }
            }
        }
    }

    private func filterPill(_ filter: OmniaInboxFilter) -> some View {
        let isActive = manager.activeFilter == filter
        let codeCount = manager.verificationCodeChatsCount

        return Button {
            manager.activeFilter = filter
        } label: {
            HStack(spacing: 3) {
                Text(filter.label)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)

                if filter == .codes, codeCount > 0 {
                    Text("\(codeCount)")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 13, minHeight: 13)
                        .background(Capsule().fill(manager.accentColor))
                }
            }
            .fixedSize()
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.55))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(isActive ? Color.white.opacity(0.16) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func toolbarIconButton(
        systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var bridgeHealthButton: some View {
        let tint = manager.hasBridgeError ? OmniaViewPalette.errorRed : OmniaViewPalette.warningAmber

        return Button {
            showBridgePopover.toggle()
        } label: {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(tint)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Bridge status")
        .popover(isPresented: $showBridgePopover, arrowEdge: .bottom) {
            bridgePopoverContent
        }
    }

    private var bridgePopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bridge status")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)

            ForEach(manager.bridgeIssues) { issue in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(issue.severity == .error ? OmniaViewPalette.errorRed : OmniaViewPalette.warningAmber)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(issue.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(issue.severity == .error ? "Error" : "Warning")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 200, maxWidth: 260, alignment: .leading)
    }

    private func connectionStrip(_ error: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(OmniaViewPalette.warningAmber)

            Text(error)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(error)

            Spacer(minLength: 2)

            Button {
                manager.reconnect()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Retry")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(OmniaViewPalette.warningAmber.opacity(0.12))
        )
    }

    // MARK: Chat list

    @ViewBuilder
    private var chatList: some View {
        let chats = manager.filteredChats

        if chats.isEmpty {
            emptyListState
        } else {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 2) {
                        ForEach(chats) { chat in
                            OmniaChatRow(
                                chat: chat,
                                avatar: chat.avatarMXC.flatMap { manager.avatarImages[$0] },
                                isSelected: manager.selectedChatID == chat.id,
                                accent: manager.accentColor,
                                now: context.date,
                                onSelect: { manager.selectChat(chat.id) },
                                onCopyCode: { code in manager.copyVerificationCode(code, for: chat) },
                                onDropFile: { providers in handleDrop(providers, onto: chat) }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
            }
        }
    }

    private var emptyListState: some View {
        VStack(spacing: 6) {
            switch manager.activeFilter {
            case .unread:
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(.white.opacity(0.3))
                Text("All caught up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                Button {
                    manager.activeFilter = .all
                } label: {
                    Text("Show all chats")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            case .codes:
                Image(systemName: "number.square")
                    .font(.system(size: 18))
                    .foregroundStyle(.white.opacity(0.3))
                Text("No verification codes")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
            case .all:
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 18))
                    .foregroundStyle(.white.opacity(0.3))
                Text("No conversations yet")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 16)
    }

    // MARK: Drag and drop

    private func handleDrop(_ providers: [NSItemProvider], onto chat: OmniaChat) -> Bool {
        let typeID = UTType.fileURL.identifier
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(typeID) }) else {
            return false
        }
        vm.dropEvent = true
        let target = manager
        provider.loadItem(forTypeIdentifier: typeID, options: nil) { item, _ in
            var fileURL: URL?
            if let data = item as? Data {
                fileURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                fileURL = url
            } else if let url = item as? NSURL {
                fileURL = url as URL
            }
            guard let fileURL else { return }
            Task { @MainActor in
                await target.sendFile(to: chat, fileURL: fileURL)
            }
        }
        return true
    }
}

// MARK: - Chat Row

private struct OmniaChatRow: View {
    let chat: OmniaChat
    let avatar: NSImage?
    let isSelected: Bool
    let accent: Color
    let now: Date
    let onSelect: () -> Void
    let onCopyCode: (String) -> Void
    let onDropFile: ([NSItemProvider]) -> Bool

    @State private var isDropTargeted = false

    private var isSnoozed: Bool {
        if let until = chat.snoozedUntil {
            return until > now
        }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            OmniaAvatarView(
                name: chat.displayName,
                image: avatar,
                networks: chat.networks,
                size: 28
            )

            VStack(alignment: .leading, spacing: 2) {
                topLine
                bottomLine
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(isDropTargeted ? accent : Color.clear, lineWidth: 1.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            onDropFile(providers)
        }
    }

    private var rowFill: Color {
        if isDropTargeted { return accent.opacity(0.14) }
        if isSelected { return accent.opacity(0.18) }
        return Color.clear
    }

    // MARK: Top line

    private var topLine: some View {
        HStack(spacing: 4) {
            Text(chat.displayName)
                .font(.system(size: 11.5, weight: chat.isUnread ? .bold : .medium))
                .foregroundStyle(.white.opacity(chat.isUnread ? 0.97 : 0.82))
                .lineLimit(1)
                .truncationMode(.tail)

            if chat.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.white.opacity(0.4))
            }
            if chat.isMuted {
                Image(systemName: "bell.slash.fill")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.white.opacity(0.4))
            }
            if isSnoozed {
                Image(systemName: "clock.fill")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.white.opacity(0.4))
            }

            Spacer(minLength: 2)

            Text(Self.compactTime(chat.lastMessageTimestamp, relativeTo: now))
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.4))
                .lineLimit(1)
                .fixedSize()
        }
    }

    // MARK: Bottom line

    private var bottomLine: some View {
        HStack(spacing: 4) {
            Group {
                if !chat.typingUsers.isEmpty {
                    Text("Typing…")
                        .foregroundStyle(accent)
                } else {
                    Text(chat.lastMessage?.previewText ?? "")
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .font(.system(size: 10.5))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingBadge
        }
    }

    @ViewBuilder
    private var trailingBadge: some View {
        if let code = chat.verificationCode {
            Button {
                onCopyCode(code)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 7.5, weight: .semibold))
                    Text("Copy \(code)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(accent))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("Copy verification code")
        } else if chat.isUnread {
            if chat.unreadCount > 0 {
                Text(chat.unreadCount > 99 ? "99+" : "\(chat.unreadCount)")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(chat.isMuted ? 0.85 : 1))
                    .padding(.horizontal, 5)
                    .frame(minWidth: 15, minHeight: 15)
                    .background(
                        Capsule().fill(chat.isMuted ? Color.gray.opacity(0.5) : accent)
                    )
                    .fixedSize()
            } else if chat.isMarkedUnread {
                Circle()
                    .fill(chat.isMuted ? Color.gray.opacity(0.5) : accent)
                    .frame(width: 8, height: 8)
            }
        }
    }

    // MARK: Time

    private static func compactTime(_ date: Date, relativeTo now: Date) -> String {
        guard date != .distantPast else { return "" }
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        if seconds < 604_800 { return "\(seconds / 86_400)d" }
        return "\(seconds / 604_800)w"
    }
}
