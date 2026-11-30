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
    @State private var copiedInstallCommand = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 6) {
                headerStrip(now: context.date)

                if manager.isLoading && manager.providers.isEmpty {
                    loadingState
                } else if manager.detectedCLIPath == nil {
                    missingCLIState
                } else if manager.providers.isEmpty {
                    emptyProvidersState
                } else {
                    providerList(now: context.date)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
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
                    .frame(width: 5, height: 5)
                Text("AI USAGE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(.white.opacity(0.75))
            }

            if let updated = manager.lastUpdated {
                Text("· \(relativeTimestamp(updated, now: now))")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.38))
            }

            if let err = manager.errorMessage, !manager.providers.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text(err.count > 28 ? "STALE" : err)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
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
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle between used and remaining percentage")

            if manager.isCodexBarAppInstalled {
                Button {
                    openCodexBarApp()
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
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
        if manager.detectedCLIPath == nil || manager.errorMessage != nil {
            return Color(red: 0.88, green: 0.42, blue: 0.46)
        }
        if let maxUsed = manager.highlightedProvider?.criticalUsedPercent {
            return AIProviderUsage.barColor(for: maxUsed, accent: Color(red: 0.45, green: 0.85, blue: 0.62))
        }
        return Color(red: 0.45, green: 0.85, blue: 0.62)
    }

    // MARK: - Provider Rows

    private func providerList(now: Date) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 5) {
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
            Text("FETCHING CODEXBAR USAGE...")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var missingCLIState: some View {
        HStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color(red: 0.48, green: 0.64, blue: 0.97))
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                )

            VStack(alignment: .leading, spacing: 3) {
                Text("CODEXBAR CLI NOT DETECTED")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                Text("brew install --cask steipete/tap/codexbar")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }

            Spacer()

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install --cask steipete/tap/codexbar", forType: .string)
                copiedInstallCommand = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copiedInstallCommand = false
                }
            } label: {
                Text(copiedInstallCommand ? "COPIED" : "COPY")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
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
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.5))

            VStack(alignment: .leading, spacing: 2) {
                Text(manager.errorMessage ?? "NO ACTIVE AI PROVIDERS")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text("Enable providers in CodexBar, then hit refresh.")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }

            Spacer()

            Button("RETRY") {
                manager.refresh()
            }
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.white.opacity(0.12))
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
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
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(isSpinning ? 0.95 : 0.6))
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

// MARK: - Omarchy-Style Provider Row

private struct OmarchyProviderUsageRow: View {
    let provider: AIProviderUsage
    let showRemaining: Bool
    let now: Date

    private var accent: Color { provider.kind.accentColor }

    /// Main bar window: primary, falling back to secondary when primary is missing.
    private var mainWindow: AIUsageWindow? { provider.primary ?? provider.secondary }
    /// Secondary bar only shown beneath a real primary bar.
    private var subWindow: AIUsageWindow? { provider.primary != nil ? provider.secondary : nil }

    private func display(_ w: AIUsageWindow) -> Double {
        showRemaining ? w.remainingPercent : w.clampedUsedPercent
    }

    private var labelSubtitle: String? {
        let tag = mainWindow?.windowTag
        let plan = provider.planLabel?.uppercased()
        switch (tag, plan) {
        case let (t?, p?) where !p.isEmpty: return "\(t) · \(p)"
        case let (t?, _): return t
        case let (_, p?) where !p.isEmpty: return p
        default: return nil
        }
    }

    private var tooltip: String {
        var lines: [String] = [provider.kind.displayName]
        if let plan = provider.planLabel, !plan.isEmpty { lines.append("Plan: \(plan)") }
        if let email = provider.accountEmail, !email.isEmpty { lines.append("Account: \(email)") }
        func describe(_ label: String, _ w: AIUsageWindow?) {
            guard let w else { return }
            var line = "\(label): \(Int(w.clampedUsedPercent.rounded()))% used"
            if let tag = w.windowTag { line += " (\(tag))" }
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
                RoundedRectangle(cornerRadius: 4)
                    .fill(accent.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(accent.opacity(0.32), lineWidth: 1)
                    )
                AIProviderLogoView(kind: provider.kind, size: 13)
            }
            .frame(width: 22, height: 22)

            // Provider label
            VStack(alignment: .leading, spacing: 1) {
                Text(provider.kind.displayName)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)

                if let subtitle = labelSubtitle {
                    Text(subtitle)
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                }
            }
            .frame(width: 74, alignment: .leading)

            if let main = mainWindow {
                mainContent(main)
            } else if let costSummary = provider.cost?.formattedSummary {
                Text(costSummary)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer()
            } else {
                Text(provider.errorMessage ?? "UNAVAILABLE")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                    .lineLimit(1)
                Spacer()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.white.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.07), lineWidth: 1)
                )
        )
        .help(tooltip)
    }

    @ViewBuilder
    private func mainContent(_ main: AIUsageWindow) -> some View {
        let displayPercent = display(main)
        let mainColor = AIProviderUsage.barColor(for: main.clampedUsedPercent, accent: accent)
        let costSummary = provider.cost?.formattedSummary
        let hasExtras = provider.tertiary != nil || costSummary != nil
        let hasSub = subWindow != nil

        VStack(spacing: 3) {
            OmarchyBarMeter(
                fraction: displayPercent / 100.0,
                fillColor: mainColor,
                height: (hasSub || hasExtras) ? 7 : 9,
                segments: 12
            )

            if let secondary = subWindow {
                let secDisplay = display(secondary)
                let secColor = AIProviderUsage.barColor(for: secondary.clampedUsedPercent, accent: accent.opacity(0.7))
                HStack(spacing: 5) {
                    OmarchyBarMeter(
                        fraction: secDisplay / 100.0,
                        fillColor: secColor,
                        height: 3.5,
                        segments: 12
                    )
                    .frame(minWidth: 80)
                    microTag(secondary: secondary, secDisplay: secDisplay, costSummary: costSummary)
                }
            } else if hasExtras {
                microTag(secondary: nil, secDisplay: 0, costSummary: costSummary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        // Percentage + reset countdown
        HStack(spacing: 6) {
            Text(String(format: "%3d%%", Int(displayPercent.rounded())))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(mainColor)
                .frame(width: 34, alignment: .trailing)

            if let reset = main.formattedReset(relativeTo: now) {
                Text(reset)
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(width: 48, alignment: .trailing)
                    .lineLimit(1)
            } else {
                Spacer().frame(width: 48)
            }
        }
    }

    private func microText(secondary: AIUsageWindow?, secDisplay: Double, costSummary: String?) -> String? {
        var parts: [String] = []
        if let secondary, let tag = secondary.windowTag {
            parts.append("\(tag) \(Int(secDisplay.rounded()))%")
        }
        if let tertiary = provider.tertiary {
            let tag = tertiary.windowTag ?? "3rd"
            parts.append("\(tag) \(Int(display(tertiary).rounded()))%")
        }
        if let costSummary { parts.append(costSummary) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func microTag(secondary: AIUsageWindow?, secDisplay: Double, costSummary: String?) -> some View {
        if let text = microText(secondary: secondary, secDisplay: secDisplay, costSummary: costSummary) {
            Text(text)
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.4))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
        }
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
                    .fill(Color.white.opacity(0.09))

                Rectangle()
                    .fill(fillColor)
                    .frame(width: max(clamped > 0 ? 2 : 0, width * clamped))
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

// MARK: - Closed Notch Compact Readout

struct AIUsageClosedNotchView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = AIUsageManager.shared
    @Default(.aiUsageShowRemaining) var showRemaining

    var body: some View {
        if let provider = manager.closedNotchProvider, let window = provider.criticalWindow {
            let displayPercent = showRemaining ? window.remainingPercent : window.clampedUsedPercent
            let color = AIProviderUsage.barColor(for: window.clampedUsedPercent, accent: provider.kind.accentColor)
            let sideHeight = max(0, vm.effectiveClosedNotchHeight - 12)

            HStack(spacing: 0) {
                // Left wing: logo + mini bar
                HStack(spacing: 4) {
                    AIProviderLogoView(kind: provider.kind, size: min(13, max(10, sideHeight - 5)))

                    OmarchyBarMeter(
                        fraction: displayPercent / 100.0,
                        fillColor: color,
                        height: 5,
                        segments: 5
                    )
                    .frame(width: 26)
                }
                .padding(.leading, 4)
                .frame(width: 52, height: sideHeight, alignment: .leading)

                // Notch camera cutout spacer
                Rectangle()
                    .fill(.black)
                    .frame(width: vm.closedNotchSize.width - cornerRadiusInsets.closed.top)

                // Right wing: window tag + percentage
                HStack(spacing: 3) {
                    if let tag = window.windowTag {
                        Text(tag)
                            .font(.system(size: 8, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .fixedSize()
                    }

                    Text("\(Int(displayPercent.rounded()))%")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(color)
                        .fixedSize()
                }
                .padding(.trailing, 4)
                .frame(width: 52, height: sideHeight, alignment: .trailing)
            }
            .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
        }
    }
}
