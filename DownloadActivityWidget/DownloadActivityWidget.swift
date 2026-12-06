import ActivityKit
import SwiftUI
import WidgetKit

private typealias DownloadState = DownloadActivityAttributes.ContentState

struct DownloadActivityWidget: Widget {
    private let queueURL = URL(string: "bilisave://tab?name=queue")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenDownload(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(DownloadActivityPalette.charcoal)
                .activitySystemActionForegroundColor(DownloadActivityPalette.paper)
                .widgetURL(queueURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    DownloadHeading(state: context.state, isStale: context.isStale)
                        .padding(.leading, 5)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    DownloadReadout(state: context.state, compact: false)
                        .padding(.trailing, 5)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    DownloadDetails(state: context.state, isStale: context.isStale)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 4)
                }
            } compactLeading: {
                DownloadActivityGlyph(state: context.state, size: 22, isStale: context.isStale)
                    .padding(.leading, 2)
            } compactTrailing: {
                DownloadReadout(state: context.state, compact: true)
                    .padding(.trailing, 2)
            } minimal: {
                DownloadActivityGlyph(state: context.state, size: 23, isStale: context.isStale)
            }
            .keylineTint(DownloadActivityPalette.copper)
            .widgetURL(queueURL)
        }
    }
}

private struct DownloadReadout: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    let state: DownloadState
    let compact: Bool

    var body: some View {
        Group {
            if let percent = state.percent {
                Text("\(percent)%")
                    .contentTransition(reduceMotion || luminanceReduced ? .identity : .numericText())
            } else if compact {
                Image(systemName: "ellipsis")
                    .accessibilityLabel(Text(state.statusLabel))
            } else {
                Text(state.statusLabel)
            }
        }
        .font(compact ? .caption2.weight(.semibold) : .subheadline.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(state.tint)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(minWidth: compact ? 26 : nil, alignment: .trailing)
        .animation(reduceMotion || luminanceReduced ? nil : .easeOut(duration: 0.28), value: state.percent)
    }
}

private struct DownloadHeading: View {
    let state: DownloadState
    var isStale = false

    var body: some View {
        HStack(spacing: 6) {
            DownloadActivityGlyph(state: state, size: 24, isStale: isStale)
            Text("FileDeck")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DownloadActivityPalette.paper)
        }
    }
}

private struct DownloadDetails: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    let state: DownloadState
    var isStale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: state.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DownloadActivityPalette.paper)
                    .lineLimit(1)
                    .privacySensitive()

                Spacer(minLength: 4)

                if isStale {
                    Text("进度待更新")
                } else if state.activeCount > 1 {
                    Text("\(state.activeCount) 项任务")
                        .monospacedDigit()
                } else {
                    Text(state.statusLabel)
                }
            }
            .font(.caption)
            .foregroundStyle(DownloadActivityPalette.secondary)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(state.tint.opacity(0.14))
                    if let fraction = state.fraction {
                        Capsule()
                            .fill(state.tint)
                            .frame(width: geometry.size.width * fraction)
                    } else {
                        Path { path in
                            let center = geometry.size.height / 2
                            path.move(to: CGPoint(x: 0, y: center))
                            path.addLine(to: CGPoint(x: geometry.size.width, y: center))
                        }
                        .stroke(state.tint.opacity(0.60), style: StrokeStyle(lineWidth: 1.5, dash: [2, 5]))
                    }
                }
                .clipShape(Capsule())
                .animation(reduceMotion || luminanceReduced ? nil : .easeOut(duration: 0.4), value: state.percent)
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct LockScreenDownload: View {
    let state: DownloadState
    var isStale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                DownloadHeading(state: state, isStale: isStale)
                Spacer()
                DownloadReadout(state: state, compact: false)
            }

            DownloadDetails(state: state, isStale: isStale)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
