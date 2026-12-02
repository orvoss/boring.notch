//
//  AIUsageView.swift
//  boringNotch
//

import AppKit
import Defaults
import SwiftUI

struct AIUsageView: View {
    @ObservedObject var manager = AIUsageManager.shared
    @Default(.aiUsageShowRemaining) var showRemaining

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 8) {
                headerStrip(now: context.date)

                if manager.isLoading && manager.providers.isEmpty {
                    loadingState
                } else if !manager.hasAnyConfiguredSource {
                    unconfiguredState
                } else if manager.providers.isEmpty {
                    emptyProvidersState
                } else {
                    providerList(now: context.date)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if manager.providers.isEmpty && !manager.isLoading {
                manager.refresh()
            }
        }
    }

    // MARK: - Top Status Strip

    private func headerStrip(now: Date) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)
                Text("AI USAGE")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(.white.opacity(0.82))
            }

            if let updated = manager.lastUpdated {
                Text("· \(relativeTimestamp(updated, now: now))")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
            }

            if let err = manager.errorMessage, !manager.providers.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .semibold))
                    Text(err.count > 32 ? "PARTIAL" : err)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                .help(err)
            }

            Spacer()

            Button {
                showRemaining.toggle()
            } label: {
                Text(showRemaining ? "LEFT" : "USED")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.1))
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle between used and remaining percentage")

            if manager.isCodexBarAppInstalled {
                Button {
                    openCodexBarApp()
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .help("Open CodexBar")
            }

            Button {
                manager.refresh()
            } label: {
                SpinningRefreshIcon(isSpinning: manager.isLoading)
            }
            .buttonStyle(.plain)
            .help("Refresh usage")
        }
        .padding(.horizontal, 4)
    }

    private var statusDotColor: Color {
        if !manager.hasAnyConfiguredSource || (manager.errorMessage != nil && manager.providers.isEmpty) {
            return Color(red: 0.88, green: 0.42, blue: 0.46)
        }
        if manager.errorMessage != nil {
            return Color(red: 0.90, green: 0.75, blue: 0.48)
        }
        if let maxUsed = manager.highlightedProvider?.criticalUsedPercent {
            return AIProviderUsage.barColor(for: maxUsed, accent: Color(red: 0.45, green: 0.85, blue: 0.62))
        }
        return Color(red: 0.45, green: 0.85, blue: 0.62)
    }

    // MARK: - Provider Rows

    private func providerList(now: Date) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 6) {
                ForEach(manager.providers) { provider in
                    OmarchyProviderUsageRow(provider: provider, showRemaining: showRemaining, now: now)
                }
            }
            .padding(.bottom, 2)
        }
    }

    // MARK: - Empty / Loading States

    private var loadingState: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("FETCHING AI USAGE...")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unconfiguredState: some View {
        HStack(spacing: 12) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color(red: 0.50, green: 0.48, blue: 0.98))
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                )

            VStack(alignment: .leading, spacing: 3) {
                Text("ADD YOUR CLIPROXY KEY IN SETTINGS")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                Text("Settings → AI Usage → CLIProxy (or install CodexBar)")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Spacer()

            Button {
                SettingsWindowController.shared.showWindow()
            } label: {
                Text("SETTINGS")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.white.opacity(0.14))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyProvidersState: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 16))
                .foregroundStyle(.white.opacity(0.55))

            VStack(alignment: .leading, spacing: 3) {
                Text(manager.errorMessage ?? "NO ACTIVE AI ACCOUNTS")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
                Text("Check CLIProxy URL/key in Settings or CodexBar providers.")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.48))
            }

            Spacer()

            Button("RETRY") {
                manager.refresh()
            }
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.white.opacity(0.12))
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openCodexBarApp() {
        let paths = [
            "/Applications/CodexBar.app",
            NSString(string: "~/Applications/CodexBar.app").expandingTildeInPath
        ]
        for path in paths where FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return
        }
    }

    private func relativeTimestamp(_ date: Date, now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 10 { return "just now" }
        if elapsed < 60 { return "\(elapsed)s ago" }
        if elapsed >= 3600 { return "\(elapsed / 3600)h ago" }
        return "\(elapsed / 60)m ago"
    }
}

// MARK: - Refresh Icon

private struct SpinningRefreshIcon: View {
    let isSpinning: Bool
    @State private var angle: Double = 0

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(isSpinning ? 0.95 : 0.65))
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

// MARK: - Omarchy-Style Provider Row (Spacious & Readable)

private struct OmarchyProviderUsageRow: View {
    let provider: AIProviderUsage
    let showRemaining: Bool
    let now: Date

    private var accent: Color { provider.kind.accentColor }

    private var mainWindow: AIUsageWindow? { provider.primary ?? provider.secondary }
    private var subWindow: AIUsageWindow? { provider.primary != nil ? provider.secondary : nil }

    private func display(_ w: AIUsageWindow) -> Double {
        showRemaining ? w.remainingPercent : w.clampedUsedPercent
    }

    private var accountSubtitle: String? {
        if let short = provider.shortAccountLabel, !short.isEmpty {
            return short
        }
        if let plan = provider.planLabel, !plan.isEmpty {
            return plan.uppercased()
        }
        return nil
    }

    private var tooltip: String {
        var lines: [String] = [provider.kind.displayName]
        if let email = provider.accountEmail, !email.isEmpty { lines.append("Account: \(email)") }
        if let plan = provider.planLabel, !plan.isEmpty { lines.append("Plan: \(plan)") }
        func describe(_ fallbackLabel: String, _ w: AIUsageWindow?) {
            guard let w else { return }
            let tag = w.windowTag ?? fallbackLabel
            var line = "\(tag): \(Int(w.clampedUsedPercent.rounded()))% used"
            if let reset = w.formattedReset(relativeTo: now) { line += ", resets \(reset)" }
            lines.append(line)
        }
        describe("Primary", provider.primary)
        describe("Secondary", provider.secondary)
        describe("Tertiary", provider.tertiary)
        if let cost = provider.cost?.formattedSummary { lines.append("Cost: \(cost)") }
        if let err = provider.errorMessage { lines.append("Error: \(err)") }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: 10) {
            // Provider logo badge
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(accent.opacity(0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(accent.opacity(0.36), lineWidth: 1)
                    )
                AIProviderLogoView(kind: provider.kind, size: 15)
            }
            .frame(width: 28, height: 28)

            // Provider + account label
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.kind.displayName)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                if let subtitle = accountSubtitle {
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(width: 116, alignment: .leading)

            if let main = mainWindow {
                VStack(spacing: 5) {
                    windowRow(main, fallbackTag: "5h", tint: accent)

                    if let secondary = subWindow {
                        windowRow(secondary, fallbackTag: "7d", tint: accent.opacity(0.82))
                    }

                    if let footer = footerSummary {
                        Text(footer)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(1)
                    }
                }
            } else if let costSummary = provider.cost?.formattedSummary {
                Text(costSummary)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer()
            } else {
                Text(provider.errorMessage ?? "UNAVAILABLE")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                    .lineLimit(1)
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .help(tooltip)
    }

    private func windowRow(_ window: AIUsageWindow, fallbackTag: String, tint: Color) -> some View {
        let displayPercent = display(window)
        let color = AIProviderUsage.barColor(for: window.clampedUsedPercent, accent: tint)
        let tag = window.windowTag ?? fallbackTag

        return HStack(spacing: 8) {
            Text(tag)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 28, alignment: .leading)
                .lineLimit(1)

            OmarchyBarMeter(
                fraction: displayPercent / 100.0,
                fillColor: color,
                height: 8.5,
                segments: 14
            )

            Text(String(format: "%3d%%", Int(displayPercent.rounded())))
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .frame(width: 38, alignment: .trailing)

            if let reset = window.formattedReset(relativeTo: now) {
                Text(reset)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 52, alignment: .trailing)
                    .lineLimit(1)
            } else {
                Text("—")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.25))
                    .frame(width: 52, alignment: .trailing)
            }
        }
    }

    private var footerSummary: String? {
        var parts: [String] = []
        if let tertiary = provider.tertiary {
            let tag = tertiary.windowTag ?? "3rd"
            parts.append("\(tag) \(Int(display(tertiary).rounded()))%")
        }
        if let costSummary = provider.cost?.formattedSummary {
            parts.append(costSummary)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Omarchy Segmented Bar Meter

struct OmarchyBarMeter: View {
    let fraction: Double
    let fillColor: Color
    var height: CGFloat = 8
    var segments: Int = 10
    var segmentSpacing: CGFloat = 1.5
    var cornerRadius: CGFloat = 1.5

    private var clamped: Double {
        min(max(fraction, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.1))

                Rectangle()
                    .fill(fillColor)
                    .frame(width: max(clamped > 0 ? 3 : 0, width * clamped))
                    .animation(.easeOut(duration: 0.3), value: clamped)
            }
            .mask {
                if segments > 1 {
                    HStack(spacing: segmentSpacing) {
                        ForEach(0..<segments, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: cornerRadius)
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius)
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - Closed Notch Readout (All-Accounts Bar or Readable Wings)

struct AIUsageClosedNotchView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = AIUsageManager.shared
    @Default(.aiUsageShowRemaining) var showRemaining
    @Default(.aiUsageClosedNotchStyle) var style

    var body: some View {
        switch style {
        case .bar:
            allAccountsBarView
        case .wings:
            wingsView
        }
    }

    // MARK: - All-Accounts Bar (Under Notch)

    @ViewBuilder
    private var allAccountsBarView: some View {
        let items = Array(manager.closedNotchProviders.prefix(4))
        if !items.isEmpty {
            let duplicateKinds = Set(
                Dictionary(grouping: items, by: \.kind)
                    .filter { $0.value.count > 1 }
                    .keys
            )

            VStack(spacing: 0) {
                // Match ContentView's idle closed notch width (closedNotchSize.width - 20)
                // so NotchShape's vertical walls (+28 horizontal padding - 12 top corner radii)
                // align flush with the physical MacBook camera notch edges.
                Color.clear
                    .frame(
                        width: max(0, vm.closedNotchSize.width - 20),
                        height: vm.effectiveClosedNotchHeight
                    )

                // Slim all-accounts strip directly below the camera notch
                HStack(spacing: 8) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, provider in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.white.opacity(0.16))
                                .frame(width: 1, height: 11)
                        }
                        closedAccountPill(
                            provider: provider,
                            showAccountTag: duplicateKinds.contains(provider.kind)
                        )
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 1)
                .padding(.bottom, 6)
            }
        }
    }

    private func closedAccountPill(provider: AIProviderUsage, showAccountTag: Bool) -> some View {
        let primary = provider.primary ?? provider.secondary
        let secondary = provider.primary != nil ? provider.secondary : nil
        let critWindow = provider.criticalWindow
        let accent = provider.kind.accentColor

        return HStack(spacing: 4) {
            AIProviderLogoView(kind: provider.kind, size: 11.5)

            if showAccountTag, let tag = provider.compactAccountTag {
                Text(tag)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .fixedSize()
            }

            if let primary {
                let pDisplay = showRemaining ? primary.remainingPercent : primary.clampedUsedPercent
                let pColor = AIProviderUsage.barColor(for: primary.clampedUsedPercent, accent: accent)
                let showBothWindows = shouldShowBothInClosedBar(provider: provider, primary: primary, secondary: secondary)

                if showBothWindows, let secondary {
                    let sDisplay = showRemaining ? secondary.remainingPercent : secondary.clampedUsedPercent
                    let sColor = AIProviderUsage.barColor(for: secondary.clampedUsedPercent, accent: accent.opacity(0.85))
                    let pShort = shortWindowLabel(primary, fallback: "5h")
                    let sShort = shortWindowLabel(secondary, fallback: "7d")

                    HStack(spacing: 2.5) {
                        Text(pShort)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                        Text("\(Int(pDisplay.rounded()))%")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(pColor)
                        Text("·")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.32))
                        Text(sShort)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                        Text("\(Int(sDisplay.rounded()))%")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(sColor)
                    }
                    .fixedSize()
                } else {
                    let shown = critWindow ?? primary
                    let shownDisplay = showRemaining ? shown.remainingPercent : shown.clampedUsedPercent
                    let shownColor = AIProviderUsage.barColor(for: shown.clampedUsedPercent, accent: accent)
                    let shownTag = shortWindowLabel(shown, fallback: "5h")
                    HStack(spacing: 2.5) {
                        if !showAccountTag {
                            Text(shownTag)
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Text("\(Int(shownDisplay.rounded()))%")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(shownColor)
                    }
                    .fixedSize()
                }
            }
        }
    }

    private func shouldShowBothInClosedBar(
        provider: AIProviderUsage,
        primary: AIUsageWindow,
        secondary: AIUsageWindow?
    ) -> Bool {
        guard let secondary else { return false }
        // Always show both 5h and 7d when the windows represent different durations (e.g. Claude 5h + 7d)
        if primary.windowMinutes != secondary.windowMinutes {
            return true
        }
        // For same-duration pools (e.g. Antigravity Gemini + Claude), show both if the secondary pool is actively used
        return secondary.clampedUsedPercent > 0
    }

    private func shortWindowLabel(_ window: AIUsageWindow, fallback: String) -> String {
        guard let tag = window.windowTag else { return fallback }
        if tag.hasSuffix(" GEM") { return "G" }
        if tag.hasSuffix(" CLD") { return "C" }
        return tag
    }

    // MARK: - Compact Wings (Flush Beside Notch, Tighter Than Music Live Activity)

    @ViewBuilder
    private var wingsView: some View {
        let wingProviders = manager.closedNotchWingProviders
        let wingWidth: CGFloat = 21
        let sideHeight = max(20, vm.effectiveClosedNotchHeight - 4)
        let logoSize = min(10, max(8.5, vm.effectiveClosedNotchHeight * 0.30))
        // closedNotchSize.width is hardware aux-area gap + 4pt, giving ~2pt inner buffer
        // per side beside the physical notch while keeping overall width compact.
        let centerSpacerWidth = max(0, vm.closedNotchSize.width)

        if wingProviders.count >= 2 {
            let leftProvider = wingProviders[0]
            let rightProvider = wingProviders[1]

            HStack(spacing: 0) {
                stackedProviderWing(provider: leftProvider, logoSize: logoSize)
                    .frame(width: wingWidth, height: sideHeight, alignment: .center)

                Rectangle()
                    .fill(.black)
                    .frame(width: centerSpacerWidth)

                stackedProviderWing(provider: rightProvider, logoSize: logoSize)
                    .frame(width: wingWidth, height: sideHeight, alignment: .center)
            }
            .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
        } else if let provider = wingProviders.first, let window = provider.criticalWindow {
            let displayPercent = showRemaining ? window.remainingPercent : window.clampedUsedPercent
            let color = AIProviderUsage.barColor(for: window.clampedUsedPercent, accent: provider.kind.accentColor)

            HStack(spacing: 0) {
                // Single-provider left wing: logo over compact 4-segment bar
                VStack(spacing: 2) {
                    AIProviderLogoView(kind: provider.kind, size: min(10.5, max(9, logoSize + 1)))

                    OmarchyBarMeter(
                        fraction: displayPercent / 100.0,
                        fillColor: color,
                        height: 3,
                        segments: 4,
                        segmentSpacing: 1,
                        cornerRadius: 1
                    )
                    .frame(width: 19)
                }
                .frame(width: wingWidth, height: sideHeight, alignment: .center)

                Rectangle()
                    .fill(.black)
                    .frame(width: centerSpacerWidth)

                // Single-provider right wing: percentage over window tag
                VStack(spacing: 0.5) {
                    Text("\(Int(displayPercent.rounded()))%")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    if let tag = window.windowTag {
                        Text(shortWindowLabel(window, fallback: tag))
                            .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .frame(width: wingWidth, height: sideHeight, alignment: .center)
            }
            .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
        }
    }

    @ViewBuilder
    private func stackedProviderWing(provider: AIProviderUsage, logoSize: CGFloat) -> some View {
        if let window = provider.criticalWindow {
            let displayPercent = showRemaining ? window.remainingPercent : window.clampedUsedPercent
            let color = AIProviderUsage.barColor(for: window.clampedUsedPercent, accent: provider.kind.accentColor)

            VStack(spacing: 0.5) {
                AIProviderLogoView(kind: provider.kind, size: logoSize)

                Text("\(Int(displayPercent.rounded()))%")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .offset(y: 0.5)
        }
    }
}
