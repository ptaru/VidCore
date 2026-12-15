import Foundation

/// Quick Look preview options shared between the app and preview extension via the App Group.
public enum PreviewPreferences {
    public static let appGroup = "group.uk.tarun.vidcore"

    /// When false the preview extension skips the video remux and returns the information card.
    public static let videoPreviewsKey = "quickLookVideoPreviews"

    public static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    public static var videoPreviewsEnabled: Bool {
        defaults?.object(forKey: videoPreviewsKey) as? Bool ?? true
    }
}
