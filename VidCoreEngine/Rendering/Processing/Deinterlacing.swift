// Splits interlaced frames into field pictures for the render-time bwdif pass.

import CoreVideo

/// How one output picture is rebuilt from a frame's fields and neighbouring frames;
/// bwdif falls back to spatial interpolation if either neighbour is missing (seek, reverse).
/// Sendable: references decoded frames, which are immutable.
struct DeinterlaceField: @unchecked Sendable {
    /// Row parity of the field kept from the frame: 0 for the top field.
    let keptField: Int
    let topFieldFirst: Bool
    var previous: CVPixelBuffer?
    var next: CVPixelBuffer?
    /// The other rows come unchanged from `previous`: a field match that rebuilds a
    /// telecined film frame, instead of interpolation.
    var weavesPrevious = false

    var isSpatialOnly: Bool { previous == nil || next == nil }

    /// Whether the kept field is the frame's first. Its missing rows then come from
    /// the previous and current frames' other field, otherwise from the current and
    /// next frames' kept field.
    var keepsFirstField: Bool { (keptField == 0) == topFieldFirst }
}

/// What automatic deinterlacing does with a frame.
enum DeinterlaceTreatment: Equatable {
    case progressive
    /// Woven with the previous frame's other field (inverse telecine).
    case fieldMatch(keptField: Int)
    /// Interpolated with bwdif.
    case deinterlace
}

/// What the deinterlacer last decided about a frame, for diagnostics.
struct DeinterlaceStatus: Sendable {
    var fieldOrder = VideoFieldOrder.progressive
    /// Whether the stream is treated as interlaced, including video behind
    /// progressive flags that showed combing.
    var isInterlaced = false
    var softTelecine = false
    /// Whether a field match recently rebuilt telecined film frames.
    var hardTelecine = false
    /// Combed fraction smoothed over recent measured frames, so the readout does
    /// not jump at frame rate. Frames without a measurement keep the last value.
    var combingAverage: Float?
}

/// Decides how each decoded frame is shown and links each queued picture to its neighbours.
/// Not thread-safe; the presenter calls it under its state lock. Automatic mode: combed
/// frames whose fields match the previous frame are woven, other combed frames deinterlaced,
/// clean frames shown as-is. Progressive flags need stronger combing; interlace flags hold
/// deinterlacing through still moments and decide alone when unmeasured. Soft-telecined film
/// is shown as decoded (its frames are progressive, so combing is picture detail).
struct DeinterlaceSequencer {
    var settings = VideoDeinterlaceSettings() {
        didSet { if settings != oldValue { resetStream() } }
    }
    private var last: VideoFrame?
    /// Frames since one flagged to repeat a field, or since combing that needed
    /// bwdif. Both saturate.
    private var framesSinceRepeat = Int.max
    private var framesSinceCombed = Int.max
    /// Frames since a field match rebuilt a telecined film frame. Saturates.
    private var framesSinceFieldMatch = Int.max
    /// Frames since one flagged progressive showed combing that field matching could
    /// not explain: interlaced video behind wrong flags. Saturates.
    private var framesSinceUnflaggedCombing = Int.max
    private(set) var lastTreatment = DeinterlaceTreatment.progressive
    private(set) var status = DeinterlaceStatus()
    private var hasHistory = false

    /// How long repeat flags mark a stream as soft-telecined film.
    private static let telecineMemory = 30
    /// How long flagged interlaced video stays deinterlaced without visible combing.
    private static let combingHold = 60
    /// How long a stream that showed interlacing behind progressive flags is treated
    /// as flagged, so slight motion does not toggle deinterlacing on and off.
    private static let unflaggedInterlaceMemory = 300

    /// Forgets the previous frame, so the next one starts a new sequence. Cadence
    /// knowledge carries over, so a seek within a film stays a film.
    mutating func reset() {
        last = nil
    }

    /// Forgets everything, for a new stream or new settings.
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

    /// Weight of each new combing measurement in the diagnostic average.
    private static let combingSmoothing: Float = 0.1

    private var isSoftTelecine: Bool { framesSinceRepeat < Self.telecineMemory }

    /// Whether a clean weave with the previous frame is taken as telecine rather than
    /// chance: only once the stream has gone `combingHold` frames without combing that no
    /// weave explained. Playback and stills share it, so stepping reconstructs as playback.
    private var trustsFieldMatch: Bool { framesSinceCombed >= Self.combingHold }

    /// Whether the stream is interleaving fields from different film frames, as
    /// hard-telecined material does. A match shows on two frames in every five, so
    /// the stream stays classified between them.
    private var isHardTelecine: Bool { framesSinceFieldMatch < Self.telecineMemory }

    /// Whether `frame` is treated as interlaced: flagged so, or in a stream that has
    /// recently shown interlacing despite its flags.
    private func isFlagged(_ frame: VideoFrame) -> Bool {
        frame.fieldOrder != .progressive || framesSinceUnflaggedCombing < Self.unflaggedInterlaceMemory
    }

    /// Decides how `frame` is shown, updating the cadence history.
    private mutating func treatment(for frame: VideoFrame, hasPrevious: Bool) -> DeinterlaceTreatment {
        framesSinceRepeat = frame.repeatsFirstField ? 0 : Self.advance(framesSinceRepeat)
        framesSinceCombed = Self.advance(framesSinceCombed)
        framesSinceUnflaggedCombing = Self.advance(framesSinceUnflaggedCombing)
        framesSinceFieldMatch = Self.advance(framesSinceFieldMatch)
        // Also true for interlaced video behind progressive flags, which keeps the
        // diagnostics visible while the stream shows interlacing.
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
                        // A clean weave is also chance on interlaced video, whose fields are all
                        // a field apart; only trust it once the stream has stopped showing
                        // combing no weave explains, or the picture rate would flip to field rate.
                        let kept = hasPrevious ? combing.matchedField : nil
                        if let kept, trustsFieldMatch {
                            framesSinceFieldMatch = 0
                            decision = .fieldMatch(keptField: kept)
                        } else {
                            // Only combing a weave could have explained but did not is evidence
                            // of video; the first frame or an untrusted match is not, or telecine
                            // would never get past the hold.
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

    /// The pictures to queue for `frame`, in presentation order. When the previous
    /// frame is its neighbour, `previous` names it: its queued pictures should take
    /// `frame` as their next frame (see ``link(_:previous:next:)``).
    mutating func pictures(
        for frame: VideoFrame, frameRate: Double
    ) -> (pictures: [VideoFrame], previous: CVPixelBuffer?) {
        let duration = Self.duration(of: frame, frameRate: frameRate)
        let neighbour = last.flatMap { last -> VideoFrame? in
            let gap = frame.presentationTime - last.presentationTime
            return gap > 0 && gap <= duration * 2.5 ? last : nil
        }
        // Every frame is history for the next, whatever is done with it.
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

    /// One picture of `frame` for Picture in Picture, whose compositor has no temporal
    /// neighbours: the cadence history decides as in playback, so a mixed stream keeps one
    /// treatment across frames instead of following each frame's flags. Deinterlacing is spatial.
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

    /// A single picture of `frame` for stills, steps and reverse playback, leaving cadence
    /// history alone. Measured frames decide from their own combing (field-matched with
    /// `previous` when it completes the frame); unmeasured ones follow the last treatment.
    func still(_ frame: VideoFrame, previous: CVPixelBuffer? = nil) -> VideoFrame {
        guard settings.mode == .automatic else { return Self.still(frame, settings: settings) }
        if let combing = frame.combing {
            var picture = frame
            let flagged = isFlagged(frame)
            if isSoftTelecine {
                picture.deinterlace = nil
            } else if !combing.isCombed(flagged: flagged) {
                // As in playback: a clean frame of interlaced material shortly after combing
                // that needed interpolation keeps it, so stepping matches what played.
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

    /// A single picture of `frame` that needs no neighbours, from its flags alone, for
    /// pictures from outside the presenter such as thumbnails.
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
