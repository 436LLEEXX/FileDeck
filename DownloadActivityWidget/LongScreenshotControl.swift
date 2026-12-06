import SwiftUI
import WidgetKit

@main
struct FileDeckWidgetBundle: WidgetBundle {
    var body: some Widget {
        DownloadActivityWidget()
        LongScreenshotControl()
    }
}

struct LongScreenshotControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.bilisave.pro.long-screenshot") {
            ControlWidgetButton(action: OpenLongScreenshotIntent(target: .tool)) {
                Label("长截图", systemImage: "doc.on.doc")
            }
        }
        .displayName("长截图")
        .description("打开 FileDeck 的长截图工具。")
    }
}
