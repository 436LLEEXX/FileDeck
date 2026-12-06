import SwiftUI
import Combine

/// 下载速度采样器。
///
/// 参考 Cloudn 的 `SpeedSampler`：光看瞬时进度条看不出「是不是卡住了」，
/// 一条速度曲线能立刻分辨。每 0.8 秒采一次字节数，保留最近 48 个点。
@MainActor
final class DownloadMotion: ObservableObject {

    @Published private(set) var speedHistory: [Double] = Array(repeating: 0, count: 48)
    @Published private(set) var speedBytesPerSecond: Double = 0

    private var timer: Timer?
    private var lastBytes: Int64 = 0
    private var sample: (() -> Int64)?

    var speedLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSecond), countStyle: .file) + "/s"
    }

    func start(sample: @escaping () -> Int64) {
        stop()
        self.sample = sample
        lastBytes = sample()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sample = nil
    }

    private func tick() {
        guard let sample else { return }
        let now = sample()
        let delta = max(0, now - lastBytes)
        lastBytes = now
        let instant = Double(delta) / 0.8
        // 轻微平滑，避免分段下载忽高忽低
        speedBytesPerSecond = speedBytesPerSecond * 0.35 + instant * 0.65
        speedHistory.removeFirst()
        speedHistory.append(speedBytesPerSecond)
    }
}

/// 刻度进度环：进度头带圆点，完成瞬间换成对勾并弹一圈粒子。
struct ProgressRing: View {

    let progress: Double
    var size: CGFloat = 64
    var tint: Color = Theme.accent

    @State private var animated: Double = 0
    @State private var burst = false

    private var clamped: Double { min(max(progress, 0), 1) }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.textSecondary.opacity(0.18), lineWidth: 5)

            Circle()
                .trim(from: 0, to: max(animated, 0.001))
                .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.25), value: animated)

            // 环头的小圆点
            if animated < 0.999, animated > 0.01 {
                Circle()
                    .fill(tint)
                    .frame(width: 7, height: 7)
                    .offset(y: -(size - 5) / 2)
                    .rotationEffect(.degrees(360 * animated - 90))
            }

            if clamped >= 0.999 {
                LinearIcon(kind: .check, size: size * 0.44, color: tint, lineWidth: 2.2)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Text("\(Int(clamped * 100))")
                    .font(.system(size: size * 0.24, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
            }

            // 完成时向外弹的一圈点
            if burst {
                ForEach(0..<8, id: \.self) { index in
                    Circle()
                        .fill(tint.opacity(0.75))
                        .frame(width: 4, height: 4)
                        .offset(y: -(size / 2 + 10))
                        .rotationEffect(.degrees(Double(index) * 45))
                        .opacity(burst ? 0 : 1)
                }
            }
        }
        .frame(width: size, height: size)
        .onAppear { animated = clamped }
        .onChange(of: clamped) { _, new in
            withAnimation(.easeInOut(duration: 0.25)) { animated = new }
            if new >= 0.999 {
                burst = false
                withAnimation(.easeOut(duration: 0.65)) { burst = true }
                Task {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    burst = false
                }
            }
        }
    }
}

/// 液体填充进度：两层错相正弦波，水位跟进度走。
struct LiquidFill: View {

    let progress: Double
    var tint: Color = Theme.accent

    private var level: Double { min(max(progress, 0), 1) }

    var body: some View {
        // 空闲和完成状态不跑 TimelineView：常驻逐帧动画只会白白耗电
        if level <= 0 || level >= 1 {
            return AnyView(Rectangle().fill(tint.opacity(level >= 1 ? 0.26 : 0)))
        }
        return AnyView(TimelineView(.animation) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let waterY = size.height * (1 - level)
                for (index, alpha) in [0.16, 0.30].enumerated() {
                    var wave = Path()
                    wave.move(to: CGPoint(x: 0, y: size.height))
                    wave.addLine(to: CGPoint(x: 0, y: waterY))
                    let step: CGFloat = 4
                    var x: CGFloat = 0
                    while x <= size.width {
                        let y = waterY + sin((x / size.width) * .pi * 3 + phase * (index == 0 ? 2.2 : -1.6)
                                             + Double(index) * 1.7) * (3 + CGFloat(index) * 2)
                        wave.addLine(to: CGPoint(x: x, y: y))
                        x += step
                    }
                    wave.addLine(to: CGPoint(x: size.width, y: size.height))
                    wave.closeSubpath()
                    context.fill(wave, with: .color(tint.opacity(alpha)))
                }
            }
        }
        .allowsHitTesting(false))
    }
}

/// 速度曲线：最近 48 个采样点。
struct SpeedSparkline: View {

    let history: [Double]
    var tint: Color = Theme.success
    var height: CGFloat = 34

    var body: some View {
        GeometryReader { geo in
            let maxValue = max(history.max() ?? 1, 1)
            Path { path in
                for (index, value) in history.enumerated() {
                    let x = geo.size.width * CGFloat(index) / CGFloat(max(history.count - 1, 1))
                    let y = geo.size.height * (1 - CGFloat(value / maxValue))
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}
