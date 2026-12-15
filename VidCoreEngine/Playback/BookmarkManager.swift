import Foundation
import os

/// Sendable: only immutable, thread-safe references (UserDefaults, Logger).
public final class BookmarkManager: Sendable {
    public static let shared = BookmarkManager()
    private var defaults: UserDefaults { .standard }
    private let logger = Logger(subsystem: "uk.tarun.vidcore", category: "BookmarkManager")

    private init() {}

    #if os(iOS)
    private let creation: URL.BookmarkCreationOptions = .minimalBookmark
    private let resolution: URL.BookmarkResolutionOptions = []
    #else
    private let creation: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
    private let resolution: URL.BookmarkResolutionOptions = .withSecurityScope
    #endif

    public func saveBookmark(for url: URL) {
        do {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let bookmarkData = try url.bookmarkData(
                options: creation,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            defaults.set(bookmarkData, forKey: url.path)
            logger.info("Saved bookmark for: \(url.lastPathComponent)")
        } catch {
            logger.error(
                "Failed to save bookmark for \(url.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }

    public func resolveBookmark(for url: URL, logMissing: Bool = true) -> URL? {
        guard let bookmarkData = defaults.data(forKey: url.path) else {
            if logMissing { logger.warning("No bookmark found for: \(url.lastPathComponent)") }
            return nil
        }

        var isStale = false
        do {
            let resolvedURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: resolution,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            if isStale {
                logger.info("Bookmark is stale for: \(url.lastPathComponent), attempting to renew")
                saveBookmark(for: resolvedURL)
            }

            logger.info("Resolved bookmark for: \(resolvedURL.lastPathComponent)")
            return resolvedURL
        } catch {
            logger.error(
                "Failed to resolve bookmark for \(url.lastPathComponent): \(error.localizedDescription)"
            )
            return nil
        }
    }
}
