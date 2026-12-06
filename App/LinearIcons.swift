import SwiftUI

/// 一套自绘线性图标。
///
/// 为什么不用 SF Symbols：Cloudn 的观感来自 `Assets.car` 里一整套 `i.*` 自绘细线图标
/// （改绘自 Arcticons），全 App 一种笔画、一个线宽。SF Symbols 混搭时笔画粗细和端点
/// 风格不统一，网格排在一起会显得散。这里统一 24×24 网格、1.5 线宽、圆头圆角。
enum LinearIconKind: String, CaseIterable, Identifiable {
    case download
    case magnet
    case browser
    case folder
    case queue
    case settings
    case paste
    case link
    case bolt
    case sparkles
    case waveform
    case check

    var id: String { rawValue }
}

struct LinearIcon: View {

    let kind: LinearIconKind
    var size: CGFloat = 28
    var color: Color = .primary
    var lineWidth: CGFloat = 1.5

    var body: some View {
        LinearIconShape(kind: kind)
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct LinearIconShape: Shape {

    let kind: LinearIconKind

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let ox = rect.minX + (rect.width - 24 * s) / 2
        let oy = rect.minY + (rect.height - 24 * s) / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }

        var path = Path()
        switch kind {
        case .download:
            path.move(to: p(12, 3))
            path.addLine(to: p(12, 15))
            path.move(to: p(7.5, 10.5))
            path.addLine(to: p(12, 15))
            path.addLine(to: p(16.5, 10.5))
            path.move(to: p(4, 17))
            path.addLine(to: p(4, 20))
            path.addLine(to: p(20, 20))
            path.addLine(to: p(20, 17))

        case .magnet:
            path.move(to: p(5, 4))
            path.addLine(to: p(5, 13))
            path.addCurve(to: p(12, 20), control1: p(5, 16.9), control2: p(8.1, 20))
            path.addCurve(to: p(19, 13), control1: p(15.9, 20), control2: p(19, 16.9))
            path.addLine(to: p(19, 4))
            path.move(to: p(5, 9))
            path.addLine(to: p(9, 9))
            path.move(to: p(15, 9))
            path.addLine(to: p(19, 9))

        case .browser:
            path.addEllipse(in: CGRect(origin: p(3, 3), size: CGSize(width: 18 * s, height: 18 * s)))
            path.move(to: p(3, 12))
            path.addLine(to: p(21, 12))
            path.move(to: p(12, 3))
            path.addCurve(to: p(12, 21), control1: p(16, 8), control2: p(16, 16))
            path.move(to: p(12, 3))
            path.addCurve(to: p(12, 21), control1: p(8, 8), control2: p(8, 16))

        case .folder:
            path.move(to: p(3, 7))
            path.addLine(to: p(9, 7))
            path.addLine(to: p(11, 9))
            path.addLine(to: p(21, 9))
            path.addLine(to: p(21, 19))
            path.addLine(to: p(3, 19))
            path.closeSubpath()

        case .queue:
            path.move(to: p(4, 6))
            path.addLine(to: p(20, 6))
            path.move(to: p(4, 12))
            path.addLine(to: p(20, 12))
            path.move(to: p(4, 18))
            path.addLine(to: p(14, 18))
            path.addEllipse(in: CGRect(origin: p(16, 16), size: CGSize(width: 4 * s, height: 4 * s)))

        case .settings:
            path.addEllipse(in: CGRect(origin: p(9, 9), size: CGSize(width: 6 * s, height: 6 * s)))
            for angle in stride(from: 0, to: 360, by: 45) {
                let rad = CGFloat(angle) * .pi / 180
                let cx = 12 + cos(rad) * 8.3
                let cy = 12 + sin(rad) * 8.3
                let ex = 12 + cos(rad) * 10.5
                let ey = 12 + sin(rad) * 10.5
                path.move(to: p(cx, cy))
                path.addLine(to: p(ex, ey))
            }

        case .paste:
            path.addRoundedRect(in: CGRect(origin: p(6, 4), size: CGSize(width: 12 * s, height: 17 * s)),
                                cornerSize: CGSize(width: 2 * s, height: 2 * s))
            path.move(to: p(9, 4))
            path.addLine(to: p(9, 2.5))
            path.addLine(to: p(15, 2.5))
            path.addLine(to: p(15, 4))
            path.move(to: p(9, 11))
            path.addLine(to: p(15, 11))
            path.move(to: p(9, 15))
            path.addLine(to: p(13, 15))

        case .link:
            path.move(to: p(10, 14))
            path.addLine(to: p(14, 10))
            path.move(to: p(9, 10))
            path.addLine(to: p(7, 12))
            path.addCurve(to: p(12, 17), control1: p(7, 14.8), control2: p(9.2, 17))
            path.addLine(to: p(13, 16))
            path.move(to: p(15, 14))
            path.addLine(to: p(17, 12))
            path.addCurve(to: p(12, 7), control1: p(17, 9.2), control2: p(14.8, 7))
            path.addLine(to: p(11, 8))

        case .bolt:
            path.move(to: p(13, 2))
            path.addLine(to: p(4, 14))
            path.addLine(to: p(11, 14))
            path.addLine(to: p(10, 22))
            path.addLine(to: p(20, 10))
            path.addLine(to: p(13, 10))
            path.closeSubpath()

        case .sparkles:
            path.move(to: p(12, 3))
            path.addLine(to: p(13.6, 9.4))
            path.addLine(to: p(20, 11))
            path.addLine(to: p(13.6, 12.6))
            path.addLine(to: p(12, 19))
            path.addLine(to: p(10.4, 12.6))
            path.addLine(to: p(4, 11))
            path.addLine(to: p(10.4, 9.4))
            path.closeSubpath()
            path.move(to: p(19, 17))
            path.addLine(to: p(19.7, 19.3))
            path.addLine(to: p(22, 20))
            path.addLine(to: p(19.7, 20.7))
            path.addLine(to: p(19, 23))
            path.addLine(to: p(18.3, 20.7))
            path.addLine(to: p(16, 20))
            path.addLine(to: p(18.3, 19.3))
            path.closeSubpath()

        case .waveform:
            path.move(to: p(2, 12))
            for (index, height) in [3, 7, 12, 6, 15, 9, 4, 11, 6, 3].enumerated() {
                let x = 2 + CGFloat(index) * 2.2
                path.addLine(to: p(x, 12 - CGFloat(height) / 2))
                path.addLine(to: p(x + 1.1, 12 + CGFloat(height) / 2))
                path.addLine(to: p(x + 2.2, 12))
            }

        case .check:
            path.move(to: p(4, 12.5))
            path.addLine(to: p(9.5, 18))
            path.addLine(to: p(20, 6))
        }
        return path
    }
}
