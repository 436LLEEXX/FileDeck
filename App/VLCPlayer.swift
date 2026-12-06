import Foundation
import UIKit

/// libVLC 的精简封装。
///
/// 只做四件事：打开一个网络 URL、把视频输出挂到 UIView、读进度、seek/暂停。
/// 不引入 SwiftVLC 那套完整 Swift 层（上万行），只直接用 C API。
///
/// 用来播 AVPlayer 不认的格式：mkv / avi / ts / flac 等。
final class VLCPlayer: NSObject, ObservableObject {

    @Published private(set) var isPlaying = false
    @Published private(set) var currentMs: Int64 = 0
    @Published private(set) var totalMs: Int64 = 0
    @Published var errorText: String?

    var progress: Double {
        totalMs > 0 ? min(1, max(0, Double(currentMs) / Double(totalMs))) : 0
    }

    /// 播放倍速
    @Published private(set) var rate: Float = 1.0
    /// VLC 内部音量（0~150）
    @Published private(set) var volume: Int32 = 100

    /// 渲染视图是否已绑定（VLC 必须先绑定再播放）
    private var attached = false
    /// 视图未就绪时暂存的播放请求
    private var pendingPlay = false

    private var instance: OpaquePointer?
    private var media: OpaquePointer?
    private var player: OpaquePointer?
    private var timer: Timer?
    private weak var videoView: UIView?
    private var pendingSeek: (target: Int64, deadline: ContinuousClock.Instant)?

    override init() {
        super.init()
        instance = libvlc_new(0, nil)
        if instance == nil {
            errorText = "libVLC 初始化失败"
        }
    }

    deinit {
        releasePlayer()
        if let instance {
            libvlc_release(instance)
        }
    }

    // MARK: - 生命周期

    /// 打开媒体。成功后再调 `attach(to:)` 与 `play()`。
    @discardableResult
    func prepare(url: URL) -> Bool {
        guard let instance else { return false }
        releasePlayer()
        guard let media = libvlc_media_new_location(url.absoluteString) else {
            errorText = "无法打开媒体地址"
            return false
        }
        self.media = media
        guard let player = libvlc_media_player_new_from_media(instance, media) else {
            errorText = "无法创建播放器"
            return false
        }
        self.player = player
        // 新建的 player 需要重新绑定渲染视图
        attached = false
        pendingPlay = false
        errorText = nil
        if let videoView { attach(to: videoView) }
        dlog("[vlc] prepare 成功：\(url.absoluteString)")
        return true
    }

    /// 把视频画面输出到指定的 View。
    ///
    /// 顺序很重要：VLC 必须先拿到渲染视图再 play，否则会「有声音没画面」。
    /// 如果之前已经请求过播放（视图还没就绪），这里补上。
    func attach(to view: UIView) {
        videoView = view
        guard let player else { return }
        attached = true
        libvlc_media_player_set_nsobject(player, Unmanaged.passUnretained(view).toOpaque())
        dlog("[vlc] set_nsobject 完成")

        if pendingPlay {
            pendingPlay = false
            libvlc_media_player_play(player)
            libvlc_audio_set_volume(player, volume)   // play 之前设的音量会被重置，这里补一次
            isPlaying = true
            startTimer()
            dlog("[vlc] 补执行 play()")
        }
    }

    func play() {
        guard let player else { return }
        // 视图还没绑好就先记下来，等 attach 时再真正 play
        guard attached else {
            pendingPlay = true
            dlog("[vlc] 视图未就绪，play 延后")
            return
        }
        libvlc_media_player_play(player)
        isPlaying = true
        startTimer()
        dlog("[vlc] play() 已调用")
    }

    func pause() {
        guard let player else { return }
        libvlc_media_player_set_pause(player, 1)
        isPlaying = false
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        guard let player else { return }
        // 这版 libvlc（VLC 4）没有 libvlc_media_player_stop，只有 set_pause
        // 注意：vlc.h 没 include <stdbool.h>，Swift 把 bool 导成了 Int32
        libvlc_media_player_set_pause(player, 1)
        isPlaying = false
        pendingSeek = nil
        currentMs = 0
        totalMs = 0
    }

    /// 按比例跳转（0~1）。分片式 BT 下载下会触发对应分片的优先下载。
    func seek(to ratio: Double) {
        guard let player, totalMs > 0, ratio.isFinite else { return }
        let clamped = max(0, min(1, ratio))
        guard libvlc_media_player_set_position(player, clamped, false) == 0 else { return }
        let target = Int64(Double(totalMs) * clamped)
        pendingSeek = (target, .now.advanced(by: .seconds(2)))
        currentMs = target
    }

    /// 倍速播放（0.25 ~ 4.0）
    func setRate(_ value: Float) {
        guard let player else { return }
        let clamped = max(0.25, min(4.0, value))
        rate = clamped
        libvlc_media_player_set_rate(player, clamped)
    }

    /// VLC 内部音量，0 ~ 150（100 为原始音量）
    func setVolume(_ value: Int32) {
        guard let player else { return }
        volume = max(0, min(150, value))
        libvlc_audio_set_volume(player, volume)
    }

    // MARK: - 进度

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.125, repeats: true) { [weak self] _ in
            self?.refreshProgress()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshProgress() {
        guard let player else { return }
        let length = libvlc_media_player_get_length(player)
        let current = libvlc_media_player_get_time(player)
        if length > 0, length != totalMs { totalMs = length }
        let state = libvlc_media_player_get_state(player)
        switch state {
        case libvlc_Playing where !isPlaying: isPlaying = true
        case libvlc_Stopped where totalMs > 0, libvlc_Paused, libvlc_Error:
            if isPlaying { isPlaying = false }
        default: break
        }
        if state == libvlc_Error, errorText == nil {
            errorText = "无法播放此视频"
        }
        // VLC may still report the old time while servicing a seek.
        if let pendingSeek, .now < pendingSeek.deadline,
           current < 0 || abs(current - pendingSeek.target) > 450 { return }
        pendingSeek = nil
        if current >= 0, current != currentMs { currentMs = current }
    }

    private func releasePlayer() {
        timer?.invalidate()
        timer = nil
        pendingSeek = nil
        if let player {
            libvlc_media_player_set_pause(player, 1)
            libvlc_media_player_release(player)
            self.player = nil
        }
        if let media {
            libvlc_media_release(media)
            self.media = nil
        }
    }
}
