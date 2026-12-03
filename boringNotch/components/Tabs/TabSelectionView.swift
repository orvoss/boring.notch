//
//  TabSelectionView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-25.
//

import Defaults
import SwiftUI

struct TabModel: Identifiable {
    let id: NotchViews
    let label: String
    let icon: String
    let view: NotchViews
}

struct TabSelectionView: View {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var omniaManager = OmniaManager.shared
    @Default(.boringShelf) var boringShelf
    @Default(.enableAIUsage) var enableAIUsage
    @Default(.enableOmnia) var enableOmnia
    @Default(.enableProtonPass) var enableProtonPass
    @Namespace var animation

    private var visibleTabs: [TabModel] {
        var result = [TabModel(id: .home, label: "Home", icon: "house.fill", view: .home)]
        if boringShelf {
            result.append(TabModel(id: .shelf, label: "Shelf", icon: "tray.fill", view: .shelf))
        }
        if enableAIUsage {
            result.append(TabModel(id: .aiUsage, label: "AI", icon: "chart.bar.fill", view: .aiUsage))
        }
        if enableOmnia {
            result.append(TabModel(id: .omnia, label: "omnia", icon: "", view: .omnia))
        }
        if enableProtonPass {
            result.append(TabModel(id: .protonPass, label: "Pass", icon: "key.fill", view: .protonPass))
        }
        return result
    }

    var body: some View {
        let tabs = visibleTabs
        let isCompact = tabs.count >= 4
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                    TabButton(
                        label: tab.label,
                        icon: tab.icon,
                        selected: coordinator.currentView == tab.view,
                        isOmniaLogo: tab.view == .omnia,
                        badgeCount: tab.view == .omnia ? omniaManager.totalUnreadCount : 0,
                        compactPadding: isCompact
                    ) {
                        withAnimation(.smooth) {
                            coordinator.currentView = tab.view
                        }
                    }
                    .frame(height: 26)
                    .foregroundStyle(tab.view == coordinator.currentView ? .white : .gray)
                    .background {
                        if tab.view == coordinator.currentView {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                        } else {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                                .hidden()
                        }
                    }
            }
        }
        .clipShape(Capsule())
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}
