import AppIntents
import Foundation
import UIKit

// MARK: - 待处理链接（快捷指令 → 主 App）

extension Notification.Name {
    /// 快捷指令 / URL Scheme 送来了一个待处理链接
    static let pendingShareLink = Notification.Name("com.bilisave.pendingShareLink")
    static let sharedImportReady = Notification.Name("com.bilisave.sharedImportReady")
}

/// 快捷指令和 URL Scheme 无法直接把值塞进 SwiftUI 的输入框，
/// 这里用 UserDefaults 暂存，主 App 回到前台时取走并广播通知。
enum PendingLinkStore {

    private static let key = "pending.share.link"
    private static let draftKey = "pending.share.draft"

    @MainActor
    static func enqueueDraft(_ text: String) {
        UserDefaults.standard.set(text, forKey: draftKey)
        NotificationCenter.default.post(name: .sharedImportReady, object: nil)
    }

    @MainActor
    static func takeDraft() -> String? {
        guard let draft = UserDefaults.standard.string(forKey: draftKey) else { return nil }
        UserDefaults.standard.removeObject(forKey: draftKey)
        return draft
    }

    static func enqueue(_ link: String) {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: key)
    }

    /// 取出并清空。没有待处理内容时返回 nil。
    static func take() -> String? {
        guard let link = UserDefaults.standard.string(forKey: key), !link.isEmpty else {
            return nil
        }
        UserDefaults.standard.removeObject(forKey: key)
        return link
    }

    /// 丢弃待处理内容（UI 已经消费掉了，避免回到前台时重复处理）
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - 快捷指令

/// 把链接或磁力交给 App 解析下载。
struct SaveLinkIntent: AppIntent {

    static var title: LocalizedStringResource = "保存链接到 FileDeck"
    static var description = IntentDescription(
        "把视频页面链接、直链或磁力链接交给 FileDeck 解析并下载。"
    )
    /// 解析和下载都在主 App 里进行
    static var openAppWhenRun: Bool = true

    @Parameter(title: "链接", description: "https:// 开头的视频链接，或 magnet: 磁力链接")
    var link: String

    static var parameterSummary: some ParameterSummary {
        Summary("把 \(\.$link) 加入 FileDeck")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        PendingLinkStore.enqueue(link)
        return .result(dialog: "已加入 FileDeck，正在解析")
    }
}

/// 共享表单把链接或附带提取码的分享文案传给导入框。
struct ImportSharedLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "导入分享链接"
    static var description = IntentDescription("在 FileDeck 打开导入框并填入分享内容。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "分享内容")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("在 FileDeck 中导入 \(\.$text)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty { PendingLinkStore.enqueueDraft(draft) }
        return .result()
    }
}

/// 直接取剪贴板里的链接，省去手动粘贴。
struct SaveClipboardIntent: AppIntent {

    static var title: LocalizedStringResource = "保存剪贴板里的链接"
    static var description = IntentDescription(
        "读取剪贴板中最近复制的链接并交给 FileDeck 解析。适合做「复制链接后一键保存」的自动化。"
    )
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = await MainActor.run { UIPasteboard.general.string ?? "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "剪贴板是空的")
        }
        PendingLinkStore.enqueue(trimmed)
        return .result(dialog: "已取到剪贴板内容，正在解析")
    }
}

/// 让快捷指令 App 里能直接搜到我们的动作
struct BiliSaveShortcuts: AppShortcutsProvider {

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveLinkIntent(),
            phrases: [
                "用 \(.applicationName) 下载",
                "保存链接到 \(.applicationName)",
            ],
            shortTitle: "保存链接",
            systemImageName: "arrow.down.circle"
        )
        AppShortcut(
            intent: OpenLongScreenshotIntent(),
            phrases: ["用 \(.applicationName) 拼长截图"],
            shortTitle: "长截图",
            systemImageName: "doc.on.doc"
        )
        AppShortcut(
            intent: SaveClipboardIntent(),
            phrases: [
                "用 \(.applicationName) 保存剪贴板",
            ],
            shortTitle: "保存剪贴板链接",
            systemImageName: "doc.on.clipboard"
        )
    }
}
