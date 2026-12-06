import SwiftUI
import UIKit

/// Native full-screen playback for local videos and the torrent range server.
struct BTPlayerScreen: View {
    let url: URL
    let title: String
    let close: () -> Void
    let setLandscape: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var player = VLCPlayer()

    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrubRatio: Double?
    @State private var surfaceDrag: SurfaceDrag?
    @State private var hudText: String?
    @State private var boost: (rate: Float, wasPlaying: Bool)?

    private enum SurfaceDrag {
        case seek(start: Double)
        case volume(start: Int32)
    }

    private var displayRatio: Double { scrubRatio ?? player.progress }
    private var hasControls: Bool {
        controlsVisible || !player.isPlaying || scrubRatio != nil || voiceOver || player.errorText != nil
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                VLCPlayerView(player: player)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                PlaybackSurfaceInput(enabled: !voiceOver, handle: handleSurface)
                    .accessibilityHidden(true)

                centerButtons
                    .opacity(hasControls ? 1 : 0)
                    .allowsHitTesting(hasControls)
                    .accessibilityHidden(!hasControls)

                if let hudText {
                    Text(hudText)
                        .font(.system(.subheadline, design: .monospaced, weight: .medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.8), in: Capsule())
                        .foregroundStyle(.white)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 66)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("video-gesture-feedback")
                }

                if let error = player.errorText {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .background(.black, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .overlay(alignment: .top) {
                topBar(wide: wide)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .background(alignment: .top) {
                        chromeShade(edge: .top)
                    }
                    .opacity(hasControls ? 1 : 0)
                    .allowsHitTesting(hasControls)
                    .accessibilityHidden(!hasControls)
            }
            .overlay(alignment: .bottom) {
                bottomBar
                    .frame(maxWidth: 850)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(alignment: .bottom) {
                        chromeShade(edge: .bottom)
                    }
                    .opacity(hasControls ? 1 : 0)
                    .allowsHitTesting(hasControls)
                    .accessibilityHidden(!hasControls)
            }
        }
        .background(.black)
        .statusBarHidden()
        .preferredColorScheme(.dark)
        .onAppear {
            if player.prepare(url: url) { player.play() }
            scheduleHide()
        }
        .onDisappear {
            endBoost()
            hideTask?.cancel()
            player.stop()
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing { scheduleHide() }
            else { hideTask?.cancel(); controlsVisible = true }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            endBoost()
            endSurfaceDrag(commit: false)
        }
    }

    private func chromeShade(edge: UnitPoint) -> some View {
        LinearGradient(colors: [.black.opacity(0.86), .clear], startPoint: edge,
                       endPoint: edge == .top ? .bottom : .top)
            .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
            .allowsHitTesting(false)
    }

    private func topBar(wide: Bool) -> some View {
        HStack(spacing: 10) {
            Button(action: close) { controlIcon("xmark") }
                .accessibilityLabel("关闭播放器")
                .accessibilityIdentifier("close-video-player")

            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                setLandscape(!wide)
                scheduleHide()
            } label: {
                controlIcon(wide ? "rectangle.portrait" : "rectangle")
            }
            .accessibilityLabel(wide ? "切换为竖屏" : "切换为横屏")
            .accessibilityIdentifier(wide ? "video-to-portrait" : "video-to-landscape")

            Menu {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2, 3], id: \.self) { value in
                    Button {
                        player.setRate(Float(value))
                        scheduleHide()
                    } label: {
                        if abs(player.rate - Float(value)) < 0.01 {
                            Label(rateLabel(Float(value)), systemImage: "checkmark")
                        } else {
                            Text(rateLabel(Float(value)))
                        }
                    }
                }
            } label: {
                Text(rateLabel(player.rate))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 33)
                    .background(.white.opacity(0.13), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("播放速度")
            .accessibilityValue(rateLabel(player.rate))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private func controlIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 33, height: 33)
            .background(.white.opacity(0.13), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var centerButtons: some View {
        HStack(spacing: 29) {
            Button { skip(-15) } label: {
                controlIcon("gobackward.15")
            }
            .accessibilityLabel("后退 15 秒")

            Button {
                player.toggle()
                scheduleHide()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 23, weight: .semibold))
                    .frame(width: 56, height: 56)
                    .background(.black.opacity(0.56), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.20)) }
                    .contentShape(Circle())
            }
            .accessibilityLabel(player.isPlaying ? "暂停视频" : "播放视频")
            .accessibilityIdentifier("toggle-video-playback")

            Button { skip(15) } label: {
                controlIcon("goforward.15")
            }
            .accessibilityLabel("前进 15 秒")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private var bottomBar: some View {
        VStack(spacing: 2) {
            MediaFilmstrip(url: url.isFileURL ? url : nil, position: Binding(
                get: { displayRatio },
                set: { scrubRatio = $0 }
            ), duration: Double(player.totalMs) / 1000) { phase in
                switch phase {
                case .began: beginSeek()
                case .ended: finishSeek()
                case .cancelled:
                    scrubRatio = nil
                    scheduleHide()
                }
            }
            .allowsHitTesting(surfaceDrag == nil && boost == nil)
            HStack {
                Text(timeLabel(scrubRatio.map { Int64(Double(player.totalMs) * $0) } ?? player.currentMs))
                    .foregroundStyle(scrubRatio == nil ? Color.white : Theme.accent)
                Spacer()
                Text(player.totalMs > 0 ? timeLabel(player.totalMs) : "––:––")
                    .foregroundStyle(.white.opacity(0.75))
            }
            .font(.caption.monospacedDigit())
            .accessibilityHidden(true)
        }
    }

    private func handleSurface(_ event: PlaybackSurfaceInput.Event) {
        switch event {
        case .tap:
            guard player.isPlaying else { return }
            hideTask?.cancel()
            setControls(!controlsVisible)
            if controlsVisible { scheduleHide() }
        case let .pan(translation, width):
            guard boost == nil, surfaceDrag != nil || scrubRatio == nil else { return }
            if surfaceDrag == nil {
                if abs(translation.x) >= abs(translation.y) {
                    guard player.totalMs > 0 else { return }
                    surfaceDrag = .seek(start: displayRatio)
                    beginSeek()
                } else {
                    surfaceDrag = .volume(start: player.volume)
                    hideTask?.cancel()
                }
            }
            switch surfaceDrag {
            case let .seek(start):
                let duration = Double(player.totalMs)
                let span = min(0.6, 60_000 / duration)
                let ratio = min(1, max(0, start + translation.x / max(1, width) * span))
                scrubRatio = ratio
                hudText = "\(timeLabel(Int64(duration * ratio))) / \(timeLabel(player.totalMs))"
            case let .volume(start):
                let target = min(150, max(0, start - Int32(translation.y / 3)))
                if target != player.volume { player.setVolume(target) }
                hudText = "音量 \(target)%"
            case nil:
                break
            }
        case .endPan:
            endSurfaceDrag(commit: true)
        case .cancelPan:
            endSurfaceDrag(commit: false)
        case .beginBoost:
            guard boost == nil, surfaceDrag == nil, scrubRatio == nil, player.errorText == nil,
                  player.isPlaying || player.totalMs > 0 else { return }
            boost = (player.rate, player.isPlaying)
            hideTask?.cancel()
            if !player.isPlaying { player.play() }
            let temporaryRate = max(2, player.rate)
            player.setRate(temporaryRate)
            hudText = "\(rateLabel(temporaryRate)) 快进"
        case .endBoost:
            endBoost()
        }
    }

    private func endSurfaceDrag(commit: Bool) {
        guard let surfaceDrag else { return }
        if case .seek = surfaceDrag {
            if commit {
                finishSeek()
                setControls(true)
            } else {
                scrubRatio = nil
            }
        }
        self.surfaceDrag = nil
        hudText = nil
        scheduleHide()
    }

    private func endBoost() {
        guard let boost else { return }
        self.boost = nil
        player.setRate(boost.rate)
        if !boost.wasPlaying { player.pause() }
        hudText = nil
        scheduleHide()
    }

    private func beginSeek() {
        hideTask?.cancel()
        if scrubRatio == nil { scrubRatio = player.progress }
    }

    private func finishSeek() {
        if let ratio = scrubRatio { player.seek(to: ratio) }
        scrubRatio = nil
        scheduleHide()
    }

    private func skip(_ seconds: Int64) {
        guard player.totalMs > 0 else { return }
        let target = player.currentMs + seconds * 1000
        player.seek(to: Double(target) / Double(player.totalMs))
        scheduleHide()
    }

    private func setControls(_ visible: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            controlsVisible = visible
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard scrubRatio == nil, surfaceDrag == nil, boost == nil, player.isPlaying, !voiceOver else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            setControls(false)
        }
    }

    private func rateLabel(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func timeLabel(_ ms: Int64) -> String {
        let total = max(0, ms) / 1000
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%lld:%02lld:%02lld", hours, minutes, seconds) }
        return String(format: "%02lld:%02lld", minutes, seconds)
    }
}

/// Recognizers are confined to the video layer, underneath the independent controls and filmstrip.
private struct PlaybackSurfaceInput: UIViewRepresentable {
    enum Event {
        case tap, pan(CGPoint, CGFloat), endPan, cancelPan, beginBoost, endBoost
    }

    let enabled: Bool
    let handle: (Event) -> Void

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        view.handle = handle
        view.isUserInteractionEnabled = enabled
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var handle: ((Event) -> Void)?
        private let tap = UITapGestureRecognizer()
        private let pan = UIPanGestureRecognizer()
        private let press = UILongPressGestureRecognizer()

        init() {
            super.init(frame: .zero)
            tap.addTarget(self, action: #selector(tapped))
            pan.addTarget(self, action: #selector(panned(_:)))
            press.addTarget(self, action: #selector(pressed(_:)))
            pan.maximumNumberOfTouches = 1
            press.minimumPressDuration = 0.35
            press.allowableMovement = 12
            press.delegate = self
            tap.require(toFail: pan)
            tap.require(toFail: press)
            pan.require(toFail: press)
            addGestureRecognizer(tap)
            addGestureRecognizer(pan)
            addGestureRecognizer(press)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touch.location(in: self).x >= bounds.width * 0.65
        }

        @objc private func tapped() { handle?(.tap) }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began, .changed:
                handle?(.pan(gesture.translation(in: self), bounds.width))
            case .ended:
                handle?(.pan(gesture.translation(in: self), bounds.width))
                handle?(.endPan)
            case .cancelled, .failed: handle?(.cancelPan)
            default: break
            }
        }

        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: handle?(.beginBoost)
            case .ended, .cancelled, .failed: handle?(.endBoost)
            default: break
            }
        }
    }
}

// MARK: - libVLC 渲染视图

/// libVLC 的渲染宿主。
///
/// **必须等视图有真实尺寸再绑定**：`makeUIView` 时 SwiftUI 还没算好布局，
/// bounds 是 0×0，此时 `libvlc_media_player_set_nsobject` 会绑到一个零尺寸的层上，
/// 表现就是「音频有、画面全黑」。
/// 所以把绑定推迟到第一次 `layoutSubviews`（且尺寸 > 0）。
final class VLCVideoUIView: UIView {

    weak var player: VLCPlayer?
    private var didAttach = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !didAttach, bounds.width > 1, bounds.height > 1 else { return }
        guard let player else { return }
        didAttach = true
        player.attach(to: self)
        dlog("[vlc] 渲染视图绑定 \(Int(bounds.width))x\(Int(bounds.height))")
    }
}

struct VLCPlayerView: UIViewRepresentable {

    let player: VLCPlayer

    func makeUIView(context: Context) -> VLCVideoUIView {
        let view = VLCVideoUIView()
        view.backgroundColor = .black
        view.player = player
        return view
    }

    func updateUIView(_ uiView: VLCVideoUIView, context: Context) {
        uiView.player = player
    }
}
