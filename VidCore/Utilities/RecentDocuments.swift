import AppKit
import Observation

/// Bridges AppKit's recent documents to SwiftUI without a separate list.
@Observable
@MainActor
final class RecentDocuments {
    static let shared = RecentDocuments()

    private init() {}

    var urls: [URL] {
        access(keyPath: \.urls)
        return NSDocumentController.shared.recentDocumentURLs
    }

    func noteOpened(_ url: URL) {
        withMutation(keyPath: \.urls) {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        }
    }

    func clear() {
        withMutation(keyPath: \.urls) {
            NSDocumentController.shared.clearRecentDocuments(nil)
        }
    }
}
