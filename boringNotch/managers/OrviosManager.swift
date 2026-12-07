//
//  OrviosManager.swift
//  boringNotch
//
//  Auto-discovers a running orvios instance, syncs live utility & battery charge-limit state,
//  displays closed-notch HUD toasts, and sends user actions back to orvios.
//

import AppKit
import Combine
import Defaults
import Foundation

/// Lightweight slice observed by ContentView / BoringHeader so layout doesn't re-render
/// on every streaming tick inside the popover.
@MainActor
final class OrviosNotchState: ObservableObject {
    @Published var isConnected: Bool = false
    @Published var needsAttention: Bool = false
    @Published var hasUpdate: Bool = false
    @Published var isSpeedtestRunning: Bool = false
    @Published var activeHUDToast: OrviosBridgeHUDEvent?
}

@MainActor
final class OrviosManager: ObservableObject {
    static let shared = OrviosManager()

    let notchState = OrviosNotchState()

    @Published private(set) var isOrviosRunning: Bool = false
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var snapshot: OrviosBridgeSnapshot?

    private let snapshotURL: URL
    private var isStarted = false
    private var cancellables = Set<AnyCancellable>()
    private var hudDismissTask: Task<Void, Never>?

    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var stateUpdatedObserver: NSObjectProtocol?
    private nonisolated(unsafe) var hudEventObserver: NSObjectProtocol?

    var isIntegrationEnabled: Bool {
        Defaults[.enableOrviosIntegration]
    }

    var batteryLimit: OrviosBridgeBatteryState? {
        guard isIntegrationEnabled, isConnected else { return nil }
        return snapshot?.batteryLimit
    }

    var activeBatteryLimit: OrviosBridgeBatteryState? {
        guard Defaults[.showOrviosInBatteryPopover], let battery = batteryLimit, battery.hasBattery else {
            return nil
        }
        return battery
    }

    var utilities: [OrviosBridgeUtilitySummary] {
        guard isIntegrationEnabled, isConnected else { return [] }
        return snapshot?.utilities ?? []
    }

    private init(snapshotURL: URL = OrviosBridgeConstants.defaultSnapshotURL()) {
        self.snapshotURL = snapshotURL

        Defaults.publisher(.enableOrviosIntegration)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if change.newValue {
                        self.startIfEnabled()
                        self.refreshState(requestRemoteSync: true)
                    } else {
                        self.clearLiveState()
                    }
                }
            }
            .store(in: &cancellables)

        Defaults.publisher(.showOrviosHUDToasts)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                Task { @MainActor [weak self] in
                    if !change.newValue {
                        self?.dismissHUDToast()
                    }
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        if let stateUpdatedObserver {
            DistributedNotificationCenter.default().removeObserver(stateUpdatedObserver)
        }
        if let hudEventObserver {
            DistributedNotificationCenter.default().removeObserver(hudEventObserver)
        }
    }

    func startIfEnabled() {
        guard !isStarted else {
            if isIntegrationEnabled {
                refreshState(requestRemoteSync: true)
            }
            return
        }
        isStarted = true
        installObservers()
        if isIntegrationEnabled {
            refreshState(requestRemoteSync: true)
        } else {
            clearLiveState()
        }
    }

    func stop() {
        hudDismissTask?.cancel()
        hudDismissTask = nil
        removeObservers()
        isStarted = false
        clearLiveState()
    }

    func refreshState(requestRemoteSync: Bool = false) {
        let runningApps = NSRunningApplication.runningApplications(
            withBundleIdentifier: OrviosBridgeConstants.orviosBundleIdentifier
        ).filter { !$0.isTerminated }

        let running = !runningApps.isEmpty
        isOrviosRunning = running

        guard isIntegrationEnabled, running else {
            clearLiveState(keepRunningFlag: running)
            return
        }

        let runningPIDs = Set(runningApps.map(\.processIdentifier))
        if let loaded = loadSnapshotFromDisk(),
           loaded.schemaVersion == OrviosBridgeConstants.schemaVersion,
           loaded.isRunning,
           runningPIDs.contains(loaded.pid) {
            applySnapshot(loaded)
        } else {
            // orvios is running but hasn't published a fresh snapshot for this PID yet.
            isConnected = false
            snapshot = nil
            syncNotchState()
            if requestRemoteSync {
                sendCommand(OrviosBridgeCommand(action: .requestSync))
            }
            return
        }

        if requestRemoteSync {
            sendCommand(OrviosBridgeCommand(action: .requestSync))
        }
    }

    // MARK: - Commands to orvios

    func toggleUtility(id: String) {
        sendCommand(OrviosBridgeCommand(action: .toggleUtility, utilityID: id))
    }

    func setUtilityEnabled(id: String, enabled: Bool) {
        sendCommand(OrviosBridgeCommand(action: .setUtilityEnabled, utilityID: id, enabled: enabled))
    }

    func performDirectAction(utilityID: String) {
        // If Maccy is also natively enabled inside boring.notch, jump straight to the notch tab.
        if utilityID == "maccy-clipboard" && Defaults[.enableMaccyClipboard] {
            BoringViewCoordinator.shared.currentView = .clipboard
            return
        }
        sendCommand(OrviosBridgeCommand(action: .performDirectAction, utilityID: utilityID))
    }

    func setBatteryLimit(_ percent: Int) {
        let clamped = min(
            max(percent, OrviosBridgeConstants.minBatteryLimitPercent),
            OrviosBridgeConstants.maxBatteryLimitPercent
        )
        sendCommand(
            OrviosBridgeCommand(
                action: .batterySetLimit,
                utilityID: "battery-charge-limit",
                limitPercent: clamped
            )
        )
    }

    func toggleBatteryTopUp() {
        sendCommand(
            OrviosBridgeCommand(
                action: .batteryToggleTopUp,
                utilityID: "battery-charge-limit"
            )
        )
    }

    func installBatteryHelper() {
        sendCommand(
            OrviosBridgeCommand(
                action: .batteryInstallHelper,
                utilityID: "battery-charge-limit"
            )
        )
    }

    func openUtilityBar() {
        sendCommand(OrviosBridgeCommand(action: .openUtilityBar))
    }

    func openSettings(utilityID: String? = nil) {
        sendCommand(OrviosBridgeCommand(action: .openSettings, utilityID: utilityID))
    }

    func installUpdate() {
        sendCommand(OrviosBridgeCommand(action: .installUpdate))
    }

    func dismissHUDToast() {
        hudDismissTask?.cancel()
        hudDismissTask = nil
        if notchState.activeHUDToast != nil {
            notchState.activeHUDToast = nil
        }
    }

    // MARK: - Private

    private func sendCommand(_ command: OrviosBridgeCommand) {
        guard isIntegrationEnabled, isOrviosRunning else { return }
        guard let payload = try? OrviosBridgeCodec.encodeToString(command) else { return }

        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(OrviosBridgeConstants.commandNotification),
            object: payload,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func installObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        let launchObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            guard bundleID == OrviosBridgeConstants.orviosBundleIdentifier else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshState(requestRemoteSync: true)
                // Give orvios a brief beat to finish registering its bridge observer on launch.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                self.refreshState(requestRemoteSync: true)
            }
        }

        let terminateObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            guard bundleID == OrviosBridgeConstants.orviosBundleIdentifier else { return }
            Task { @MainActor [weak self] in
                self?.clearLiveState()
            }
        }

        workspaceObservers = [launchObserver, terminateObserver]

        let distCenter = DistributedNotificationCenter.default()

        stateUpdatedObserver = distCenter.addObserver(
            forName: NSNotification.Name(OrviosBridgeConstants.stateUpdatedNotification),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshState(requestRemoteSync: false)
            }
        }

        hudEventObserver = distCenter.addObserver(
            forName: NSNotification.Name(OrviosBridgeConstants.hudEventNotification),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let payload = notification.object as? String
            Task { @MainActor [weak self] in
                guard let self, let payload else { return }
                self.handleHUDEventPayload(payload)
            }
        }
    }

    private func removeObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        if let stateUpdatedObserver {
            distCenter.removeObserver(stateUpdatedObserver)
            self.stateUpdatedObserver = nil
        }
        if let hudEventObserver {
            distCenter.removeObserver(hudEventObserver)
            self.hudEventObserver = nil
        }
    }

    private func loadSnapshotFromDisk() -> OrviosBridgeSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? OrviosBridgeCodec.decode(OrviosBridgeSnapshot.self, from: data)
    }

    private func applySnapshot(_ newSnapshot: OrviosBridgeSnapshot) {
        snapshot = newSnapshot
        isConnected = true
        syncNotchState()
    }

    private func clearLiveState(keepRunningFlag: Bool = false) {
        if !keepRunningFlag {
            isOrviosRunning = false
        }
        isConnected = false
        snapshot = nil
        dismissHUDToast()
        syncNotchState()
    }

    private func syncNotchState() {
        let connected = isIntegrationEnabled && isConnected
        if notchState.isConnected != connected {
            notchState.isConnected = connected
        }
        let attention = connected && (snapshot?.needsAttention ?? false)
        if notchState.needsAttention != attention {
            notchState.needsAttention = attention
        }
        let hasUpdate = connected && (snapshot?.hasUpdate ?? false)
        if notchState.hasUpdate != hasUpdate {
            notchState.hasUpdate = hasUpdate
        }
        let speedRunning = connected && (snapshot?.speedtest?.isRunning ?? false)
        if notchState.isSpeedtestRunning != speedRunning {
            notchState.isSpeedtestRunning = speedRunning
        }
    }

    private func handleHUDEventPayload(_ payload: String) {
        guard isIntegrationEnabled, Defaults[.showOrviosHUDToasts] else { return }
        guard let event = try? OrviosBridgeCodec.decode(OrviosBridgeHUDEvent.self, from: payload) else { return }

        if !isConnected {
            refreshState(requestRemoteSync: false)
        }

        hudDismissTask?.cancel()
        notchState.activeHUDToast = event

        let clampedDuration = event.duration.isFinite ? min(max(event.duration, 1.0), 5.0) : 2.2
        hudDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int((clampedDuration * 1000).rounded())))
            guard !Task.isCancelled, let self else { return }
            if self.notchState.activeHUDToast?.id == event.id {
                self.notchState.activeHUDToast = nil
            }
        }
    }
}
