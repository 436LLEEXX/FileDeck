import Foundation
import WebKit

@MainActor
final class BrowserAttachment: NSObject, Identifiable, WKDownloadDelegate {
    let id = UUID()
    private let download: WKDownload
    // Keep the web session alive while the transfer is visible in the queue.
    private let origin: WKWebView?
    private var decision: ((URL?) -> Void)?
    private var observation: NSKeyValueObservation?
    private var progressHandler: ((Int64, Int64) -> Void)?
    private var didComplete: ((Result<Void, Error>) -> Void)?
    private var didOffer: ((BrowserAttachment) -> Void)?
    private var didAbort: (() -> Void)?

    private(set) var name = "文件"
    private(set) var url: URL?
    private(set) var size: Int64 = 0
    private(set) var isPageMP4 = false

    init(download: WKDownload, didOffer: @escaping (BrowserAttachment) -> Void, didAbort: @escaping () -> Void) {
        self.download = download
        origin = download.webView
        self.didOffer = didOffer
        self.didAbort = didAbort
        super.init()
        download.delegate = self
    }

    func save(to file: URL, progress: @escaping (Int64, Int64) -> Void,
              completion: @escaping (Result<Void, Error>) -> Void) {
        guard let decision else { completion(.failure(URLError(.cancelled))); return }
        self.decision = nil
        didOffer = nil
        didAbort = nil
        progressHandler = progress
        didComplete = completion
        observation = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] progress, _ in
            let completed = progress.completedUnitCount
            let total = progress.totalUnitCount
            Task { @MainActor [weak self] in self?.progressHandler?(completed, total) }
        }
        decision(file)
    }

    func cancel() {
        observation?.invalidate()
        observation = nil
        didOffer = nil
        didAbort = nil
        if let decision {
            self.decision = nil
            decision(nil)
        } else {
            download.cancel { [weak self] _ in self?.complete(.failure(CancellationError())) }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let address = response.url ?? download.originalRequest?.url,
              ["https", "http", "blob", "data"].contains(address.scheme?.lowercased() ?? ""),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else {
            completionHandler(nil)
            abort()
            return
        }
        url = ["http", "https"].contains(address.scheme?.lowercased() ?? "") ? address : origin?.url
        isPageMP4 = address.scheme?.lowercased() == "blob" && response.mimeType?.lowercased() == "video/mp4"
        name = suggestedFilename.isEmpty ? "下载文件" : suggestedFilename
        size = max(0, response.expectedContentLength)
        decision = completionHandler
        didOffer?(self)
    }

    func downloadDidFinish(_ download: WKDownload) { complete(.success(())) }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if didComplete != nil { complete(.failure(error)) } else { abort() }
    }

    private func abort() {
        let callback = didAbort
        decision = nil
        didOffer = nil
        didAbort = nil
        callback?()
    }

    private func complete(_ result: Result<Void, Error>) {
        observation?.invalidate()
        observation = nil
        let callback = didComplete
        didComplete = nil
        progressHandler = nil
        callback?(result)
    }
}
