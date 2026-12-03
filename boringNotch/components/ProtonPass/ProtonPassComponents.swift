//
//  ProtonPassComponents.swift
//  boringNotch
//

import AppKit
import SwiftUI

// MARK: - Design Tokens

enum ProtonPassPalette {
    static let violet = Color(red: 0.48, green: 0.36, blue: 1.0)
    static let violetBright = Color(red: 0.62, green: 0.52, blue: 1.0)
    static let emerald = Color(red: 0.45, green: 0.85, blue: 0.62)
    static let amber = Color(red: 0.94, green: 0.74, blue: 0.36)
    static let coral = Color(red: 0.92, green: 0.42, blue: 0.46)

    static let cardFill = Color.white.opacity(0.05)
    static let cardHoverFill = Color.white.opacity(0.085)
    static let cardBorder = Color.white.opacity(0.09)
    static let cardHoverBorder = violet.opacity(0.45)
}

// MARK: - Window Focus Helper

enum ProtonPassWindowFocus {
    @MainActor
    static func enableKeyFocusAndMakeKey(for window: NSWindow?) {
        guard let window else { return }
        if let sky = window as? BoringNotchSkyLightWindow {
            sky.allowsKeyInput = true
        } else if let notch = window as? BoringNotchWindow {
            notch.allowsKeyInput = true
        }
        window.makeKey()
    }

    @MainActor
    static func disableKeyFocusKeepOpen(for window: NSWindow?) {
        guard let window else { return }
        window.makeFirstResponder(nil)
        if let sky = window as? BoringNotchSkyLightWindow {
            sky.allowsKeyInput = false
        } else if let notch = window as? BoringNotchWindow {
            notch.allowsKeyInput = false
        }
        if window.isKeyWindow {
            window.resignKey()
        }
    }

    @MainActor
    static func disableKeyFocusIfAppropriate(for window: NSWindow?, currentView: NotchViews, isOpen: Bool) {
        guard let window else { return }
        // Preserve key input only if Omnia is active and open
        if isOpen && currentView == .omnia {
            return
        }
        disableKeyFocusKeepOpen(for: window)
    }
}

// MARK: - AppKit Search Field for Non-Activating Notch Panel

struct ProtonPassSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTrigger: Int
    var onMoveUp: () -> Void
    var onMoveDown: () -> Void
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusableSearchTextField {
        let field = FocusableSearchTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.textColor = NSColor.white.withAlphaComponent(0.95)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.36),
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            ]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.stringValue = text
        field.onFocusChange = { focused in
            context.coordinator.parent.onFocusChange(focused)
        }
        return field
    }

    func updateNSView(_ nsView: FocusableSearchTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                nsView.focusInsideNotchPanel()
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ProtonPassSearchField
        var lastFocusTrigger: Int = -1

        init(_ parent: ProtonPassSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let newValue = field.stringValue
            if parent.text != newValue {
                parent.text = newValue
            }
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

final class FocusableSearchTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        focusInsideNotchPanel()
        super.mouseDown(with: event)
    }

    @MainActor
    func focusInsideNotchPanel() {
        guard let window = self.window else { return }
        ProtonPassWindowFocus.enableKeyFocusAndMakeKey(for: window)
        window.makeFirstResponder(self)
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = NSColor(red: 0.62, green: 0.52, blue: 1.0, alpha: 1.0)
        }
        onFocusChange?(true)
    }
}

// MARK: - AppKit Secure Field (locked-session lock code)

struct ProtonPassSecureField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTrigger: Int
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusableSecureTextField {
        let field = FocusableSecureTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.textColor = NSColor.white.withAlphaComponent(0.95)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.36),
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            ]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.stringValue = text
        field.onFocusChange = { focused in
            context.coordinator.parent.onFocusChange(focused)
        }
        return field
    }

    func updateNSView(_ nsView: FocusableSecureTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                nsView.focusInsideNotchPanel()
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ProtonPassSecureField
        var lastFocusTrigger: Int = -1

        init(_ parent: ProtonPassSecureField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let newValue = field.stringValue
            if parent.text != newValue {
                parent.text = newValue
            }
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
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
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

final class FocusableSecureTextField: NSSecureTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        focusInsideNotchPanel()
        super.mouseDown(with: event)
    }

    @MainActor
    func focusInsideNotchPanel() {
        guard let window = self.window else { return }
        ProtonPassWindowFocus.enableKeyFocusAndMakeKey(for: window)
        window.makeFirstResponder(self)
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = NSColor(red: 0.62, green: 0.52, blue: 1.0, alpha: 1.0)
        }
        onFocusChange?(true)
    }
}

// MARK: - Window Reader Helper

struct ProtonPassWindowAccessor: NSViewRepresentable {
    let onWindowResolved: (NSWindow?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // The view has no window yet; resolve on the next runloop turn.
        resolveIfChanged(view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Skip the dispatch entirely when the window hasn't changed.
        guard nsView.window !== context.coordinator.lastWindow else { return }
        resolveIfChanged(nsView, context: context)
    }

    private func resolveIfChanged(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            let window = view.window
            guard window !== coordinator.lastWindow else { return }
            coordinator.lastWindow = window
            onWindowResolved(window)
        }
    }

    final class Coordinator {
        weak var lastWindow: NSWindow?
    }
}

// MARK: - Item Badge

struct ProtonPassItemBadge: View {
    let item: ProtonPassItem
    var size: CGFloat = 24

    private var tint: Color {
        if item.type == .login {
            return Self.monogramColor(for: item.title)
        }
        return item.type.accentColor
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27)
                .fill(tint.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.27)
                        .stroke(tint.opacity(0.38), lineWidth: 1)
                )

            if item.type == .login {
                Text(item.monogram)
                    .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
                    .foregroundStyle(tint.opacity(0.98))
            } else {
                Image(systemName: item.type.iconName)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: size, height: size)
    }

    private static let loginPalette: [Color] = [
        Color(red: 0.54, green: 0.44, blue: 1.0),
        Color(red: 0.38, green: 0.72, blue: 0.98),
        Color(red: 0.42, green: 0.84, blue: 0.66),
        Color(red: 0.94, green: 0.72, blue: 0.36),
        Color(red: 0.92, green: 0.48, blue: 0.64),
        Color(red: 0.46, green: 0.82, blue: 0.88),
    ]

    private static func monogramColor(for title: String) -> Color {
        var hash = 5381
        for byte in title.lowercased().utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        return loginPalette[abs(hash) % loginPalette.count]
    }
}

// MARK: - TOTP Countdown Ring

struct TOTPCountdownRing: View {
    let remaining: Int
    let period: Int

    private var progress: Double {
        guard period > 0 else { return 0 }
        return min(max(Double(remaining) / Double(period), 0), 1)
    }

    private var ringColor: Color {
        if remaining <= 5 { return ProtonPassPalette.coral }
        if remaining <= 10 { return ProtonPassPalette.amber }
        return ProtonPassPalette.violetBright
    }

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.35), value: progress)
            }
            .frame(width: 13, height: 13)

            Text("\(remaining)s")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(ringColor)
                .monospacedDigit()
                .frame(minWidth: 20, alignment: .trailing)
        }
    }
}

// MARK: - Click-to-Copy Credential Box

struct CredentialCopyBox: View {
    let field: ProtonPassCopyField
    let isCopied: Bool
    let isRevealed: Bool
    let fallbackTOTP: CachedFallbackTOTP?
    let onCopy: () -> Void
    let onToggleReveal: () -> Void
    var onOpenURL: ((String) -> Void)? = nil

    @State private var isHovered = false

    private var borderColor: Color {
        if isCopied { return ProtonPassPalette.emerald.opacity(0.65) }
        if isHovered { return ProtonPassPalette.cardHoverBorder }
        return ProtonPassPalette.cardBorder
    }

    private var fillColor: Color {
        if isCopied { return ProtonPassPalette.emerald.opacity(0.11) }
        if isHovered { return ProtonPassPalette.cardHoverFill }
        return ProtonPassPalette.cardFill
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Top label + shortcut / copied badge
            HStack(spacing: 6) {
                Text(field.label)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(isCopied ? ProtonPassPalette.emerald : .white.opacity(0.48))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isCopied {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("COPIED")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(ProtonPassPalette.emerald)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                } else if let idx = field.shortcutIndex {
                    Text("⌘\(idx)")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.32))
                }
            }

            // Value + trailing inline action buttons
            HStack(alignment: field.kind == .multiline ? .top : .center, spacing: 8) {
                valueContent
                    .frame(maxWidth: .infinity, alignment: .leading)

                trailingControls
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(fillColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(borderColor, lineWidth: 1)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            onCopy()
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private var valueContent: some View {
        switch field.kind {
        case .plain:
            Text(field.value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.middle)

        case .secret:
            Text(isRevealed ? field.value : maskedBullets(for: field.value))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(isRevealed ? 0.96 : 0.78))
                .lineLimit(1)
                .truncationMode(.tail)

        case .cardNumber:
            Text(isRevealed ? field.formattedCardNumber : field.maskedCardNumber)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)

        case .totp:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let params = field.totpParameters {
                    let snapshot = TOTPGenerator.generate(parameters: params, at: context.date)
                    HStack(spacing: 10) {
                        Text(snapshot.formattedCode)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .tracking(1.4)
                            .foregroundStyle(.white)
                            .monospacedDigit()

                        Spacer(minLength: 4)

                        TOTPCountdownRing(remaining: snapshot.remainingSeconds, period: snapshot.period)
                    }
                } else if let fallback = fallbackTOTP, fallback.isValid(at: context.date) {
                    let code = fallback.code
                    let display = code.count == 6
                        ? "\(code.prefix(3)) \(code.suffix(3))"
                        : code
                    let remaining = max(1, Int(ceil(fallback.expiresAt.timeIntervalSince(context.date))))
                    HStack(spacing: 8) {
                        Text(display)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .tracking(1.4)
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        Spacer(minLength: 4)
                        Text("\(remaining)s")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                            .monospacedDigit()
                        Text("CLI")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.4))
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.4))
                        Text("Click to fetch TOTP")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }

        case .url:
            Text(ProtonPassItem.extractHost(from: field.value) ?? field.value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ProtonPassPalette.violetBright)
                .lineLimit(1)
                .truncationMode(.middle)

        case .multiline:
            Text(field.value)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        HStack(spacing: 6) {
            if field.kind == .secret || field.kind == .cardNumber {
                Button {
                    onToggleReveal()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .help(isRevealed ? "Hide" : "Reveal")
            }

            if field.kind == .url, let onOpenURL {
                Button {
                    onOpenURL(field.value)
                } label: {
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
                .help("Open in browser")
            }

            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isCopied ? ProtonPassPalette.emerald : .white.opacity(isHovered ? 0.85 : 0.42))
                .frame(width: 18, height: 18)
        }
    }

    private func maskedBullets(for value: String) -> String {
        let count = min(max(value.count, 8), 16)
        return String(repeating: "•", count: count)
    }
}

// MARK: - 60s Keep-Open Countdown Pill

struct ProtonPassKeepOpenPill: View {
    let deadline: Date
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            HStack(spacing: 4) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8.5, weight: .bold))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
                    Text("\(remaining)s")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                }
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.7)
            }
            .foregroundStyle(ProtonPassPalette.violetBright)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(ProtonPassPalette.violet.opacity(0.18))
                    .overlay(
                        Capsule()
                            .stroke(ProtonPassPalette.violet.opacity(0.45), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .help("Staying open so you can copy more fields — click to close now")
    }
}

// MARK: - Refresh Spinner

struct ProtonPassRefreshIcon: View {
    let isSpinning: Bool
    @State private var angle: Double = 0

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.white.opacity(isSpinning ? 0.95 : 0.55))
            .rotationEffect(.degrees(angle))
            .onAppear {
                if isSpinning { startSpinning() }
            }
            .onChange(of: isSpinning) { _, spinning in
                if spinning {
                    startSpinning()
                } else {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { angle = 0 }
                }
            }
    }

    private func startSpinning() {
        angle = 0
        withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
            angle = 360
        }
    }
}
