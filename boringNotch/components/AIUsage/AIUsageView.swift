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
        VStack(spacing: 6) {
            headerStrip

            if manager.isLoading && manager.providers.isEmpty {
                loadingState
            } else if manager.detectedCLIPath == nil {
                missingCLIState
            } else if manager.providers.isEmpty {
                emptyProvidersState
            } else {
                providerList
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

    private var headerStrip: some View {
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
                Text("· \(relativeTimestamp(updated))")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.38))
            } else if let err = manager.errorMessage, !manager.providers.isEmpty {
                Text("· \(err)")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                    .lineLimit(1)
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
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(manager.isLoading ? 0.95 : 0.6))
                    .rotationEffect(.degrees(manager.isLoading ? 360 : 0))
                    .animation(
                        manager.isLoading
                            ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                            : .default,
                        value: manager.isLoading
                    )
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
        if let maxUsed = manager.highlightedProvider?.primaryUsedPercent {
            return AIProviderUsage.barColor(for: maxUsed, accent: Color(red: 0.45, green: 0.85, blue: 0.62))
        }
        return Color(red: 0.45, green: 0.85, blue: 0.62)
    }

    // MARK: - Provider Rows

    private var providerList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 5) {
                ForEach(manager.providers) { provider in
                    OmarchyProviderUsageRow(provider: provider, showRemaining: showRemaining)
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

    private func relativeTimestamp(_ date: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(date))
        if elapsed < 10 { return "just now" }
        if elapsed < 60 { return "\(elapsed)s ago" }
        return "\(elapsed / 60)m ago"
    }
}

// MARK: - Omarchy-Style Provider Row

private struct OmarchyProviderUsageRow: View {
    let provider: AIProviderUsage
    let showRemaining: Bool

    var body: some View {
        HStack(spacing: 10) {
            // Provider logo badge
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(provider.kind.accentColor.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(provider.kind.accentColor.opacity(0.32), lineWidth: 1)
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

                if let tag = provider.primary?.windowTag {
                    Text(tag)
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.38))
                }
            }
            .frame(width: 58, alignment: .leading)

            // Usage bars
            if let primary = provider.primary {
                let displayPercent = showRemaining ? primary.remainingPercent : primary.clampedUsedPercent
                let primaryColor = AIProviderUsage.barColor(for: primary.clampedUsedPercent, accent: provider.kind.accentColor)

                VStack(spacing: 3) {
                    OmarchyBarMeter(
                        fraction: displayPercent / 100.0,
                        fillColor: primaryColor,
                        height: provider.secondary != nil ? 7 : 9,
                        segments: 12
                    )

                    if let secondary = provider.secondary {
                        let secDisplay = showRemaining ? secondary.remainingPercent : secondary.clampedUsedPercent
                        let secColor = AIProviderUsage.barColor(for: secondary.clampedUsedPercent, accent: provider.kind.accentColor.opacity(0.7))
                        HStack(spacing: 5) {
                            OmarchyBarMeter(
                                fraction: secDisplay / 100.0,
                                fillColor: secColor,
                                height: 3.5,
                                segments: 12
                            )
                            if let secTag = secondary.windowTag {
                                Text("\(secTag) \(Int(secDisplay.rounded()))%")
                                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.4))
                                    .fixedSize()
                            }
                        }
                    }
                }

                // Percentage + reset countdown
                HStack(spacing: 6) {
                    Text(String(format: "%3d%%", Int(displayPercent.rounded())))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(primaryColor)
                        .frame(width: 34, alignment: .trailing)

                    if let reset = primary.formattedReset() {
                        Text(reset)
                            .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                            .frame(width: 48, alignment: .trailing)
                            .lineLimit(1)
                    } else {
                        Spacer().frame(width: 48)
                    }
                }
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
    }
}

// MARK: - Omarchy Segmented Bar Meter

struct OmarchyBarMeter: View {
    let fraction: Double
    let fillColor: Color
    var height: CGFloat = 8
    var segments: Int = 10

    private var clamped: Double {
        min(max(fraction, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.09))

                RoundedRectangle(cornerRadius: 2)
                    .fill(fillColor)
                    .frame(width: max(clamped > 0 ? 2 : 0, width * clamped))
                    .animation(.easeOut(duration: 0.3), value: clamped)

                // Subtle Omarchy/Waybar segment dividers
                if segments > 1 {
                    HStack(spacing: 0) {
                        ForEach(0..<segments, id: \.self) { index in
                            Spacer()
                            if index < segments - 1 {
                                Rectangle()
                                    .fill(Color.black.opacity(0.55))
                                    .frame(width: 1)
                            }
                        }
                    }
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
        if let provider = manager.highlightedProvider, let primary = provider.primary {
            let displayPercent = showRemaining ? primary.remainingPercent : primary.clampedUsedPercent
            let color = AIProviderUsage.barColor(for: primary.clampedUsedPercent, accent: provider.kind.accentColor)
            let sideHeight = max(0, vm.effectiveClosedNotchHeight - 12)

            HStack(spacing: 0) {
                // Left side of notch: Provider logo
                AIProviderLogoView(kind: provider.kind, size: min(13, max(10, sideHeight - 4)))
                    .frame(width: max(20, sideHeight), height: sideHeight, alignment: .center)

                // Notch camera cutout spacer
                Rectangle()
                    .fill(.black)
                    .frame(width: vm.closedNotchSize.width - cornerRadiusInsets.closed.top)

                // Right side of notch: Mini Omarchy bar + %
                HStack(spacing: 4) {
                    OmarchyBarMeter(
                        fraction: displayPercent / 100.0,
                        fillColor: color,
                        height: 5,
                        segments: 4
                    )
                    .frame(width: 22)

                    Text("\(Int(displayPercent.rounded()))%")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(color)
                        .fixedSize()
                }
                .padding(.trailing, 4)
                .frame(height: sideHeight, alignment: .center)
            }
            .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
        }
    }
}
