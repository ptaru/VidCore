import CoreGraphics
import Foundation

public enum SubtitleContent: Sendable, Equatable {
    /// Plain text or marked up text (e.g. ASS/SSA, SRT).
    case text(String)
    /// Bitmap images for image-based subtitles (e.g. PGS, VobSub).
    case bitmaps([SubtitleBitmap])
    /// Single full-frame image (e.g. rendered ASS).
    case image(ImageBox)
}

/// CGImage wrapper for Equatable/Sendable. Sendable: CGImage is immutable.
public struct ImageBox: @unchecked Sendable, Equatable {
    public let image: CGImage

    public init(_ image: CGImage) {
        self.image = image
    }

    public static func == (lhs: ImageBox, rhs: ImageBox) -> Bool {
        return lhs.image === rhs.image
    }
}

public struct SubtitleBitmap: Sendable, Equatable {
    /// Raw RGBA pixel data.
    public let data: Data
    public let width: Int
    public let height: Int
    /// Normalized frame (x, y, width, height) relative to video size (0.0-1.0).
    public let rect: CGRect

    public init(data: Data, width: Int, height: Int, rect: CGRect) {
        self.data = data
        self.width = width
        self.height = height
        self.rect = rect
    }
}

public struct SubtitleFrame: Sendable, Equatable {
    public let content: SubtitleContent
    public let isASS: Bool
    /// Start time in seconds.
    public let startTime: Double
    /// End time in seconds, or nil if valid until the next event.
    public let endTime: Double?
    let streamIndex: Int?
    public var duration: Double? {
        if let end = endTime {
            return end - startTime
        }
        return nil
    }

    public init(
        content: SubtitleContent, isASS: Bool = false, startTime: Double, endTime: Double? = nil
    ) {
        self.init(content: content, isASS: isASS, startTime: startTime, endTime: endTime, streamIndex: nil)
    }

    init(
        content: SubtitleContent, isASS: Bool = false, startTime: Double, endTime: Double?,
        streamIndex: Int?
    ) {
        self.streamIndex = streamIndex
        self.content = content
        self.isASS = isASS
        self.startTime = startTime
        self.endTime = endTime
    }
}
