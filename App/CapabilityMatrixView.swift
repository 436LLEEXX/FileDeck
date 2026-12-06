import SwiftUI

/// 平台能力矩阵。这是 App 对外承诺的唯一版本，避免详情页出现假的 4K 按钮。
struct CapabilityMatrixView: View {

    var body: some View {
        List {
            Section {
                Text("这张表反映 v0.1 的真实实现状态，不是宣传文案。标为「实验性」的能力依赖公开页面元数据，随时可能因平台改版失效；标为「未实现」的平台只会做链接识别，不会出现可点的下载按钮。")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(PlatformCapability.current) { capability in
                Section {
                    levelRow("链接识别", capability.detection)
                    levelRow("元数据解析", capability.metadata)
                    levelRow("视频下载", capability.download)

                    HStack(alignment: .top) {
                        Text("画质上限")
                            .font(.subheadline)
                        Spacer(minLength: 12)
                        Text(capability.qualityCeiling)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.trailing)
                    }

                    ForEach(capability.notes, id: \.self) { note in
                        HStack(alignment: .top, spacing: 7) {
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        PlatformGlyph(platform: capability.platform, size: 22)
                        Text(capability.platform.displayName)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.pageBackground)
        .navigationTitle("平台能力")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func levelRow(_ title: String, _ level: PlatformCapability.Level) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            LevelBadge(level: level)
        }
    }
}

struct LevelBadge: View {
    let level: PlatformCapability.Level

    var body: some View {
        Text(level.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(Capsule().fill(tint.opacity(0.15)))
    }

    private var tint: Color {
        switch level {
        case .ready: return Theme.success
        case .experimental: return Theme.warning
        case .loginRequired: return Theme.accent
        case .notImplemented: return Theme.textSecondary
        case .unavailable: return Theme.danger
        }
    }
}
