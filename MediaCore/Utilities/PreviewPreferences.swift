import Foundation

/// Quick Look preview options shared via the App Group.
public enum PreviewPreferences {
    public static let appGroup = "group.uk.tarun.vidcore"

    /// When false, preview returns the information card instead of a video remux.
    public static let videoPreviewsKey = "quickLookVideoPreviews"

    public static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    public static var videoPreviewsEnabled: Bool {
        defaults?.object(forKey: videoPreviewsKey) as? Bool ?? true
    }
}
