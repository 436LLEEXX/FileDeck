import SwiftUI
import UIKit

struct ShortcutsHelpView: View {

    @EnvironmentObject private var app: AppEnvironment
    @State private var copied: String?

    var body: some View {
        List {
            Section("从其他 App 分享") {
                step(1, "在「快捷指令」新建一条指令，命名为「发到 FileDeck」。")
                step(2, "在详情里打开「在共享表单中显示」，接收 URL 和文本。")
                step(3, "添加 FileDeck 的「导入分享链接」动作，将「分享内容」设为「快捷指令输入」。")
                Button("打开快捷指令", systemImage: "arrow.up.forward.app") {
                    if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
                }
                Text("设置一次后，其他 App 的系统分享表单即可把链接直接填进 FileDeck。")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }

            Section("可用的入口") {
                ForEach(DeepLink.templates) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                        Text(item.detail)
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                        HStack(spacing: 8) {
                            Text(item.url)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button {
                                UIPasteboard.general.string = item.url
                                copied = item.url
                                app.toast = "已复制"
                            } label: {
                                Image(systemName: copied == item.url ? "checkmark" : "doc.on.doc")
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("已经支持的唤起方式") {
                Label("magnet: 磁力链接（注册为系统可打开类型）", systemImage: "bolt.horizontal.circle")
                    .font(.footnote)
                Label(".torrent 文件「用 \(Theme.appDisplayName) 打开」", systemImage: "doc")
                    .font(.footnote)
                Label("bilisave://save?url=…  视频页面 / 网盘直链", systemImage: "link")
                    .font(.footnote)
                Label("bilisave://browser?url=…  直接开内置浏览器", systemImage: "safari")
                    .font(.footnote)
            }
        }
        .navigationTitle("快捷指令与分享")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Theme.accent, in: Circle())
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
