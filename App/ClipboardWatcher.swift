import Foundation
import Combine
import UIKit

/// The default path only detects URL patterns. Clipboard contents are read by a system
/// PasteButton or when the user turns on automatic reading in Settings.
@MainActor
final class ClipboardWatcher: ObservableObject {
    struct Draft {
        let id = UUID()
        let text: String
        let batch: ImportBatch
    }

    @Published private(set) var hasClipboardCandidate = false
    @Published private(set) var draft: Draft?

    private let detector: LinkDetector
    private var lastChangeCount: Int?

    init(detector: LinkDetector = LinkDetector()) {
        self.detector = detector
    }

    func checkOnForeground(allowRead: Bool) {
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        draft = nil

        if allowRead {
            guard let text = pasteboard.string, !text.isEmpty else {
                hasClipboardCandidate = false
                return
            }
            let batch = ImportBatch.identify(text, detector: detector)
            hasClipboardCandidate = batch.count > 0
            if hasClipboardCandidate { draft = Draft(text: text, batch: batch) }
        } else {
            Task {
                let hasURL = await Self.mayContainURL()
                if UIPasteboard.general.changeCount == count { hasClipboardCandidate = hasURL }
            }
        }
    }

    private static func mayContainURL() async -> Bool {
        if UIPasteboard.general.hasURLs { return true }
        return await withCheckedContinuation { continuation in
            UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
                continuation.resume(returning: (try? result.get().contains(.probableWebURL)) ?? false)
            }
        }
    }

    func acceptPastedText(_ text: String) -> ImportBatch {
        draft = nil
        hasClipboardCandidate = false
        return ImportBatch.identify(text, detector: detector)
    }

    func takeDraft() -> Draft? {
        let value = draft
        draft = nil
        hasClipboardCandidate = false
        return value
    }
}
