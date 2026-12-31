import SwiftUI

struct ClaudeGlyph: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle()
                    .frame(width: side * 0.27, height: side * 0.27)

                ForEach(0..<8, id: \.self) { index in
                    Capsule()
                        .frame(width: side * 0.067, height: side * 0.23)
                        .offset(y: -side * 0.33)
                        .rotationEffect(.degrees(Double(index) * 45))
                }
            }
            .frame(width: side, height: side)
        }
    }
}

struct ShellGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.30))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.70))
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.52, y: rect.minY + rect.height * 0.70))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.88, y: rect.minY + rect.height * 0.70))
        return path
    }
}

// Open brackets `[ ]` splayed around a central gap — "open" + "code", and
// distinct from ShellGlyph'side `>_`. Replaced the earlier `‹›` chevrons, which
// read as generic code rather than OpenCode.
struct OpenCodeGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let top = rect.minY + rect.height * 0.24
        let bottom = rect.minY + rect.height * 0.76
        let left = rect.minX + rect.width * 0.20
        let right = rect.minX + rect.width * 0.80
        let inset = rect.width * 0.13

        path.move(to: CGPoint(x: left + inset, y: top))
        path.addLine(to: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: left + inset, y: bottom))

        path.move(to: CGPoint(x: right - inset, y: top))
        path.addLine(to: CGPoint(x: right, y: top))
        path.addLine(to: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right - inset, y: bottom))
        return path
    }
}

// An organic open spiral — Codex iterates inward without closing into the ring
// language used by Grok. Its inner tail flows back toward the right-side
// opening instead of terminating abruptly at the center.
struct CodexGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ horizontal: CGFloat, _ vertical: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * horizontal, y: rect.minY + rect.height * vertical)
        }
        var path = Path()
        path.move(to: point(0.77, 0.18))
        path.addCurve(to: point(0.15, 0.50), control1: point(0.43, 0.10), control2: point(0.15, 0.25))
        path.addCurve(to: point(0.64, 0.82), control1: point(0.15, 0.76), control2: point(0.39, 0.87))
        path.addCurve(to: point(0.83, 0.63), control1: point(0.76, 0.79), control2: point(0.82, 0.72))
        path.addCurve(to: point(0.54, 0.36), control1: point(0.82, 0.48), control2: point(0.70, 0.36))
        path.addCurve(to: point(0.34, 0.53), control1: point(0.41, 0.36), control2: point(0.34, 0.44))
        path.addCurve(to: point(0.53, 0.68), control1: point(0.34, 0.62), control2: point(0.43, 0.68))
        path.addCurve(to: point(0.69, 0.55), control1: point(0.62, 0.68), control2: point(0.68, 0.62))
        path.addCurve(to: point(0.72, 0.51), control1: point(0.70, 0.52), control2: point(0.71, 0.51))
        return path
    }
}

// Three overlapping rings in a triangle — the mark Codex retired for reading as
// a hazard symbol (ADR 0016), revived here in green as Grok'side own identity. Grok
// Build has no cloud story, so the rings carry no false connotation; kept
// distinct from Codex'side lavender spiral by both shape and tint. See ADR 0017.
struct GrokGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        // Ring radius and how far each ring'side center sits from the glyph center.
        // Offset < radius so the three rings overlap (interlock) rather than
        // merely touch — reads as one knotted mark at 18px.
        let radius = min(rect.width, rect.height) * 0.30
        let offset = radius * 0.72
        for index in 0..<3 {
            let angle = Double(index) * 120 - 90
            let ringCenter = CGPoint(
                x: center.x + offset * CGFloat(cos(angle * .pi / 180)),
                y: center.y + offset * CGFloat(sin(angle * .pi / 180))
            )
            path.addEllipse(
                in: CGRect(
                    x: ringCenter.x - radius, y: ringCenter.y - radius,
                    width: radius * 2, height: radius * 2
                ))
        }
        return path
    }
}

// Short tucked wings plus tiny lower S nubs on a staff — messenger/speed,
// without the long diagonals that read as an asterisk. Yellow is unused in
// the family. Coordinates match the option-F 100×100 mock.
struct HermesGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        func pt(_ horizontal: CGFloat, _ vertical: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + horizontal / 100 * side, y: origin.y + vertical / 100 * side)
        }

        path.move(to: pt(50, 16))
        path.addLine(to: pt(50, 86))

        path.move(to: pt(50, 28))
        path.addQuadCurve(to: pt(32, 26), control: pt(40, 16))
        path.move(to: pt(50, 28))
        path.addQuadCurve(to: pt(68, 26), control: pt(60, 16))

        path.move(to: pt(40, 48))
        path.addCurve(to: pt(40, 62), control1: pt(36, 52), control2: pt(36, 58))
        path.move(to: pt(60, 48))
        path.addCurve(to: pt(60, 62), control1: pt(64, 52), control2: pt(64, 58))
        return path
    }
}

// Upward chevron floating above a curved horizon arc — lift / antigravity,
// rendered in sapphire so it stays distinct from Hermes'side yellow staff and
// OpenCode'side sky brackets.
struct AntigravityGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        func pt(_ horizontal: CGFloat, _ vertical: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + horizontal / 100 * side, y: origin.y + vertical / 100 * side)
        }

        path.move(to: pt(24, 52))
        path.addLine(to: pt(50, 18))
        path.addLine(to: pt(76, 52))

        path.move(to: pt(22, 80))
        path.addQuadCurve(to: pt(78, 80), control: pt(50, 64))
        return path
    }
}

// Angle brackets — generic coding agent (Muse, Cursor, Windsurf, etc.).
// `< >` reads as "generic code" and stays distinct from shell `>_` and
// OpenCode'side square `[ ]`.
// Teal stroke keeps the family palette.
struct GenericAgentGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let topY = rect.minY + side * 0.18
        let bottomY = rect.maxY - side * 0.18
        let leftBase = rect.minX + side * 0.15
        let rightBase = rect.maxX - side * 0.15
        let tipInset = side * 0.18

        // Left angle bracket `<` — two straight legs meeting at center tip
        // Inset is intentionally large so `< >` can't read as `( )` at 17px
        let leftTop = CGPoint(x: leftBase + tipInset, y: topY)
        let leftTip = CGPoint(x: leftBase, y: center.y)
        let leftBottom = CGPoint(x: leftBase + tipInset, y: bottomY)
        path.move(to: leftTop)
        path.addLine(to: leftTip)
        path.addLine(to: leftBottom)

        // Right angle bracket `>` — mirrored
        let rightTop = CGPoint(x: rightBase - tipInset, y: topY)
        let rightTip = CGPoint(x: rightBase, y: center.y)
        let rightBottom = CGPoint(x: rightBase - tipInset, y: bottomY)
        path.move(to: rightTop)
        path.addLine(to: rightTip)
        path.addLine(to: rightBottom)

        return path
    }
}
