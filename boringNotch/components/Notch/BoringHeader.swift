//
//  BoringHeader.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 04/08/24.
//

import Defaults
import SwiftUI

struct BoringHeader: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var upstreamManager = UpstreamUpdateManager.shared
    @StateObject var tvm = ShelfStateViewModel.shared
    @State private var showUpstreamPopover = false
    @State private var copiedMergePrompt = false
    var body: some View {
        HStack(spacing: 0) {
            HStack {
                if (!tvm.isEmpty || coordinator.alwaysShowTabs) && (Defaults[.boringShelf] || Defaults[.enableAIUsage]) {
                    TabSelectionView()
                } else if vm.notchState == .open {
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .blur(radius: vm.notchState == .closed ? 20 : 0)
            .zIndex(2)

            if vm.notchState == .open {
                Rectangle()
                    .fill(NSScreen.screen(withUUID: coordinator.selectedScreenUUID)?.safeAreaInsets.top ?? 0 > 0 ? .black : .clear)
                    .frame(width: vm.closedNotchSize.width)
                    .mask {
                        NotchShape()
                    }
            }

            HStack(spacing: 4) {
                if vm.notchState == .open {
                    if isHUDType(coordinator.sneakPeek.type) && coordinator.sneakPeek.show && Defaults[.showOpenNotchHUD] {
                        OpenNotchHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon)
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    } else {
                        if Defaults[.showMirror] {
                            Button(action: {
                                vm.toggleCameraPreview()
                            }) {
                                Capsule()
                                    .fill(.black)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        Image(systemName: "web.camera")
                                            .foregroundColor(.white)
                                            .padding()
                                            .imageScale(.medium)
                                    }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        if Defaults[.enableUpstreamUpdateCheck] && upstreamManager.hasUpdates {
                            Button(action: {
                                showUpstreamPopover.toggle()
                            }) {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.triangle.merge")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("\(upstreamManager.aheadBy)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                                .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                                .padding(.horizontal, 7)
                                .frame(height: 24)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.90, green: 0.75, blue: 0.48).opacity(0.16))
                                        .overlay(
                                            Capsule()
                                                .stroke(Color(red: 0.90, green: 0.75, blue: 0.48).opacity(0.45), lineWidth: 1)
                                        )
                                )
                            }
                            .buttonStyle(PlainButtonStyle())
                            .help("\(upstreamManager.aheadBy) upstream update(s) available from TheBoredTeam/boring.notch")
                            .popover(isPresented: $showUpstreamPopover, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("UPSTREAM UPDATES")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(Color(red: 0.90, green: 0.75, blue: 0.48))
                                        Spacer()
                                        Text("+\(upstreamManager.aheadBy)")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }

                                    ForEach(upstreamManager.commits.prefix(4)) { commit in
                                        HStack(spacing: 6) {
                                            Text(commit.shortSHA)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                            Text(commit.title)
                                                .font(.system(size: 10.5))
                                                .lineLimit(1)
                                        }
                                    }

                                    Divider()

                                    HStack(spacing: 8) {
                                        Button(copiedMergePrompt ? "Copied!" : "Copy Agent Prompt") {
                                            upstreamManager.copyAgentPrompt()
                                            copiedMergePrompt = true
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                                copiedMergePrompt = false
                                            }
                                        }
                                        .controlSize(.small)

                                        Spacer()

                                        Button("Compare") {
                                            upstreamManager.openCompareInBrowser()
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                .padding(10)
                                .frame(width: 280)
                            }
                            .onChange(of: showUpstreamPopover) { _, isPresented in
                                vm.isBatteryPopoverActive = isPresented
                            }
                        }
                        if Defaults[.settingsIconInNotch] {
                            Button(action: {
                                DispatchQueue.main.async {
                                    SettingsWindowController.shared.showWindow()
                                }
                                
                            }) {
                                Capsule()
                                    .fill(.black)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        Image(systemName: "gear")
                                            .foregroundColor(.white)
                                            .padding()
                                            .imageScale(.medium)
                                    }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        if Defaults[.showBatteryIndicator] {
                            BoringBatteryView(
                                batteryWidth: 30,
                                isCharging: batteryModel.isCharging,
                                isInLowPowerMode: batteryModel.isInLowPowerMode,
                                isPluggedIn: batteryModel.isPluggedIn,
                                levelBattery: batteryModel.levelBattery,
                                maxCapacity: batteryModel.maxCapacity,
                                timeToFullCharge: batteryModel.timeToFullCharge,
                                isForNotification: false
                            )
                        }
                    }
                }
            }
            .font(.system(.headline, design: .rounded))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .blur(radius: vm.notchState == .closed ? 20 : 0)
            .zIndex(2)
        }
        .foregroundColor(.gray)
        .environmentObject(vm)
    }

    func isHUDType(_ type: SneakContentType) -> Bool {
        switch type {
        case .volume, .brightness, .backlight, .mic:
            return true
        default:
            return false
        }
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}
