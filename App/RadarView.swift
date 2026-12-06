import SwiftUI

struct MagnetGlyph: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 24
            let offset = CGPoint(x: (size.width - 24 * scale) / 2, y: (size.height - 24 * scale) / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: offset.x + x * scale, y: offset.y + y * scale)
            }
            var magnet = Path()
            magnet.move(to: point(5.5, 4.5))
            magnet.addLine(to: point(5.5, 13))
            magnet.addQuadCurve(to: point(12, 19.5), control: point(5.5, 19.5))
            magnet.addQuadCurve(to: point(18.5, 13), control: point(18.5, 19.5))
            magnet.addLine(to: point(18.5, 4.5))
            context.stroke(magnet, with: .color(Theme.accent),
                           style: StrokeStyle(lineWidth: 2.7 * scale, lineCap: .round))
            var poles = Path()
            for x in [5.5, 18.5] as [CGFloat] {
                poles.move(to: point(x, 4.5))
                poles.addLine(to: point(x, 7))
            }
            context.stroke(poles, with: .color(Theme.textPrimary),
                           style: StrokeStyle(lineWidth: 2.7 * scale, lineCap: .round))
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

struct RadarView: View {
    @Environment(\.isActiveTab) private var isActiveTab
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let peers: Int
    let listening: Bool

    private var animating: Bool { listening && isActiveTab && scenePhase == .active && !reduceMotion }

    var body: some View {
        ZStack {
            if animating {
                TimelineView(.periodic(from: .now, by: 1.0 / 20)) { timeline in
                    dial(time: timeline.date.timeIntervalSinceReferenceDate)
                }
            } else {
                dial(time: nil)
            }

            VStack(spacing: 4) {
                Text(peers, format: .number)
                    .font(.system(.largeTitle, design: .monospaced, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .contentTransition(.numericText())
                Text("已连接节点")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            .offset(y: 6)
        }
        .frame(width: 172, height: 156)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已连接节点")
        .accessibilityValue("\(peers)")
        .accessibilityIdentifier("magnet-connection-meter")
    }

    private func dial(time: TimeInterval?) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 8
            let start = 148.0
            let span = 244.0
            func arc(_ r: CGFloat, _ angle: Double, _ length: Double) -> Path {
                Path { path in
                    path.addArc(center: center, radius: r, startAngle: .degrees(angle),
                                endAngle: .degrees(angle + length), clockwise: false)
                }
            }
            for offset in [0, 9, 18] as [CGFloat] {
                context.stroke(arc(radius - offset, start, span), with: .color(Theme.hairline),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round))
            }

            var ticks = Path()
            for index in 0...24 {
                let angle = (start + Double(index) / 24 * span) * .pi / 180
                let direction = CGPoint(x: cos(angle), y: sin(angle))
                ticks.move(to: CGPoint(x: center.x + (radius + 3) * direction.x, y: center.y + (radius + 3) * direction.y))
                let end = radius + (index.isMultiple(of: 6) ? 7 : 5)
                ticks.addLine(to: CGPoint(x: center.x + end * direction.x, y: center.y + end * direction.y))
            }
            context.stroke(ticks, with: .color(Theme.hairline), lineWidth: 1)

            let phase = time.map { ($0.truncatingRemainder(dividingBy: 5.2) / 5.2) * .pi }
            let head = start + 28 + (span - 28) * (phase.map { pow(sin($0), 2) } ?? 0.58)
            let accent = listening ? Theme.accent : Theme.textSecondary
            for part in 0..<8 {
                let from = head - 28 + Double(part) * 3.5
                context.stroke(arc(radius, from, 3.8), with: .color(accent.opacity(0.12 + Double(part) * 0.12)),
                               style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}
