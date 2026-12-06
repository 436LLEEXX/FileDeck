import SwiftUI

struct HistoryView: View {

    @EnvironmentObject private var history: ImportHistoryStore
    @State private var showClearConfirm = false

    var body: some View {
        List {
            if history.entries.isEmpty {
                EmptyHint(
                    title: "还没有导入记录",
                    detail: "识别过的链接会出现在这里，仅保存脱敏后的地址",
                    systemImage: "clock"
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                Section {
                    ForEach(history.entries) { entry in
                        row(entry)
                            .listRowBackground(Theme.card)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    history.delete(entry)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                } footer: {
                    Text("历史只保存脱敏后的地址（查询参数已抹除），用于回顾，不支持一键还原原始链接。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.pageBackground)
        .navigationTitle("导入历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) {
                    showClearConfirm = true
                }
                .disabled(history.entries.isEmpty)
            }
        }
        .confirmationDialog("清空全部导入历史？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) { history.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作不可撤销。")
        }
    }

    private func row(_ entry: ImportHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 11) {
            PlatformGlyph(platform: entry.platform, size: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.platform.displayName)
                        .font(.subheadline.weight(.medium))
                    outcomeChip(entry.outcome)
                }
                Text(entry.redactedURL)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !entry.snippet.isEmpty {
                    Text(entry.snippet)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary.opacity(0.8))
                        .lineLimit(2)
                }
                Text(entry.detectedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func outcomeChip(_ outcome: ImportHistoryEntry.Outcome) -> some View {
        let tint: Color = {
            switch outcome {
            case .downloaded: return Theme.success
            case .resolved: return Theme.accent
            case .failed: return Theme.danger
            case .imported: return Theme.textSecondary
            }
        }()
        return StatusChip(text: outcome.label, tint: tint, filled: true)
    }
}
