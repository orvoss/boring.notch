//
//  SoftwareUpdater.swift
//  boringNotch
//
//  Created by Richard Kunkli on 09/08/2024.
//

import Defaults
import Sparkle
import SwiftUI

struct CheckForUpdatesView: View {
    @ObservedObject private var forkUpdater = ForkUpdateManager.shared
    private let openSettingsOnAction: Bool

    init(updater: SPUUpdater, openSettingsOnAction: Bool = false) {
        self.openSettingsOnAction = openSettingsOnAction
    }

    private var buttonTitle: String {
        if forkUpdater.isDownloading {
            return "Downloading Update (\(Int((forkUpdater.downloadProgress * 100).rounded()))%)…"
        }
        if forkUpdater.isInstalling {
            return "Installing Update…"
        }
        if forkUpdater.isChecking {
            return "Checking for Updates…"
        }
        if forkUpdater.hasUpdate, let release = forkUpdater.latestRelease {
            return "Install Update (\(release.shortSha))…"
        }
        return "Check for Updates…"
    }

    var body: some View {
        Button(buttonTitle) {
            if openSettingsOnAction {
                DispatchQueue.main.async {
                    SettingsWindowController.shared.showWindow()
                }
            }
            if forkUpdater.hasUpdate {
                forkUpdater.downloadAndInstallUpdate()
            } else {
                forkUpdater.checkForUpdates(userInitiated: true)
            }
        }
        .disabled(forkUpdater.isChecking || forkUpdater.isBusy)
    }
}

struct UpdaterSettingsView: View {
    @ObservedObject private var forkUpdater = ForkUpdateManager.shared

    init(updater: SPUUpdater) {}

    var body: some View {
        Section {
            Defaults.Toggle(key: .enableForkAutoUpdates) {
                Text("Automatically check for fork updates")
            }

            HStack {
                Text("Installed build")
                Spacer()
                Text(forkUpdater.installedBuildLabel)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Update status")
                Spacer()
                statusBadge
            }

            if forkUpdater.isDownloading {
                ProgressView(value: forkUpdater.downloadProgress)
                    .progressViewStyle(.linear)
            }

            if forkUpdater.hasUpdate, let release = forkUpdater.latestRelease {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(release.shortSha)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(release.title)
                            .font(.caption)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        if let size = release.formattedSize {
                            Text(size)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    ForEach(Array(release.noteLines.prefix(4).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 2)
            }

            HStack {
                if forkUpdater.isDownloading {
                    Button("Cancel") {
                        forkUpdater.cancelUpdate()
                    }
                } else if forkUpdater.hasUpdate {
                    Button("Update & Relaunch") {
                        forkUpdater.downloadAndInstallUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(forkUpdater.isInstalling)

                    Button("Check Again") {
                        forkUpdater.checkForUpdates(userInitiated: true)
                    }
                    .disabled(forkUpdater.isChecking || forkUpdater.isBusy)
                } else {
                    Button("Check Now") {
                        forkUpdater.checkForUpdates(userInitiated: true)
                    }
                    .disabled(forkUpdater.isChecking || forkUpdater.isBusy)
                }

                Spacer()

                if forkUpdater.latestRelease != nil {
                    Button("View Build") {
                        forkUpdater.openLatestRunInBrowser()
                    }
                }
            }
        } header: {
            Text("Software Updates (orvoss/boring.notch)")
        } footer: {
            Text("Downloads SHA-256 verified arm64 builds from orvoss/boring.notch releases and relaunches automatically.")
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch forkUpdater.status {
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .downloading(let progress):
            Text("Downloading \(Int((progress * 100).rounded()))%")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        case .installing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Installing & relaunching…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .updateAvailable:
            if let release = forkUpdater.latestRelease {
                Text("Available: \(release.shortSha)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.green)
            }
        case .upToDate:
            Text("Up to date")
                .foregroundStyle(.green)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        case .idle:
            if forkUpdater.hasUpdate, let release = forkUpdater.latestRelease {
                Text("Available: \(release.shortSha)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.green)
            } else {
                Text("Not checked yet")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
