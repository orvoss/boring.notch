//
//  AIProviderLogoView.swift
//  boringNotch
//

import SwiftUI

struct AIProviderLogoView: View {
    let kind: AIProviderKind
    var size: CGFloat = 14
    var tinted: Bool = true

    private var foreground: Color {
        tinted ? kind.accentColor : .white
    }

    var body: some View {
        Group {
            switch kind {
            case .claude:
                ClaudeStarburstShape()
                    .fill(foreground)
            case .codex:
                CodexKnotShape()
                    .stroke(foreground, style: StrokeStyle(lineWidth: max(1.2, size * 0.11), lineCap: .round, lineJoin: .round))
            case .gemini:
                GeminiSparkleShape()
                    .fill(foreground)
            case .cursor:
                CursorPrismShape()
                    .stroke(foreground, style: StrokeStyle(lineWidth: max(1.2, size * 0.11), lineCap: .round, lineJoin: .round))
            case .copilot:
                Image(systemName: "eyeglasses")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(foreground)
            case .grok:
                GrokSlashShape()
                    .stroke(foreground, style: StrokeStyle(lineWidth: max(1.3, size * 0.13), lineCap: .round))
            case .openrouter:
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(foreground)
            case .zai:
                Image(systemName: "bolt.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(foreground)
            case .other:
                Image(systemName: "cpu")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(foreground)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Provider Vector Shapes

/// Anthropic / Claude 8-ray geometric starburst
private struct ClaudeStarburstShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outerR = min(rect.width, rect.height) * 0.48
        let innerR = outerR * 0.24
        let rayCount = 8

        for i in 0..<rayCount {
            let angle = (Double(i) / Double(rayCount)) * .pi * 2.0 - .pi / 2.0
            let halfSpread = 0.16
            let tip = CGPoint(
                x: center.x + CGFloat(cos(angle)) * outerR,
                y: center.y + CGFloat(sin(angle)) * outerR
            )
            let left = CGPoint(
                x: center.x + CGFloat(cos(angle - halfSpread)) * innerR,
                y: center.y + CGFloat(sin(angle - halfSpread)) * innerR
            )
            let right = CGPoint(
                x: center.x + CGFloat(cos(angle + halfSpread)) * innerR,
                y: center.y + CGFloat(sin(angle + halfSpread)) * innerR
            )
            path.move(to: center)
            path.addLine(to: left)
            path.addLine(to: tip)
            path.addLine(to: right)
            path.closeSubpath()
        }

        let coreR = outerR * 0.22
        path.addEllipse(in: CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2))
        return path
    }
}

/// OpenAI / Codex 6-petal hexagonal knot
private struct CodexKnotShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.42
        let petalRadius = radius * 0.56

        for i in 0..<6 {
            let angle = (Double(i) / 6.0) * .pi * 2.0 - .pi / 2.0
            let offsetCenter = CGPoint(
                x: center.x + CGFloat(cos(angle)) * (radius * 0.42),
                y: center.y + CGFloat(sin(angle)) * (radius * 0.42)
            )
            path.addEllipse(in: CGRect(
                x: offsetCenter.x - petalRadius * 0.68,
                y: offsetCenter.y - petalRadius * 0.68,
                width: petalRadius * 1.36,
                height: petalRadius * 1.36
            ))
        }
        return path
    }
}

/// Google Gemini 4-point concave sparkle
private struct GeminiSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.48
        let c = r * 0.16

        path.move(to: CGPoint(x: cx, y: cy - r))
        path.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + c, y: cy - c))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx + c, y: cy + c))
        path.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - c, y: cy + c))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx - c, y: cy - c))
        path.closeSubpath()
        return path
    }
}

/// Cursor isometric hexagon + inner triad
private struct CursorPrismShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) * 0.44

        var vertices: [CGPoint] = []
        for i in 0..<6 {
            let angle = (Double(i) / 6.0) * .pi * 2.0 - .pi / 2.0
            vertices.append(CGPoint(
                x: center.x + CGFloat(cos(angle)) * r,
                y: center.y + CGFloat(sin(angle)) * r
            ))
        }

        path.move(to: vertices[0])
        for v in vertices.dropFirst() {
            path.addLine(to: v)
        }
        path.closeSubpath()

        for idx in [0, 2, 4] {
            path.move(to: center)
            path.addLine(to: vertices[idx])
        }
        return path
    }
}

/// xAI / Grok circular slash
private struct GrokSlashShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let inset = min(rect.width, rect.height) * 0.16
        let circleRect = rect.insetBy(dx: inset, dy: inset)
        path.addArc(
            center: CGPoint(x: circleRect.midX, y: circleRect.midY),
            radius: min(circleRect.width, circleRect.height) / 2,
            startAngle: .degrees(25),
            endAngle: .degrees(325),
            clockwise: false
        )
        path.move(to: CGPoint(x: rect.minX + inset * 0.7, y: rect.maxY - inset * 0.7))
        path.addLine(to: CGPoint(x: rect.maxX - inset * 0.7, y: rect.minY + inset * 0.7))
        return path
    }
}
