import Foundation

struct DropboxShareLink {
    let downloadURL: URL
    let suggestedName: String
    let isFolder: Bool

    init?(_ url: URL) {
        guard var address = URLComponents(url: url, resolvingAgainstBaseURL: false),
              address.scheme?.lowercased() == "https",
              ["dropbox.com", "www.dropbox.com"].contains(address.host?.lowercased() ?? ""),
              address.port == nil || address.port == 443,
              address.user == nil, address.password == nil,
              let parts = RemoteAccess.pathComponents(url) else { return nil }

        let name: String
        if (parts.count == 3 && parts[0] == "s") || (parts.count == 4 && parts.prefix(2).elementsEqual(["scl", "fi"])) {
            isFolder = false
            name = parts[parts.count - 1]
        } else if (parts.count == 3 && parts[0] == "sh") || (parts.count == 4 && parts.prefix(2).elementsEqual(["scl", "fo"])) {
            isFolder = true
            name = "Dropbox 文件夹.zip"
        } else {
            return nil
        }
        var items = (address.percentEncodedQueryItems ?? []).filter { !["dl", "raw"].contains($0.name.lowercased()) }
        items.append(URLQueryItem(name: "dl", value: "1"))
        address.percentEncodedQueryItems = items
        address.fragment = nil
        guard let download = address.url else { return nil }
        downloadURL = download
        suggestedName = name
    }
}
