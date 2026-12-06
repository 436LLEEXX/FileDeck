import Combine
import Foundation
import UIKit

#if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
import ScreenCaptureKit
#endif

/// The picker grants one user-confirmed stream. Only record after FileDeck leaves the foreground.
@available(iOS 27.0, *)
@MainActor
final class LongScreenshotCapture: NSObject, ObservableObject {
    static let shared = LongScreenshotCapture()

    enum Phase: Equatable {
        case idle
        case awaitingConfirmation
        case starting
        case ready
        case recording
        case finishing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var output: URL?
    @Published private(set) var errorMessage: String?

    #if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var recording: SCRecordingOutput?
    private var temporaryURL: URL?
    private var timeout: Task<Void, Never>?
    private var observing = false

    var isAvailable: Bool { picker.isAvailable }

    private override init() {
        super.init()
        let directory = FileManager.default.temporaryDirectory
        let leftovers = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in leftovers ?? [] where file.lastPathComponent.hasPrefix("FileDeck-Scroll-") && file.pathExtension == "mp4" {
            try? FileManager.default.removeItem(at: file)
        }
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(didEnterBackground),
                                  name: UIApplication.didEnterBackgroundNotification, object: nil)
        notifications.addObserver(self, selector: #selector(willEnterForeground),
                                  name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    func requestCapture() {
        guard phase == .idle else { return }
        guard isAvailable, UIApplication.shared.applicationState == .active else {
            errorMessage = "当前设备或状态无法启动屏幕共享。你仍可以导入系统录屏。"
            return
        }

        if let output { try? FileManager.default.removeItem(at: output) }
        output = nil
        errorMessage = nil
        phase = .awaitingConfirmation
        var configuration = SCContentSharingPickerConfiguration()
        configuration.showsMicrophoneControl = false
        configuration.showsCameraControl = false
        picker.defaultConfiguration = configuration
        observing = true
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    /// The consumer owns the temporary file after this call.
    func takeOutput() -> URL? {
        let url = output
        output = nil
        return url
    }

    func stop() {
        guard phase != .idle, phase != .finishing else { return }
        guard let stream else {
            reset()
            return
        }

        phase = .finishing
        scheduleFinalizationTimeout(for: stream)
        Task {
            do {
                try await stream.stopCapture()
                guard self.stream === stream else { return }
                if recording == nil { reset() }
            } catch {
                guard self.stream === stream else { return }
                fail("无法停止屏幕共享：\(error.localizedDescription)")
            }
        }
    }

    @objc private func didEnterBackground() {
        if phase == .ready { beginRecording() }
    }

    @objc private func willEnterForeground() {
        // Stop before our tool view enters the output.
        if phase == .recording { stop() }
    }

    private func startStream(filter: SCContentFilter) {
        guard phase == .awaitingConfirmation else { return }
        guard !filter.isMicrophoneEnabled else {
            fail("请关闭麦克风后重新启动屏幕共享。")
            return
        }
        phase = .starting

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        Task {
            do {
                try await stream.startCapture()
                guard self.stream === stream else {
                    try? await stream.stopCapture()
                    return
                }
                guard phase == .starting else { return }
                phase = .ready
                if UIApplication.shared.applicationState == .background {
                    beginRecording()
                } else {
                    scheduleReadyTimeout()
                }
            } catch {
                guard self.stream === stream else { return }
                fail("无法开始屏幕共享：\(error.localizedDescription)")
            }
        }
    }

    private func beginRecording() {
        guard phase == .ready, let stream else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileDeck-Scroll-\(UUID().uuidString).mp4")
        temporaryURL = url
        let configuration = SCRecordingOutputConfiguration()
        configuration.outputURL = url
        let recording = SCRecordingOutput(configuration: configuration, delegate: self)
        self.recording = recording
        phase = .recording
        do {
            try stream.addRecordingOutput(recording)
            scheduleRecordingLimits()
        } catch {
            fail("无法保存屏幕录像：\(error.localizedDescription)")
        }
    }

    private func scheduleReadyTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, phase == .ready else { return }
            stop()
        }
    }

    private func scheduleRecordingLimits() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, phase == .recording, let recording else { return }
                if clock.now - start >= .seconds(90) || recording.recordedFileSize >= 200 * 1024 * 1024 {
                    stop()
                    return
                }
            }
        }
    }

    private func scheduleFinalizationTimeout(for stream: SCStream) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.stream === stream, phase == .finishing else { return }
            fail("屏幕录像未能保存。请重试，或导入系统录屏。")
        }
    }

    private func stopObserving() {
        guard observing else { return }
        observing = false
        picker.remove(self)
        picker.isActive = false
    }

    private func reset(keepingOutput: Bool = false) {
        timeout?.cancel()
        timeout = nil
        stopObserving()
        if !keepingOutput, let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
        temporaryURL = nil
        recording = nil
        stream = nil
        phase = .idle
    }

    private func fail(_ message: String) {
        let failedStream = stream
        reset()
        errorMessage = message
        if let failedStream {
            Task { try? await failedStream.stopCapture() }
        }
    }

    private func finish(_ recording: SCRecordingOutput) {
        guard self.recording === recording else { return }
        guard let temporaryURL,
              let size = try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, recording.recordedDuration.seconds > 0.2 else {
            fail("没有录到可用画面，请在切换到目标页面后再返回。")
            return
        }
        output = temporaryURL
        let finishedStream = stream
        let needsStop = phase != .finishing
        reset(keepingOutput: true)
        if needsStop, let finishedStream {
            Task { try? await finishedStream.stopCapture() }
        }
    }
    #else
    var isAvailable: Bool { false }

    func requestCapture() {
        errorMessage = "当前设备无法启动屏幕共享。你仍可以导入系统录屏。"
    }

    func takeOutput() -> URL? { nil }
    func stop() {}
    #endif
}

#if canImport(ScreenCaptureKit) && !targetEnvironment(simulator)
@available(iOS 27.0, *)
extension LongScreenshotCapture: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            if phase == .awaitingConfirmation { reset() }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in startStream(filter: filter) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            if phase == .awaitingConfirmation {
                fail("无法打开系统屏幕共享：\(error.localizedDescription)")
            }
        }
    }
}

@available(iOS 27.0, *)
extension LongScreenshotCapture: SCStreamDelegate, SCRecordingOutputDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            // The picker or the system may stop a stream from outside FileDeck.
            if recording != nil {
                phase = .finishing
                scheduleFinalizationTimeout(for: stream)
            } else {
                reset()
            }
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in finish(recordingOutput) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            if recording === recordingOutput { fail("录屏失败：\(error.localizedDescription)") }
        }
    }
}
#endif
