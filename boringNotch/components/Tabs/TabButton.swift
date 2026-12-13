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
            Group {
                if isOmniaLogo {
                    OmniaLogoIcon(
                        size: HeaderIconMetrics.glyphSize,
                        color: selected ? .white : (badgeCount > 0 ? OmniaBrand.purple : .gray)
                    )
                } else {
                    Image(systemName: icon)
                        .font(.system(size: HeaderIconMetrics.symbolPointSize, weight: .semibold))
                }
            }
            .frame(width: HeaderIconMetrics.glyphSize, height: HeaderIconMetrics.glyphSize)
            // Badge hangs off the glyph's top-right corner so it never covers the icon itself.
            .overlay(alignment: .topTrailing) {
                if badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, badgeCount > 9 ? 3.5 : 3)
                        .frame(minWidth: 12, minHeight: 12)
                        .background(Capsule().fill(OmniaBrand.purpleBadge))
                        .overlay(Capsule().stroke(Color.black, lineWidth: 1.5))
                        .alignmentGuide(.top) { d in d.height * 0.4 }
                        .alignmentGuide(.trailing) { d in d.width * 0.35 }
                }
            }
            .padding(.horizontal, compactPadding ? 11 : 15)
            .frame(maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(PlainButtonStyle())
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Shared sizing so tab glyphs and header buttons line up at one visual size.
enum HeaderIconMetrics {
    /// Box every glyph (SF Symbol or custom logo) is drawn in.
    static let glyphSize: CGFloat = 15
    /// SF Symbol point size that optically fills `glyphSize`.
    static let symbolPointSize: CGFloat = 13
    /// Hit target for the round buttons on the right of the header.
    static let buttonSize: CGFloat = 28
}

#Preview {
    TabButton(label: "Home", icon: "tray.fill", selected: true) {
        print("Tapped")
    }
}
