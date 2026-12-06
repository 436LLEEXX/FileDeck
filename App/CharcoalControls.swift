import SwiftUI

struct FlowSurface: ViewModifier {
    var radius: CGFloat = 14

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(Theme.card, in: shape)
            .overlay { shape.strokeBorder(Theme.hairline, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct FlowButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        configuration.label
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .padding(.horizontal, 13)
            .background(primary ? Theme.accentSolid : Theme.card, in: shape)
            .overlay { shape.strokeBorder(primary ? .clear : Theme.hairline, lineWidth: 1) }
            .foregroundStyle(primary ? Theme.prominentText : Theme.textPrimary)
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.82 : 1) : 0.42)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct FlowIcon: View {
    let symbol: String
    var size: CGFloat = 36
    var emphasized = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.41, weight: .medium))
            .foregroundStyle(emphasized ? Theme.accent : Theme.textSecondary)
            .frame(width: size, height: size)
            .background(emphasized ? Theme.accentSoft : Theme.hairline.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct FlowSearchField: View {
    let prompt: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $query, prompt: Text(prompt).foregroundStyle(Theme.textSecondary))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .font(.subheadline)
                .accessibilityLabel(prompt)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 32, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .modifier(FlowSurface(radius: 10))
    }
}

struct FlowFilterChip: View {
    let title: String
    var count: Int? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).fontWeight(selected ? .semibold : .medium)
                if let count { Text(count.formatted()).monospacedDigit() }
            }
            .font(.subheadline)
            .fixedSize()
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
            .background(selected ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Theme.accentMuted : .clear) }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WorkProgressTrack: View {
    let progress: Double?
    var moving = true
    var height: CGFloat = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isActiveTab) private var isActive

    var body: some View {
        Group {
            if let progress, progress.isFinite {
                WorkSegments(value: max(0, min(1, progress)), pulse: nil)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: progress)
            } else if moving && isActive && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1 / 24)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
                    WorkSegments(value: 0, pulse: phase)
                }
            } else {
                WorkSegments(value: 0, pulse: nil)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

private struct WorkSegments: View, Animatable {
    var value: Double
    let pulse: Double?

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let count = 36
            let stride = size.width / Double(count)
            let width = max(1, stride - 2)
            for index in 0..<count {
                let x = Double(index) * stride
                let bar = CGRect(x: x, y: 0, width: width, height: size.height)
                let path = Path(roundedRect: bar, cornerRadius: min(2, width / 3))
                context.fill(path, with: .color(Theme.hairline))
                let ratio = Double(index) / Double(count)
                if let pulse {
                    let center = 1.4 * pulse - 0.2
                    let amount = max(0, 1 - abs(ratio - center) * 6)
                    if amount > 0 { context.fill(path, with: .color(Theme.accent.opacity(amount * 0.75))) }
                } else if value > ratio {
                    var fill = context
                    fill.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * value, height: size.height)))
                    let alpha = value >= 0.999 ? 0.88 : max(0.63, 1 - (value - ratio) * 0.32)
                    fill.fill(path, with: .color(Theme.accent.opacity(alpha)))
                }
            }
        }
    }
}

struct WorkProgressReadout: View {
    let status: String
    let progress: Double?
    var secondary: String? = nil
    var moving: Bool = true
    var isComplete: Bool = false
    var showsPercent = true

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(status)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(isComplete ? Theme.success : Theme.textSecondary)
                Spacer(minLength: 8)
                if showsPercent, let progress, progress.isFinite {
                    Text("\(percent(progress))%")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .contentTransition(.numericText())
                }
            }
            WorkProgressTrack(progress: progress, moving: moving)
            if let secondary, !secondary.isEmpty {
                Text(secondary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func percent(_ progress: Double) -> Int {
        min(isComplete ? 100 : 99, max(0, Int((min(1, progress) * 100).rounded())))
    }
}

struct TransferBars: View {
    let samples: [Double]
    var height: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let peak = max(1.0, samples.max() ?? 0)
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(Array(samples.enumerated()), id: \.offset) { index, sample in
                    let fill = sample > 0 ? max(3, proxy.size.height * sample / peak) : 0
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.hairline.opacity(0.65))
                        .overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Theme.accent.opacity(index == samples.count - 1 ? 0.95 : 0.57))
                                .frame(height: fill)
                        }
                }
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: samples)
        .accessibilityHidden(true)
    }
}

struct CharcoalDock: View {
    @Binding var selection: AppTab
    var queueBadge: Int
    var downloadState: DownloadActivityAttributes.ContentState? = nil

    private let items: [(AppTab, String, String)] = [
        (.home, "工作台", "macwindow"), (.tools, "工具", "square.grid.2x2"),
        (.queue, "任务", "list.bullet"), (.library, "文件", "folder"), (.drives, "网盘", "cloud")
    ]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(items, id: \.0) { tab, title, symbol in
                let selected = selection == tab
                Button {
                    selection = tab
                } label: {
                    VStack(spacing: 3) {
                        Group {
                            if tab == .queue, let downloadState {
                                DownloadActivityGlyph(state: downloadState, size: 21)
                            } else {
                                Image(systemName: symbol)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(selected ? Theme.accent : Theme.textSecondary)
                                    .overlay(alignment: .topTrailing) {
                                        if tab == .queue && queueBadge > 0 {
                                            Circle().fill(Theme.accent).frame(width: 5, height: 5).offset(x: 5, y: -2)
                                        }
                                    }
                            }
                        }
                        .frame(height: 21)
                        .accessibilityHidden(true)
                        Text(title)
                            .font(.caption2.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 45)
                    .background(selected ? Theme.card : .clear, in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(tab == .queue && queueBadge > 0 ? "\(queueBadge) 个进行中的任务" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .background {
            Theme.pageBackground.ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        }
    }
}
