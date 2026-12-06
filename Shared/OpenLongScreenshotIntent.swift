import AppIntents
import Foundation

enum LongScreenshotLaunchTarget: String, AppEnum {
    case tool

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "FileDeck 工具")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .tool: "长截图"
    ]
}

struct OpenLongScreenshotIntent: OpenIntent {
    static let title: LocalizedStringResource = "打开 FileDeck 长截图"
    static let description = IntentDescription("打开长截图工具，选择录屏或重叠截图。")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "打开位置", default: .tool)
    var target: LongScreenshotLaunchTarget

    init() {}

    init(target: LongScreenshotLaunchTarget) {
        self.target = target
    }

    static var parameterSummary: some ParameterSummary {
        Summary("打开 FileDeck 的 \(\.$target)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        LongScreenshotLaunchRequest.enqueue()
        return .result()
    }
}

enum LongScreenshotLaunchRequest {
    private static let key = "tools.pendingLongScreenshot"
    static let notification = Notification.Name("filedeck.openLongScreenshot")

    @MainActor
    static func enqueue() {
        UserDefaults.standard.set(true, forKey: key)
        NotificationCenter.default.post(name: notification, object: nil)
    }

    @MainActor
    static func take() -> Bool {
        guard UserDefaults.standard.bool(forKey: key) else { return false }
        UserDefaults.standard.removeObject(forKey: key)
        return true
    }
}
