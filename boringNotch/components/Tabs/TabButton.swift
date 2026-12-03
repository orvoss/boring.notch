//
//  TabButton.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-24.
//

import SwiftUI

struct TabButton: View {
    let label: String
    let icon: String
    let selected: Bool
    var isOmniaLogo: Bool = false
    var badgeCount: Int = 0
    var compactPadding: Bool = false
    let onClick: () -> Void
    
    var body: some View {
        Button(action: onClick) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if isOmniaLogo {
                        OmniaLogoIcon(
                            size: 13.5,
                            color: selected ? .white : (badgeCount > 0 ? OmniaBrand.purple : .gray)
                        )
                    } else {
                        Image(systemName: icon)
                    }
                }
                .padding(.horizontal, compactPadding ? 11 : 15)
                .contentShape(Capsule())

                if badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, badgeCount > 9 ? 3.5 : 3)
                        .frame(minWidth: 12, minHeight: 12)
                        .background(Capsule().fill(OmniaBrand.purpleBadge))
                        .offset(x: compactPadding ? -3 : -6, y: -3)
                }
            }
        }
        .buttonStyle(PlainButtonStyle())
        .help(label)
        .accessibilityLabel(label)
    }
}

#Preview {
    TabButton(label: "Home", icon: "tray.fill", selected: true) {
        print("Tapped")
    }
}
