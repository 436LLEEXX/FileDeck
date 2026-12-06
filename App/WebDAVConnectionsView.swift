import SwiftUI
import Security

struct WebDAVConnection: Codable, Identifiable {
    let id: UUID
    let name: String
    let root: URL
    let username: String

    var host: String { root.host ?? "WebDAV" }

    static func parse(id: UUID, name: String, address: String, username: String) throws -> Self {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var location = URLComponents(string: address),
              let host = location.host?.lowercased(), !host.isEmpty,
              ["https", "http"].contains(location.scheme?.lowercased() ?? ""),
              location.query == nil, location.fragment == nil,
              location.user == nil, location.password == nil else { throw RemoteCatalogError.invalidAddress }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.contains(":") || user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw InvalidConnection.invalidUsername
        }
        if location.scheme?.lowercased() == "http" {
            let local = host == "localhost" || host.hasSuffix(".local") || URLGuard.isPrivateOrLocalHost(host)
            guard local, user.isEmpty else { throw InvalidConnection.requiresHTTPS }
        }
        if !location.percentEncodedPath.hasSuffix("/") { location.percentEncodedPath += "/" }
        guard let url = location.url, RemoteAccess.pathComponents(url) != nil else { throw RemoteCatalogError.invalidAddress }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(id: id, name: normalized.isEmpty ? host : normalized, root: url, username: user)
    }

    func catalog(password: String) -> RemoteCatalog {
        let authorization = username.isEmpty ? nil : "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        return RemoteCatalog(title: name, subtitle: host, access: .webDAV(root: root, authorization: authorization),
                             root: .init(url: root, kind: .webDAV), website: nil)
    }

    private enum InvalidConnection: LocalizedError {
        case invalidUsername, requiresHTTPS
        var errorDescription: String? {
            switch self {
            case .invalidUsername: "用户名中不能包含冒号或控制字符。"
            case .requiresHTTPS: "请输入 HTTPS 地址。局域网匿名连接也支持 HTTP。"
            }
        }
    }
}

@MainActor
final class WebDAVConnections: ObservableObject {
    @Published private(set) var entries: [WebDAVConnection]

    private let defaults = UserDefaults.standard
    private let key = "remote.webdav.connections"
    private let service = "com.bilisave.pro.webdav"

    init() {
        entries = UserDefaults.standard.data(forKey: "remote.webdav.connections")
            .flatMap { try? JSONDecoder().decode([WebDAVConnection].self, from: $0) } ?? []
    }

    func password(for connection: WebDAVConnection) -> String {
        var query = credentialQuery(connection.id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func save(_ connection: WebDAVConnection, password: String) throws {
        let query = credentialQuery(connection.id)
        if connection.username.isEmpty {
            try removePassword(connection.id)
        } else {
            let data = Data(password.utf8)
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                item[kSecValueData as String] = data
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw StorageError.keychain }
        }
        if let index = entries.firstIndex(where: { $0.id == connection.id }) {
            entries[index] = connection
        } else {
            entries.append(connection)
        }
        persist()
    }

    func remove(_ connection: WebDAVConnection) throws {
        try removePassword(connection.id)
        entries.removeAll { $0.id == connection.id }
        persist()
    }

    private func removePassword(_ id: UUID) throws {
        let status = SecItemDelete(credentialQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorageError.keychain }
    }

    private func credentialQuery(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(entries), forKey: key)
    }

    private enum StorageError: LocalizedError {
        case keychain
        var errorDescription: String? { "暂时无法写入系统钥匙串。请解锁设备后重试。" }
    }
}

struct WebDAVConnectionsView: View {
    @ObservedObject var connections: WebDAVConnections
    @State private var editor: EditorTarget?
    @State private var browsing: WebDAVConnection?
    @State private var removing: WebDAVConnection?
    @State private var error: String?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        var connection: WebDAVConnection?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if connections.entries.isEmpty {
                    EmptyHint(title: "还没有连接", detail: "添加 NAS、坚果云或其他 WebDAV 地址，直接浏览目录和下载文件。",
                              systemImage: "externaldrive")
                }
                ForEach(connections.entries) { item in
                    HStack(spacing: 8) {
                        Button { browsing = item } label: {
                            HStack(spacing: 10) {
                                FlowIcon(symbol: "externaldrive", size: 36, emphasized: true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                                    Text(item.host).font(.caption).foregroundStyle(Theme.textSecondary)
                                }
                                .lineLimit(1)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textSecondary)
                            }
                            .frame(minHeight: 56)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("webdav-open:" + item.name)
                        Menu {
                            Button("编辑连接", systemImage: "pencil") { editor = EditorTarget(connection: item) }
                            Button("移除连接", systemImage: "trash", role: .destructive) { removing = item }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("管理 \(item.name)")
                    }
                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                }
                Button {
                    editor = EditorTarget()
                } label: {
                    Label("添加连接", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(FlowButtonStyle(primary: true))
                .accessibilityIdentifier("webdav-add")
                if let error {
                    Text(error).font(.footnote).foregroundStyle(Theme.danger)
                }
            }
            .frame(maxWidth: 600).padding(18)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.pageBackground)
        .navigationTitle("WebDAV")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editor) { target in
            WebDAVConnectionEditor(connections: connections, connection: target.connection)
        }
        .fullScreenCover(item: $browsing) { connection in
            RemoteFoldersView(catalog: connection.catalog(password: connections.password(for: connection)))
        }
        .confirmationDialog("移除此连接？", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { connection in
            Button("移除连接", role: .destructive) {
                do { try connections.remove(connection) }
                catch { self.error = error.localizedDescription }
                removing = nil
            }
        }
    }
}

private struct WebDAVConnectionEditor: View {
    let connections: WebDAVConnections
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var address: String
    @State private var username: String
    @State private var password: String
    @State private var testing = false
    @State private var result: String?
    @State private var succeeded = false
    @State private var testTask: Task<Void, Never>?

    init(connections: WebDAVConnections, connection: WebDAVConnection?) {
        self.connections = connections
        id = connection?.id ?? UUID()
        _name = State(initialValue: connection?.name ?? "")
        _address = State(initialValue: connection?.root.absoluteString ?? "")
        _username = State(initialValue: connection?.username ?? "")
        _password = State(initialValue: connection.map(connections.password) ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("名称（可选）", text: $name).accessibilityIdentifier("webdav-name")
                    TextField("https://nas.example.com/dav/", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("WebDAV 地址")
                        .accessibilityIdentifier("webdav-address")
                }
                .listRowBackground(Theme.card)
                Section("账号（可选）") {
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码或应用密码", text: $password)
                }
                .listRowBackground(Theme.card)
                Section {
                    Button(testing ? "正在连接…" : "测试连接") { test() }
                        .disabled(testing || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("webdav-test")
                    if let result {
                        Label(result, systemImage: succeeded ? "checkmark.circle" : "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(succeeded ? Theme.success : Theme.danger)
                    }
                }
                .listRowBackground(Theme.card)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.pageBackground)
            .navigationTitle("WebDAV 连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            try connections.save(readConnection(), password: password)
                            dismiss()
                        } catch { showError(error) }
                    }
                    .disabled(testing || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("webdav-save")
                }
            }
        }
        .onDisappear { testTask?.cancel() }
    }

    private func readConnection() throws -> WebDAVConnection {
        try WebDAVConnection.parse(id: id, name: name, address: address, username: username)
    }

    private func showError(_ error: Error) {
        succeeded = false
        result = error.localizedDescription
    }

    private func test() {
        do {
            let catalog = try readConnection().catalog(password: password)
            testing = true
            result = nil
            testTask = Task {
                defer { testing = false }
                do {
                    let items = try await catalog.contents(of: catalog.root)
                    if !Task.isCancelled {
                        succeeded = true
                        result = "连接成功 · \(items.count) 项"
                    }
                } catch {
                    if !Task.isCancelled { showError(error) }
                }
            }
        } catch { showError(error) }
    }
}
