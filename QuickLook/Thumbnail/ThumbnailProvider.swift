import ImageIO
import QuickLookThumbnailing
import VidCoreEngine

final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, (any Error)?) -> Void
    ) {
        let url = request.fileURL
        if url.pathExtension.lowercased() == "vidcoreqlprobe" {
            let reply = QLThumbnailReply(contextSize: CGSize(width: 4, height: 4)) { context in
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
                return true
            }
            handler(reply, nil)
            return
        }
        let maximumSize = request.maximumSize
        let scale = request.scale
        // Quick Look's reply handler may be called from any thread.
        nonisolated(unsafe) let handler = handler

        Task {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let reply = try await Self.makeThumbnail(url: url, maximumSize: maximumSize, scale: scale)
                handler(reply, nil)
            } catch {
                handler(nil, error)
            }
        }
    }

    private static func makeThumbnail(url: URL, maximumSize: CGSize, scale: CGFloat) async throws -> QLThumbnailReply {
        let pixelSize = CGSize(width: maximumSize.width * scale, height: maximumSize.height * scale)
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
           let menu = await menuThumbnail(folder: url, pixelSize: pixelSize)
        {
            return reply(for: menu, maximumSize: maximumSize)
        }

        let decoder = try MediaDecoder(url: url)
        defer { decoder.close() }

        if let cover = await decoder.extractCoverImage(),
            let source = CGImageSourceCreateWithData(cover as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(maximumSize.width, maximumSize.height) * scale,
            ] as CFDictionary)
        {
            return reply(for: image, maximumSize: maximumSize)
        }

        let info = decoder.videoInfo
        guard info.width > 0, info.height > 0, let renderer = RenderingEngine() else {
            throw CocoaError(.fileReadUnknown)
        }
        let sampleTime = info.duration.isFinite ? min(max(0, info.duration * 0.1), 30) : 0
        for time in [sampleTime, 0] {
            try Task.checkCancellation()
            guard let frame = try? await decoder.seek(to: time, preview: true),
                let capture = renderer.captureScreenshot(
                    frame, geometry: info.displayGeometry, hints: VideoColorHints(info),
                    isHDR: false, colorSpace: nil, maximumSize: pixelSize
                )
            else { continue }
            return reply(for: capture.image, maximumSize: maximumSize)
        }

        throw CocoaError(.fileReadCorruptFile)
    }

    /// A Blu-ray's top menu (menu playlist picture with button graphics over it); nil when
    /// there is no HDMV menu or it doesn't appear in time, so the caller uses the main title.
    private static func menuThumbnail(folder: URL, pixelSize: CGSize) async -> CGImage? {
        guard let menu = menuStill(folder: folder),
              let decoder = try? MediaDecoder(url: folder, videoStreamIndex: -1, playlistID: menu.playlist)
        else { return nil }
        defer { decoder.close() }
        let info = decoder.videoInfo
        guard info.width > 0, info.height > 0, let renderer = RenderingEngine(),
              let frame = try? await decoder.seek(to: menu.time, preview: true),
              let capture = renderer.captureScreenshot(
                  frame, geometry: info.displayGeometry, hints: VideoColorHints(info),
                  isHDR: false, colorSpace: nil, maximumSize: pixelSize
              ),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: capture.image.width, height: capture.image.height, bitsPerComponent: 8,
                  bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: capture.image.width, height: capture.image.height)
        context.interpolationQuality = .high
        context.draw(capture.image, in: bounds)
        context.draw(menu.overlay, in: bounds)
        return context.makeImage()
    }

    /// Simulates HDMV navigation without decoding until the top menu's buttons show for a second
    /// (skipping first-play warnings where allowed); bounded in steps and wall time.
    private static func menuStill(folder: URL) -> (playlist: String, time: Double, overlay: CGImage)? {
        guard let navigation = try? HDMVNavigation(folder: folder) else { return nil }
        navigation.send(.topMenu)
        let deadline = ContinuousClock.now + .seconds(3)
        var playlistRevision = -1
        var seekRevision = navigation.seekRevision
        var time = 0.0
        var shownAt: Double?
        for _ in 0..<480 where ContinuousClock.now < deadline {
            navigation.advance(toTime: time)
            if navigation.failure != nil { return nil }
            if navigation.playlistRevision != playlistRevision {
                playlistRevision = navigation.playlistRevision
                time = 0
                shownAt = nil
                continue
            }
            if navigation.seekRevision != seekRevision {
                seekRevision = navigation.seekRevision
                time = navigation.seekTime
            }
            shownAt = navigation.overlay == nil ? nil : shownAt ?? time
            if let shownAt, time >= shownAt + 1, let playlist = navigation.playlistID,
               let overlay = navigation.overlay
            {
                return (playlist, time, overlay)
            }
            time += 0.25
        }
        return nil
    }

    private static func reply(for image: CGImage, maximumSize: CGSize) -> QLThumbnailReply {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let scale = min(maximumSize.width / width, maximumSize.height / height)
        let size = CGSize(width: width * scale, height: height * scale)
        return QLThumbnailReply(contextSize: size) { context in
            // Quick Look can supply a Retina bitmap with pixel-based drawing coordinates.
            let bitmapBounds = CGRect(x: 0, y: 0, width: context.width, height: context.height)
            let drawingBounds = context.convertToUserSpace(bitmapBounds)
            context.interpolationQuality = .high
            context.draw(image, in: drawingBounds)
            return true
        }
    }
}
