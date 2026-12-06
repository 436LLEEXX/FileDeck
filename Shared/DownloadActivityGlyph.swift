import SwiftUI

enum DownloadActivityPalette {
    static let charcoal = Color(red: 0.079, green: 0.075, blue: 0.072)
    static let paper = Color(red: 0.97, green: 0.94, blue: 0.91)
    static let secondary = Color(red: 0.70, green: 0.66, blue: 0.62)
    static let copper = Color(red: 0.94, green: 0.62, blue: 0.44)
    static let completed = Color(red: 0.73, green: 0.84, blue: 0.66)
}

extension DownloadActivityAttributes.ContentState {
    var percent: Int? {
        if phase == .completed { return 100 }
        return progressPercent.map { min(100, max(0, $0)) }
    }

    var fraction: CGFloat? {
        percent.map { CGFloat($0) / 100 }
    }

    var tint: Color {
        phase == .completed ? DownloadActivityPalette.completed : DownloadActivityPalette.copper
    }

    var statusLabel: LocalizedStringKey {
        switch phase {
        case .waiting: "等待传输"
        case .downloading: "正在下载"
        case .completed: "下载完成"
        }
    }
}

struct DownloadActivityGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    let state: DownloadActivityAttributes.ContentState
    let size: CGFloat
    var isStale = false

    var body: some View {
        let stroke = max(1.3, size * 0.057)
        let inset = stroke * 0.77

        ZStack {
            Circle()
                .stroke(
                    state.tint.opacity(0.28),
                    style: StrokeStyle(lineWidth: stroke, lineCap: .round, dash: state.fraction == nil ? [1, 3] : [])
                )
            if let fraction = state.fraction, fraction > 0 {
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(state.tint, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))

                if fraction < 1 {
                    Circle()
                        .fill(DownloadActivityPalette.paper)
                        .frame(width: stroke * 1.6, height: stroke * 1.6)
                        .offset(y: -(size / 2 - inset))
                        .rotationEffect(.degrees(Double(fraction) * 360))
                }
            }
            Image(systemName: symbol)
                .font(.system(size: size * 0.39, weight: .semibold))
                .foregroundStyle(state.tint)
                .contentTransition(reduceMotion || luminanceReduced ? .identity : .symbolEffect(.replace))
                .symbolEffect(.bounce.down, value: incomingBytes)
        }
        .padding(inset)
        .frame(width: size, height: size)
        .opacity(isStale ? 0.72 : 1)
        .animation(reduceMotion || luminanceReduced ? nil : .easeOut(duration: 0.4), value: state.percent)
        .animation(reduceMotion || luminanceReduced ? nil : .easeOut(duration: 0.25), value: state.phase)
        .accessibilityLabel(isStale ? Text("进度待更新") : Text(state.statusLabel))
        .accessibilityValue(state.percent.map { Text("\($0)%") } ?? Text(""))
    }

    private var incomingBytes: Int64 {
        guard !reduceMotion, !luminanceReduced, !isStale,
              state.phase == .downloading, state.fraction == nil else { return 0 }
        return state.receivedBytes
    }

    private var symbol: String {
        switch state.phase {
        case .waiting: "ellipsis"
        case .downloading: "arrow.down"
        case .completed: "checkmark"
        }
    }
}
