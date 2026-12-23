import Foundation
import MediaReaderCore

public enum ISOBMFFFragmentsStatus: Sendable, Equatable {
    case couldNotContainFragments
    case containsFragments
    case canContainButDoesNotContainFragments
}

public struct ISOEditSegment: Sendable, Equatable {
    /// Media-timescale start, or nil for an empty edit.
    public let mediaStart: Int64?
    public let duration: Int64
    /// Timescale of `duration`: the movie's, or the media's where the length came from the samples.
    public let durationTimescale: Int
}

public struct ISOBMFFTrackIndex: Sendable {
    public var model: MediaTrackModel
    public var sampleTable: ISOSampleTable
    public var editList: [ISOEditListEntry]
    public var mediaTimescale: Int
    public var movieTimescale: Int
    public var handlerType: String
    public var sampleEntryData: Data
    public var durationSeconds: Double?
    public var trackID: Int
    /// The 3×3 `tkhd` display matrix (16.16 fixed point, translation in 2.30) when not identity.
    public var displayMatrix: [Int32]?
    public var chapterTrackIDs: [Int] = []

    public var sampleCount: Int { sampleTable.sampleCount }

    public init(model: MediaTrackModel, sampleTable: ISOSampleTable, editList: [ISOEditListEntry],
                mediaTimescale: Int, movieTimescale: Int, handlerType: String,
                sampleEntryData: Data, durationSeconds: Double?, trackID: Int,
                displayMatrix: [Int32]? = nil) {
        self.model = model
        self.sampleTable = sampleTable
        self.editList = editList
        self.mediaTimescale = mediaTimescale
        self.movieTimescale = movieTimescale
        self.handlerType = handlerType
        self.sampleEntryData = sampleEntryData
        self.durationSeconds = durationSeconds
        self.trackID = trackID
        self.displayMatrix = displayMatrix
    }

    /// Edits to present; a final edit of unspecified length runs to the media end, other zero-length edits
    /// show nothing.
    public func resolvedEdits() -> [ISOEditSegment] {
        editList.enumerated().compactMap { position, entry in
            let start = entry.mediaTime < 0 ? nil : entry.mediaTime
            if entry.segmentDuration > 0 {
                return ISOEditSegment(mediaStart: start, duration: entry.segmentDuration, durationTimescale: movieTimescale)
            }
            guard position == editList.count - 1, let start, sampleTable.presentationEndTicks > start else { return nil }
            return ISOEditSegment(mediaStart: start, duration: sampleTable.presentationEndTicks - start,
                                  durationTimescale: sampleTable.timescale)
        }
    }

    func resolvedDurationSeconds() -> Double? {
        let edited = resolvedEdits().reduce(0.0) { $0 + Double($1.duration) / Double(max(1, $1.durationTimescale)) }
        if edited > 0 { return edited }
        guard sampleTable.timescale > 0, sampleTable.presentationEndTicks > 0 else { return nil }
        return Double(sampleTable.presentationEndTicks) / Double(sampleTable.timescale)
    }

    public func canonicalSamples() throws -> [MediaSample] {
        try sampleTable.canonicalSamples()
    }
}

public struct ISOBMFFIndex: Sendable {
    public let fileName: String
    public let majorBrand: String?
    public let movieTimescale: Int
    public var durationSeconds: Double?
    public var fragmentsStatus: ISOBMFFFragmentsStatus
    public var tracks: [ISOBMFFTrackIndex]

    public var canContainFragments: Bool { fragmentsStatus != .couldNotContainFragments }
    public var containsFragments: Bool { fragmentsStatus == .containsFragments }

    public func trackModels() -> [MediaTrackModel] {
        tracks.map(\.model)
    }

    public init(fileName: String, majorBrand: String?, movieTimescale: Int, durationSeconds: Double?,
                fragmentsStatus: ISOBMFFFragmentsStatus, tracks: [ISOBMFFTrackIndex]) {
        self.fileName = fileName
        self.majorBrand = majorBrand
        self.movieTimescale = movieTimescale
        self.durationSeconds = durationSeconds
        self.fragmentsStatus = fragmentsStatus
        self.tracks = tracks
    }
}
