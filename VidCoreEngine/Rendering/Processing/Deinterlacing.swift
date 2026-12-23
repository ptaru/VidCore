// Splits interlaced frames into field pictures for the render-time bwdif pass.

import CoreVideo

/// How a picture is rebuilt from fields and neighbours; a missing neighbour falls back to spatial.
/// Sendable: references decoded frames, which are immutable.
struct DeinterlaceField: @unchecked Sendable {
    /// Row parity of the field kept from the frame: 0 for the top field.
    let keptField: Int
    let topFieldFirst: Bool
    var previous: CVPixelBuffer?
    var next: CVPixelBuffer?
    /// Missing rows come unchanged from `previous`: a field match rebuilding telecined film.
    var weavesPrevious = false

    var isSpatialOnly: Bool { previous == nil || next == nil }

    /// Whether the kept field is the frame's first (rows from previous/current, else current/next).
    var keepsFirstField: Bool { (keptField == 0) == topFieldFirst }
}

enum DeinterlaceTreatment: Equatable {
    case progressive
    /// Woven with the previous frame's other field (inverse telecine).
    case fieldMatch(keptField: Int)
    /// Interpolated with bwdif.
    case deinterlace
}

struct DeinterlaceStatus: Sendable {
    var fieldOrder = VideoFieldOrder.progressive
    /// Whether treated interlaced, including progressive-flagged video that showed combing.
    var isInterlaced = false
    var softTelecine = false
    /// Whether a field match recently rebuilt telecined film frames.
    var hardTelecine = false
    /// Smoothed combing fraction over recent frames; frames without a measurement keep the last value.
    var combingAverage: Float?
}

/// Decides frame treatment and links pictures to neighbours; not thread-safe, the presenter
/// calls it under its state lock. Automatic mode weaves matching combed frames, deinterlaces
/// others, passes clean/soft-telecine frames; progressive flags need stronger combing.
struct DeinterlaceSequencer {
    var settings = VideoDeinterlaceSettings() {
        didSet { if settings != oldValue { resetStream() } }
    }
    private var last: VideoFrame?
    /// Frames since a repeat flag or combing needing bwdif; both saturate.
    private var framesSinceRepeat = Int.max
    private var framesSinceCombed = Int.max
    /// Frames since a field match rebuilt telecined film; saturates.
    private var framesSinceFieldMatch = Int.max
    /// Frames since progressive-flagged combing no field match explained; saturates.
    private var framesSinceUnflaggedCombing = Int.max
    private(set) var lastTreatment = DeinterlaceTreatment.progressive
    private(set) var status = DeinterlaceStatus()
    private var hasHistory = false

    /// How long repeat flags mark a stream as soft-telecined film.
    private static let telecineMemory = 30
    /// How long flagged interlaced video stays deinterlaced without visible combing.
    private static let combingHold = 60
    /// Frames a stream stays flagged after unflagged combing, preventing toggling.
    private static let unflaggedInterlaceMemory = 300

    /// Forgets the previous frame only; cadence knowledge carries over so seeks within a film stay film.
    mutating func reset() {
        last = nil
    }

    mutating func resetStream() {
        last = nil
        framesSinceRepeat = .max
        framesSinceCombed = .max
        framesSinceFieldMatch = .max
        framesSinceUnflaggedCombing = .max
        lastTreatment = .progressive
        status = DeinterlaceStatus()
        hasHistory = false
    }

    var producesFields: Bool { lastTreatment == .deinterlace && settings.picturesPerFrame == 2 }

    private static let combingSmoothing: Float = 0.1

    private var isSoftTelecine: Bool { framesSinceRepeat < Self.telecineMemory }

    /// Whether a clean weave counts as telecine: only after `combingHold` frames without
    /// unexplained combing. Playback and stills share it, so stepping matches playback.
    private var trustsFieldMatch: Bool { framesSinceCombed >= Self.combingHold }

    /// Whether fields from different film frames interleave (hard telecine); matches show 2 in 5 frames.
    private var isHardTelecine: Bool { framesSinceFieldMatch < Self.telecineMemory }

    /// Treated interlaced: flagged so, or recently showed combing behind progressive flags.
    private func isFlagged(_ frame: VideoFrame) -> Bool {
        frame.fieldOrder != .progressive || framesSinceUnflaggedCombing < Self.unflaggedInterlaceMemory
    }

    /// Decides how `frame` is shown, updating the cadence history.
    private mutating func treatment(for frame: VideoFrame, hasPrevious: Bool) -> DeinterlaceTreatment {
        framesSinceRepeat = frame.repeatsFirstField ? 0 : Self.advance(framesSinceRepeat)
        framesSinceCombed = Self.advance(framesSinceCombed)
        framesSinceUnflaggedCombing = Self.advance(framesSinceUnflaggedCombing)
        framesSinceFieldMatch = Self.advance(framesSinceFieldMatch)
        // Also true for unflagged interlacing, keeping diagnostics visible while it shows.
        let flagged = isFlagged(frame)
        let decision: DeinterlaceTreatment
        switch settings.mode {
        case .off:
            decision = .progressive
        case .forced:
            decision = .deinterlace
        case .automatic:
            if isSoftTelecine {
                decision = .progressive
            } else {
                if let combing = frame.combing {
                    if combing.isCombed(flagged: flagged) {
                        // A clean weave is also chance on interlaced video (fields all a field apart);
                        // trust it only after unexplained combing stops, or picture rate would flip.
                        let kept = hasPrevious ? combing.matchedField : nil
                        if let kept, trustsFieldMatch {
                            framesSinceFieldMatch = 0
                            decision = .fieldMatch(keptField: kept)
                        } else {
                            // Only combing a weave could have explained but did not counts as video;
                            // first frames and untrusted matches don't, or telecine never passes the hold.
                            if hasPrevious && kept == nil {
                                framesSinceCombed = 0
                                if frame.fieldOrder == .progressive { framesSinceUnflaggedCombing = 0 }
                            }
                            decision = .deinterlace
                        }
                    } else {
                        decision = flagged && framesSinceCombed < Self.combingHold
                            ? .deinterlace : .progressive
                    }
                } else {
                    decision = flagged ? .deinterlace : .progressive
                }
            }
        }
        var average = status.combingAverage
        if let current = frame.combing?.current {
            average = average.map { $0 + (current - $0) * Self.combingSmoothing } ?? current
        }
        status = DeinterlaceStatus(
            fieldOrder: frame.fieldOrder, isInterlaced: flagged,
            softTelecine: isSoftTelecine, hardTelecine: isHardTelecine,
            combingAverage: average)
        return decision
    }

    /// Pictures to queue for `frame`, in presentation order; `previous` is the neighbour
    /// frame whose queued pictures should take `frame` as their next (see ``link(_:previous:next:)``).
    mutating func pictures(
        for frame: VideoFrame, frameRate: Double
    ) -> (pictures: [VideoFrame], previous: CVPixelBuffer?) {
        let duration = Self.duration(of: frame, frameRate: frameRate)
        let neighbour = last.flatMap { last -> VideoFrame? in
            let gap = frame.presentationTime - last.presentationTime
            return gap > 0 && gap <= duration * 2.5 ? last : nil
        }
        // Every frame is history for the next, whatever its treatment.
        last = frame
        lastTreatment = treatment(for: frame, hasPrevious: neighbour != nil)
        hasHistory = true

        let topFirst = settings.topFieldFirst(for: frame)
        var picture = frame
        switch lastTreatment {
        case .progressive:
            picture.deinterlace = nil
            return ([picture], neighbour?.pixelBuffer)
        case .fieldMatch(let kept):
            picture.deinterlace = DeinterlaceField(
                keptField: kept, topFieldFirst: topFirst,
                previous: neighbour?.pixelBuffer, next: nil, weavesPrevious: true)
            return ([picture], neighbour?.pixelBuffer)
        case .deinterlace:
            let first = topFirst ? 0 : 1
            let fields = settings.picturesPerFrame == 2 ? [first, 1 - first] : [first]
            let pictures = fields.enumerated().map { index, kept in
                var picture = index == 0 ? frame : frame.retimed(by: duration / 2)
                picture.deinterlace = DeinterlaceField(
                    keptField: kept, topFieldFirst: topFirst,
                    previous: neighbour?.pixelBuffer, next: nil
                )
                return picture
            }
            return (pictures, neighbour?.pixelBuffer)
        }
    }

    /// One PiP picture (compositor has no temporal neighbours); cadence history decides as
    /// in playback so mixed streams keep one treatment, and deinterlacing is spatial.
    mutating func spatialPicture(for frame: VideoFrame, frameRate: Double) -> VideoFrame {
        let first = pictures(for: frame, frameRate: frameRate).pictures.first ?? frame
        var picture = frame
        switch lastTreatment {
        case .progressive: picture.deinterlace = nil
        case .fieldMatch: picture.deinterlace = first.deinterlace
        case .deinterlace: picture.deinterlace = Self.spatialField(for: frame, settings: settings)
        }
        return picture
    }

    /// One picture for stills/steps/reverse without touching cadence history: measured frames
    /// decide from their combing (weaving `previous` if it completes it); unmeasured follow last.
    func still(_ frame: VideoFrame, previous: CVPixelBuffer? = nil) -> VideoFrame {
        guard settings.mode == .automatic else { return Self.still(frame, settings: settings) }
        if let combing = frame.combing {
            var picture = frame
            let flagged = isFlagged(frame)
            if isSoftTelecine {
                picture.deinterlace = nil
            } else if !combing.isCombed(flagged: flagged) {
                // As in playback: a clean frame shortly after combing keeps deinterlacing so stepping matches.
                picture.deinterlace = flagged && framesSinceCombed < Self.combingHold
                    ? Self.spatialField(for: frame, settings: settings) : nil
            } else if let previous, trustsFieldMatch, let kept = combing.matchedField {
                picture.deinterlace = DeinterlaceField(
                    keptField: kept, topFieldFirst: settings.topFieldFirst(for: frame),
                    previous: previous, next: nil, weavesPrevious: true)
            } else {
                picture.deinterlace = Self.spatialField(for: frame, settings: settings)
            }
            return picture
        }
        guard hasHistory else { return Self.still(frame, settings: settings) }
        var picture = frame
        picture.deinterlace = lastTreatment == .deinterlace
            ? Self.spatialField(for: frame, settings: settings) : nil
        return picture
    }

    /// One picture needing no neighbours, from flags alone, for thumbnails and other outsiders.
    static func still(_ frame: VideoFrame, settings: VideoDeinterlaceSettings) -> VideoFrame {
        var picture = frame
        let combed = frame.combing.map { $0.isCombed(flagged: frame.fieldOrder != .progressive) }
        let applies = settings.mode == .automatic
            ? combed ?? (settings.applies(to: frame) && !frame.repeatsFirstField)
            : settings.applies(to: frame)
        picture.deinterlace = applies ? spatialField(for: frame, settings: settings) : nil
        return picture
    }

    private static func spatialField(for frame: VideoFrame, settings: VideoDeinterlaceSettings) -> DeinterlaceField {
        let topFirst = settings.topFieldFirst(for: frame)
        return DeinterlaceField(keptField: topFirst ? 0 : 1, topFieldFirst: topFirst, previous: nil, next: nil)
    }

    private static func advance(_ count: Int) -> Int {
        count == .max ? .max : count + 1
    }
    static func link(_ pictures: inout [VideoFrame], previous: CVPixelBuffer, next: CVPixelBuffer) {
        for index in pictures.indices where pictures[index].pixelBuffer === previous {
            pictures[index].deinterlace?.next = next
        }
    }

    static func link(_ picture: inout VideoFrame?, previous: CVPixelBuffer, next: CVPixelBuffer) {
        guard picture?.pixelBuffer === previous else { return }
        picture?.deinterlace?.next = next
    }

    private static func duration(of frame: VideoFrame, frameRate: Double) -> Double {
        if frame.sourceDuration > 0, frame.sourceDuration.isFinite { return frame.sourceDuration }
        return frameRate > 0 && frameRate.isFinite ? 1 / frameRate : 1.0 / 25
    }
}
