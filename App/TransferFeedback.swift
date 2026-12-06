import AudioToolbox
import SwiftUI

/// A brief, non-interactive confirmation that remains visible over a presented sheet.
@MainActor
final class TransferFeedback: ObservableObject {
    static let shared = TransferFeedback()
    static let soundKey = "downloads.taskSounds"

    enum Kind: String {
        case finished = "TransferComplete"
        case removed = "TransferRemove"
        case history = "TransferHistory"

        var soundName: String { self == .history ? Self.removed.rawValue : rawValue }

        @MainActor var tint: Color {
            switch self {
            case .finished: Theme.success
            case .removed, .history: Theme.accent
            }
        }

        func title(count: Int) -> String {
            switch self {
            case .finished: count == 1 ? "下载完成" : "\(count) 个下载完成"
            case .removed: count == 1 ? "已移除任务" : "已移除 \(count) 个任务"
            case .history: count == 1 ? "已移除记录" : "已移除 \(count) 条记录"
            }
        }
    }

    struct Event: Identifiable {
        let id: UUID
        let kind: Kind
        let count: Int
        let name: String?
        var title: String { kind.title(count: count) }
    }

    @Published private(set) var event: Event?
    private var window: UIWindow?
    private var hideTask: Task<Void, Never>?
    private var lastEventAt = Date.distantPast
    private var soundIDs: [String: SystemSoundID] = [:]

    static var soundsEnabled: Bool {
        (UserDefaults.standard.object(forKey: soundKey) as? Bool) ?? true
    }

    func finished(_ name: String) {
        if UIApplication.shared.applicationState == .active {
            show(.finished, name: name)
        } else {
            DownloadAlerts.post(name: name)
        }
    }

    func removed(name: String? = nil, count: Int = 1, history: Bool = false) {
        show(history ? .history : .removed, name: name, count: count)
    }

    private func show(_ kind: Kind, name: String?, count: Int = 1) {
        guard count > 0, UIApplication.shared.applicationState == .active,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) })
        else { return }
        install(in: scene)
        hideTask?.cancel()
        let now = Date()
        let prior = event.flatMap { $0.kind == kind && now.timeIntervalSince(lastEventAt) < 0.8 ? $0 : nil }
        let next = Event(id: prior?.id ?? UUID(), kind: kind, count: (prior?.count ?? 0) + count, name: name)
        lastEventAt = now
        withAnimation(animation) { event = next }
        if prior == nil {
            play(kind)
            if kind == .finished { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            else { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
            UIAccessibility.post(notification: .announcement, argument: next.title)
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.1))
            guard !Task.isCancelled, let self else { return }
            withAnimation(self.animation) { self.event = nil }
        }
    }

    private var animation: Animation {
        UIAccessibility.isReduceMotionEnabled ? .easeInOut(duration: 0.14) : .spring(response: 0.32, dampingFraction: 0.85)
    }

    private func play(_ kind: Kind) {
        guard Self.soundsEnabled else { return }
        let name = kind.soundName
        if let id = soundIDs[name] {
            AudioServicesPlaySystemSound(id)
            return
        }
        guard let url = Bundle.main.url(forResource: name, withExtension: "caf") else { return }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError else { return }
        let soundID = id
        var isUISound: UInt32 = 1
        AudioServicesSetProperty(kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size),
                                 [soundID], UInt32(MemoryLayout<UInt32>.size), &isUISound)
        soundIDs[name] = id
        AudioServicesPlaySystemSound(id)
    }

    private func install(in scene: UIWindowScene) {
        guard window?.windowScene !== scene else { return }
        window?.isHidden = true
        let host = UIHostingController(rootView: TransferFeedbackHost(feedback: self))
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.windowLevel = .alert + 2
        window.isUserInteractionEnabled = false
        window.isHidden = false
        self.window = window
    }
}

private struct TransferFeedbackHost: View {
    @ObservedObject var feedback: TransferFeedback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .overlay(alignment: .top) {
                if let event = feedback.event {
                    TransferFeedbackBanner(event: event)
                        .id(event.id)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .transition(reduceMotion ? .opacity : .offset(y: -9).combined(with: .opacity))
                }
            }
            .allowsHitTesting(false)
    }
}

private struct TransferFeedbackBanner: View {
    let event: TransferFeedback.Event
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(event.kind.tint.opacity(0.12))
                Circle()
                    .trim(from: 0, to: revealed || reduceMotion ? (event.kind == .finished ? 1 : 0.76) : 0.01)
                    .stroke(event.kind.tint.opacity(0.78), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(2)
                Image(systemName: event.kind == .finished ? "checkmark" : "minus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(event.kind.tint)
                    .scaleEffect(revealed || reduceMotion ? 1 : 0.55)
                    .opacity(revealed || reduceMotion ? 1 : 0)
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                if let name = event.name, !name.isEmpty {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 220, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, 7)
        .padding(.trailing, 15)
        .padding(.vertical, 7)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.hairline) }
        .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(event.kind == .finished ? "download-feedback-finished" : "download-feedback-removed")
        .task {
            guard !reduceMotion else { return }
            await Task.yield()
            withAnimation(.easeOut(duration: 0.28)) { revealed = true }
        }
    }
}
