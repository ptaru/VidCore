import Foundation
import MediaReaderCore

public struct ISOBMFFIndexer: Sendable {
    public init() {}

    /// Parses only top-level headers and `moov`; `mdat` is skipped by seeking.
    public func load(
        byteSource: MediaByteSource,
        context: (any MediaReadContext)? = nil
    ) async throws -> ISOBMFFIndex {
        do {
            return try await loadUnchecked(byteSource: byteSource, context: context)
        } catch let error as ISOBoxError {
            throw map(error)
        }
    }

    private func loadUnchecked(
        byteSource: MediaByteSource,
        context: (any MediaReadContext)?
    ) async throws -> ISOBMFFIndex {
        let fileLength = byteSource.fileLength
        guard fileLength >= 8 else { throw ISOBoxError.invalidBox("File is too short") }
        var offset: Int64 = 0
        var moovHeader: ISOBoxHeader?
        var moofHeaders: [ISOBoxHeader] = []
        var majorBrand: String?
        while fileLength - offset >= Int64(ISOBoxParser.minimumHeaderSize) {
            let headerLength = Int(min(32, fileLength - offset))
            let headerData = try await byteSource.readData(
                length: headerLength,
                from: offset,
                context: context,
                timeoutSeconds: 5
            )
            let header: ISOBoxHeader
            do {
                header = try ISOBoxParser.parseTopLevelHeader(
                    in: headerData,
                    fileOffset: offset,
                    fileLength: fileLength
                )
            } catch {
                // Trailing junk or a cut-off final box must not hide a movie whose tables were already found.
                guard moovHeader != nil else { throw error }
                break
            }
            switch header.type {
            case "ftyp":
                if header.size >= 12 + header.headerSize {
                    let brandData = try await byteSource.readData(
                        length: Int(min(Int64(12), Int64(header.size - header.headerSize))),
                        from: offset + Int64(header.headerSize),
                        context: context,
                        timeoutSeconds: 5
                    )
                    if brandData.count >= 4 {
                        majorBrand = String(bytes: brandData[brandData.startIndex..<(brandData.startIndex + 4)], encoding: .ascii)
                    }
                }
            case "moov":
                if moovHeader == nil { moovHeader = header }
            case "moof":
                moofHeaders.append(header)
            default:
                break
            }
            offset += Int64(header.size)
        }
        guard let moovHeader else {
            throw ISOBoxError.invalidBox("Missing moov box")
        }
        let payloadLength = Int64(moovHeader.size - moovHeader.headerSize)
        guard payloadLength >= 0, payloadLength <= 512 * 1024 * 1024 else {
            throw ISOBoxError.unsupported("moov box exceeds supported size")
        }
        let payloadStart = Int64(moovHeader.start) + Int64(moovHeader.headerSize)
        let payload = try await byteSource.readData(
            length: Int(payloadLength),
            from: payloadStart,
            context: context,
            timeoutSeconds: 10
        )
        let parsed = try ISOBMFFMoovParser.parseDetailed(
            moovPayload: payload,
            fileName: byteSource.fileName,
            majorBrand: majorBrand,
            topLevelContainsMoof: !moofHeaders.isEmpty
        )
        var index = parsed.index
        if !moofHeaders.isEmpty {
            // Only playable tracks are worth gathering, and only they may fail the file.
            var accumulators = try ISOBMFFFragmentMerge.makeAccumulators(for: index)
            for moof in moofHeaders {
                let length = moof.size - moof.headerSize
                guard length >= 0, length <= 64 * 1024 * 1024 else {
                    throw ISOBoxError.unsupported("Fragment moof exceeds supported size")
                }
                let start = Int64(moof.start) + Int64(moof.headerSize)
                let moofPayload = try await byteSource.readData(
                    length: length, from: start, context: context, timeoutSeconds: 5)
                try ISOBMFFFragmentParser.accumulate(
                    moofPayload: moofPayload,
                    moofStart: Int64(moof.start),
                    trackDefaults: parsed.fragmentDefaults,
                    accumulators: &accumulators
                )
            }
            try ISOBMFFFragmentMerge.apply(accumulators, to: &index)
        }
        return index
    }

    private func map(_ error: ISOBoxError) -> MediaProviderError {
        switch error {
        case .truncated:
            return .invalidData("Truncated ISO box")
        case let .invalidBox(message):
            return .invalidData(message)
        case let .unsupported(message):
            return .unsupported(message)
        }
    }
}
