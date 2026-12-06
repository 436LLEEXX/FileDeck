import Foundation
import Network

/// 网络类型监听。BT 的「仅 Wi-Fi」策略靠它判断当前是不是蜂窝网络。
@MainActor
final class NetworkMonitor: ObservableObject {

    static let shared = NetworkMonitor()

    /// 当前是否在 Wi-Fi / 有线网络
    @Published private(set) var isWiFi = true
    /// 当前是否按流量计费（蜂窝、个人热点）
    @Published private(set) var isExpensive = false
    @Published private(set) var isConnected = true

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.bilisave.network")

    /// 网络切换回调（由 BTDownloadManager 注册，用来暂停/恢复任务）
    var onChange: ((Bool) -> Void)?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let expensive = path.isExpensive
            let connected = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let changed = self.isWiFi != wifi || self.isConnected != connected
                self.isWiFi = wifi
                self.isExpensive = expensive
                self.isConnected = connected
                if changed {
                    self.onChange?(wifi)
                }
            }
        }
        monitor.start(queue: queue)
    }

    var interfaceLabel: String {
        if !isConnected { return "未联网" }
        return isWiFi ? "Wi-Fi" : (isExpensive ? "蜂窝网络" : "其它网络")
    }
}
