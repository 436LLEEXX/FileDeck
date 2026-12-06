import Foundation
import SwiftUI

enum CloudDrive: String, CaseIterable, Identifiable {
    case baidu = "百度网盘"
    case alipan = "阿里云盘"
    case quark = "夸克网盘"
    case pan123 = "123 云盘"
    case tianyi = "天翼云盘"
    case mobile = "中国移动云盘"
    case xunlei = "迅雷云盘"
    case uc = "UC 网盘"
    case dropbox = "Dropbox"
    case pikpak = "PikPak"

    var id: Self { self }

    var home: String {
        switch self {
        case .baidu: "https://pan.baidu.com/disk/main"
        case .alipan: "https://www.alipan.com/drive"
        case .quark: "https://pan.quark.cn/"
        case .pan123: "https://www.123pan.com/"
        case .tianyi: "https://cloud.189.cn/web/main"
        case .mobile: "https://yun.139.com/"
        case .xunlei: "https://pan.xunlei.com/"
        case .uc: "https://drive.uc.cn/"
        case .dropbox: "https://www.dropbox.com/"
        case .pikpak: "https://mypikpak.com/drive"
        }
    }

    private var hosts: Set<String> {
        switch self {
        case .baidu: ["pan.baidu.com", "yun.baidu.com"]
        case .alipan: ["www.alipan.com", "alipan.com", "www.aliyundrive.com", "aliyundrive.com"]
        case .quark: ["pan.quark.cn"]
        case .pan123: ["www.123pan.com", "123pan.com", "www.123684.com", "www.123865.com", "www.123pan.cn", "123pan.cn"]
        case .tianyi: ["cloud.189.cn"]
        case .mobile: ["yun.139.com", "caiyun.139.com"]
        case .xunlei: ["pan.xunlei.com"]
        case .uc: ["drive.uc.cn"]
        case .dropbox: ["dropbox.com", "www.dropbox.com"]
        case .pikpak: ["mypikpak.com", "www.mypikpak.com"]
        }
    }

    struct Share: Identifiable {
        let drive: CloudDrive
        let url: URL
        let accessCode: String?

        var id: URL { url }
    }

    static func provider(for url: URL) -> CloudDrive? {
        guard let host = url.host?.lowercased(), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return nil }
        return allCases.first { $0.hosts.contains(host) }
    }
}

struct CloudLoginView: View {
    var preferredDrive: CloudDrive? = nil
    @State private var active: CloudDrive?

    private var providers: [CloudDrive] {
        guard let preferredDrive else { return CloudDrive.allCases }
        return [preferredDrive] + CloudDrive.allCases.filter { $0 != preferredDrive }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("这里使用内置浏览器的会话。需要在任务中下载或管理网盘时，可到「设置 › 网盘与平台账号」验证登录。")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                VStack(spacing: 0) {
                    ForEach(providers) { drive in
                        Button { active = drive } label: {
                            HStack(spacing: 10) {
                                FlowIcon(symbol: "externaldrive")
                                Text(drive.rawValue).font(.subheadline.weight(.medium))
                                Spacer()
                                Text("登录").font(.footnote).foregroundStyle(Theme.accent)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textSecondary)
                            }
                            .foregroundStyle(Theme.textPrimary)
                            .frame(minHeight: 53)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("登录\(drive.rawValue)")
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.pageBackground)
        .navigationTitle("网页登录")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $active) { drive in
            WebBrowserView(startURL: drive.home, loginOnly: true)
        }
    }
}
