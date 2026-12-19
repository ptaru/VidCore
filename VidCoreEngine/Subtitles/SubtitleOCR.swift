import CoreGraphics
import Foundation
import Vision

/// Recognition accuracy for on-device Vision OCR of bitmap subtitles.
public enum SubtitleOCRAccuracy: String, CaseIterable, Sendable {
    case fast
    case accurate

    /// `UserDefaults` key shared with the app settings; defaults to `fast`.
    public static let preferenceKey = "subtitleOCRRecognitionAccuracy"

    /// The stored preference, or `fast` when it is unset or unrecognised.
    public static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .fast
    }
}

public enum SubtitleOCRReadCost: Sendable, Equatable {
    case fast
    case slowScan(reason: String)
}

public struct SubtitleOCRProgress: Sendable, Equatable {
    public let completed: Int
    public let total: Int
    public let cues: [SubtitleSearchCue]
    public let isFinished: Bool

    public init(completed: Int, total: Int, cues: [SubtitleSearchCue], isFinished: Bool) {
        self.completed = completed
        self.total = total
        self.cues = cues
        self.isFinished = isFinished
    }
}

/// On-device Vision OCR for PGS and VobSub bitmap subtitle frames.
public enum SubtitleOCR {
    private static let canvasPadding = 12
    private static let bitmapSpacing = 12
    private static let batchSize = 20

    /// Drops empty frames and merges consecutive frames with identical bitmap pixel buffers.
    public static func deduplicatedBitmapFrames(_ frames: [SubtitleFrame]) -> [SubtitleFrame] {
        let nonEmpty = frames.compactMap { frame -> (frame: SubtitleFrame, bitmaps: [SubtitleBitmap])? in
            guard case .bitmaps(let bitmaps) = frame.content else { return nil }
            let valid = bitmaps.filter { $0.width > 0 && $0.height > 0 && $0.data.count >= $0.width * $0.height * 4 }
            guard !valid.isEmpty else { return nil }
            return (frame, valid)
        }
        .sorted { $0.frame.startTime < $1.frame.startTime }

        var result: [SubtitleFrame] = []
        result.reserveCapacity(nonEmpty.count)
        var lastBitmaps: [SubtitleBitmap]?
        for entry in nonEmpty {
            if let prev = lastBitmaps, prev == entry.bitmaps, let last = result.last {
                let mergedEnd: Double? = switch (last.endTime, entry.frame.endTime) {
                case (let a?, let b?): max(a, b)
                case (let a?, nil): a
                case (nil, let b?): b
                case (nil, nil): nil
                }
                result[result.count - 1] = SubtitleFrame(
                    content: last.content,
                    isASS: last.isASS,
                    startTime: last.startTime,
                    endTime: mergedEnd
                )
            } else {
                result.append(SubtitleFrame(
                    content: .bitmaps(entry.bitmaps),
                    isASS: entry.frame.isASS,
                    startTime: entry.frame.startTime,
                    endTime: entry.frame.endTime
                ))
                lastBitmaps = entry.bitmaps
            }
        }
        return result
    }

    /// Composites one or more RGBA subtitle bitmaps onto an opaque black canvas with padding for Vision.
    public static func makeOCRImage(from bitmaps: [SubtitleBitmap]) -> CGImage? {
        let valid = bitmaps
            .filter { $0.width > 0 && $0.height > 0 && $0.data.count >= $0.width * $0.height * 4 }
            .sorted { $0.rect.minY < $1.rect.minY }
        guard !valid.isEmpty else { return nil }

        let maxWidth = valid.map(\.width).max() ?? 0
        let totalHeight = valid.reduce(0) { $0 + $1.height } + max(0, valid.count - 1) * bitmapSpacing
        let canvasWidth = maxWidth + canvasPadding * 2
        let canvasHeight = totalHeight + canvasPadding * 2

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: canvasWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

        // CGContext origin is bottom-left; draw sorted bitmaps from top to bottom.
        var topCursor = canvasHeight - canvasPadding
        for bitmap in valid {
            let byteCount = bitmap.width * bitmap.height * 4
            let prefix = bitmap.data.prefix(byteCount)
            guard let provider = CGDataProvider(data: prefix as CFData),
                  let image = CGImage(
                      width: bitmap.width,
                      height: bitmap.height,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: bitmap.width * 4,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else { continue }
            let drawY = topCursor - bitmap.height
            let drawX = canvasPadding + (maxWidth - bitmap.width) / 2
            context.draw(image, in: CGRect(x: drawX, y: drawY, width: bitmap.width, height: bitmap.height))
            topCursor = drawY - bitmapSpacing
        }
        return context.makeImage()
    }

    public static func recognize(
        bitmaps: [SubtitleBitmap],
        language: String?,
        accuracy: SubtitleOCRAccuracy = .current
    ) throws -> String? {
        guard let image = makeOCRImage(from: bitmaps) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accuracy == .accurate ? .accurate : .fast
        request.usesLanguageCorrection = true
        if let code = language.flatMap(MediaMetadataProbe.languageCode) {
            request.recognitionLanguages = [code]
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        let lines = (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    /// Streams progressive OCR results over `frames` using bounded background concurrency.
    public static func recognizeStream(
        frames: [SubtitleFrame],
        language: String?,
        accuracy: SubtitleOCRAccuracy = .current
    ) -> AsyncThrowingStream<SubtitleOCRProgress, Error> {
        let deduped = deduplicatedBitmapFrames(frames)
        return AsyncThrowingStream { continuation in
            let task = Task {
                await runRecognitionStream(
                    deduped: deduped, language: language, accuracy: accuracy, continuation: continuation)
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    @concurrent
    private static func runRecognitionStream(
        deduped: [SubtitleFrame],
        language: String?,
        accuracy: SubtitleOCRAccuracy,
        continuation: AsyncThrowingStream<SubtitleOCRProgress, Error>.Continuation
    ) async {
        do {
            let total = deduped.count
            guard total > 0 else {
                continuation.yield(SubtitleOCRProgress(completed: 0, total: 0, cues: [], isFinished: true))
                continuation.finish()
                return
            }

            let maxConcurrent = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
            var recognizedByIndex: [Int: (startTime: Double, endTime: Double?, text: String)] = [:]
            var completed = 0
            var nextToLaunch = 0

            try await withThrowingTaskGroup(of: (Int, Double, Double?, String?).self) { group in
                func enqueueNext() {
                    guard nextToLaunch < total else { return }
                    let idx = nextToLaunch
                    nextToLaunch += 1
                    let frame = deduped[idx]
                    let bitmaps: [SubtitleBitmap] = if case .bitmaps(let b) = frame.content { b } else { [] }
                    group.addTask {
                        try Task.checkCancellation()
                        let text = try recognize(bitmaps: bitmaps, language: language, accuracy: accuracy)
                        return (idx, frame.startTime, frame.endTime, text)
                    }
                }

                for _ in 0..<min(maxConcurrent, total) {
                    enqueueNext()
                }

                while let (idx, startTime, endTime, text) = try await group.next() {
                    try Task.checkCancellation()
                    completed += 1
                    if let text, !text.isEmpty {
                        recognizedByIndex[idx] = (startTime, endTime, text)
                    }
                    enqueueNext()
                    if completed % batchSize == 0 && completed < total {
                        let cues = buildCues(from: recognizedByIndex)
                        continuation.yield(SubtitleOCRProgress(
                            completed: completed, total: total, cues: cues, isFinished: false
                        ))
                    }
                }
            }

            try Task.checkCancellation()
            let finalCues = buildCues(from: recognizedByIndex)
            continuation.yield(SubtitleOCRProgress(
                completed: total, total: total, cues: finalCues, isFinished: true
            ))
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: CancellationError())
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private static func buildCues(
        from map: [Int: (startTime: Double, endTime: Double?, text: String)]
    ) -> [SubtitleSearchCue] {
        let sorted = map.keys.sorted().compactMap { map[$0] }
        var cues: [SubtitleSearchCue] = []
        cues.reserveCapacity(sorted.count)
        for item in sorted {
            cues.append(SubtitleSearchCue(
                id: cues.count,
                startTime: max(0, item.startTime),
                endTime: item.endTime,
                text: item.text
            ))
        }
        return cues
    }
}
