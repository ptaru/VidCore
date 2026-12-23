import Foundation

/// AC-3/E-AC-3 headers and the `dec3` magic cookie Core Audio needs to decode Atmos (JOC).
public enum EAC3 {
    /// `ec+3`: Dolby Atmos (Joint Object Coding) format ID.
    public static let atmosFormatID: UInt32 = 0x6563_2B33

    /// Fields from the first six bytes of an AC-3/E-AC-3 syncframe.
    public struct SyncFrameHeader: Sendable {
        fileprivate let prefix: UInt64
        fileprivate let bsid: Int
        fileprivate let fscod: Int
        public let frameBytes: Int

        /// Reads six big-endian bytes (syncword bits 47...32); callers validate length/layout.
        public init?(prefix: UInt64) {
            let bsid = Int((prefix >> 3) & 31)
            guard prefix >> 32 == 0x0B77, bsid <= 16 else { return nil }
            let fscod = Int((prefix >> 14) & 3)
            if bsid <= 10 {
                let sizeCode = Int((prefix >> 8) & 0x3F)
                guard let bytes = EAC3.ac3FrameBytes(sampleRateCode: fscod, frameSizeCode: sizeCode) else { return nil }
                frameBytes = bytes
            } else {
                frameBytes = 2 * (Int((prefix >> 16) & 0x7FF) + 1)
            }
            self.prefix = prefix
            self.bsid = bsid
            self.fscod = fscod
        }

        fileprivate var isAC3: Bool { bsid <= 10 }
        private var rateOrBlocksCode: Int { Int((prefix >> 12) & 3) }
        fileprivate var fscod2: Int? { fscod == 3 ? rateOrBlocksCode : nil }

        /// 0 independent, 1 dependent, 2 independent converted from AC-3, 3 reserved.
        public var streamType: Int { isAC3 ? 0 : Int((prefix >> 30) & 3) }
        public var substreamID: Int { isAC3 ? 0 : Int((prefix >> 27) & 7) }
        public var blocks: Int { isAC3 || fscod == 3 ? 6 : [1, 2, 3, 6][rateOrBlocksCode] }
        public var sampleRate: Int? { EAC3.sampleRate(bsid: bsid, fscod: fscod, fscod2: fscod2) }
    }

    /// Syncframe header; bsid 11...16 is E-AC-3, <= 10 is AC-3.
    public struct SyncFrame: Equatable, Sendable {
        /// 0 independent, 1 dependent, 2 converted AC-3; always 0 for AC-3.
        public var streamType = 0
        public var frameBytes = 0
        public var fscod = 0
        /// Reduced sample rate code when `fscod == 3`.
        public var fscod2: Int?
        /// Audio blocks per syncframe (256 samples each).
        public var blocks = 6
        public var bsid = 0
        public var bsmod = 0
        public var acmod = 0
        public var lfeon = 0
        /// Dependent substream channel map (`chanmap`).
        public var channelMap: Int?
        /// JOC complexity index from `addbsi`; present for Atmos streams.
        public var complexityIndex: Int?

        public init() {}

        fileprivate init(header: SyncFrameHeader) {
            streamType = header.streamType
            frameBytes = header.frameBytes
            fscod = header.fscod
            fscod2 = header.fscod2
            blocks = header.blocks
            bsid = header.bsid
            if header.isAC3 {
                bsmod = Int(header.prefix & 7)
            } else {
                acmod = Int((header.prefix >> 9) & 7)
                lfeon = Int((header.prefix >> 8) & 1)
            }
        }

        public var isAC3: Bool { bsid <= 10 }

        public var sampleRate: Int? { EAC3.sampleRate(bsid: bsid, fscod: fscod, fscod2: fscod2) }

        public var samplesPerFrame: Int { blocks * 256 }
    }

    private static func sampleRate(bsid: Int, fscod: Int, fscod2: Int?) -> Int? {
        if fscod < 3 {
            let rate = [48_000, 44_100, 32_000][fscod]
            return bsid <= 10 ? rate >> max(0, bsid - 8) : rate
        }
        guard let fscod2, fscod2 < 3 else { return nil }
        return [24_000, 22_050, 16_000][fscod2]
    }

    public static func syncwordOffset(in data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        for index in 0..<(bytes.count - 1) where bytes[index] == 0x0B && bytes[index + 1] == 0x77 {
            return index
        }
        return nil
    }

    public static func syncFrame(_ data: Data) -> SyncFrame? {
        parse([UInt8](data), at: 0)
    }

    /// `dec3` payload (box body) from an access unit; nil unless it starts with a syncframe.
    public static func dec3Payload(accessUnit data: Data) -> Data? {
        let bytes = [UInt8](data)
        var offset = 0
        var independent: SyncFrame?
        var dependentCount = 0
        var channelLocation = 0
        var totalBytes = 0
        while offset + 6 <= bytes.count {
            guard let header = parse(bytes, at: offset), header.frameBytes > 0 else { break }
            if header.streamType == 1 {
                guard independent != nil else { return nil }
                dependentCount += 1
                if let map = header.channelMap { channelLocation |= self.channelLocation(map) }
            } else if independent == nil {
                independent = header
            } else {
                break  // Additional independent substreams are not described.
            }
            totalBytes += header.frameBytes
            offset += header.frameBytes
        }
        guard let main = independent else { return nil }

        let rate = main.sampleRate ?? 24_000
        let framesPerSecond = Double(rate) / Double(main.blocks * 256)
        let dataRate = Int((Double(totalBytes * 8) * framesPerSecond / 1000).rounded())

        var writer = BitWriter()
        writer.write(min(dataRate, 0x1FFF), bits: 13)
        writer.write(0, bits: 3)  // num_ind_sub - 1
        writer.write(main.fscod, bits: 2)
        writer.write(main.bsid, bits: 5)
        writer.write(0, bits: 1)  // reserved
        writer.write(0, bits: 1)  // asvc
        writer.write(main.bsmod, bits: 3)
        writer.write(main.acmod, bits: 3)
        writer.write(main.lfeon, bits: 1)
        writer.write(0, bits: 3)  // reserved
        writer.write(dependentCount, bits: 4)
        if dependentCount > 0 {
            writer.write(channelLocation, bits: 9)
        } else {
            writer.write(0, bits: 1)
        }
        if let complexity = main.complexityIndex {
            writer.write(0, bits: 7)
            writer.write(1, bits: 1)  // flag_ec3_extension_type_a
            writer.write(complexity, bits: 8)
        }
        return writer.data
    }

    /// Maps dependent `chanmap` (bit 0 = MSB) to `dec3` `chan_loc` (bit 0 = LSB) for Core Audio:
    /// Lc/Rc Lrs/Rrs Cs Ts Lsd/Rsd Lw/Rw Vhl/Vhr Vhc LFE2.
    public static func channelLocation(_ channelMap: Int) -> Int {
        func has(_ index: Int) -> Bool { (channelMap >> (15 - index)) & 1 == 1 }
        var location = 0
        for index in 5...12 where has(index) { location |= 1 << (index - 5) }
        if has(14) { location |= 1 << 8 }
        return location
    }

    /// Parses E-AC-3 (bsid 11...16) or AC-3 core (<= 10), including Blu-ray 7.1 dependent extension.
    static func parse(_ bytes: [UInt8], at offset: Int) -> SyncFrame? {
        guard offset + 6 <= bytes.count else { return nil }
        let prefix = bytes[offset..<(offset + 6)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let header = SyncFrameHeader(prefix: prefix) else { return nil }
        return header.isAC3
            ? parseAC3(bytes, at: offset, header: header)
            : parseEAC3(bytes, at: offset, header: header)
    }

    /// AC-3 BSI after bsmod (ATSC A/52 5.3).
    private static func parseAC3(_ bytes: [UInt8], at offset: Int, header: SyncFrameHeader) -> SyncFrame? {
        var r = BitReader(bytes: bytes, bitOffset: (offset + 6) * 8)
        var h = SyncFrame(header: header)
        h.acmod = r.consume(3)
        if h.acmod & 1 == 1, h.acmod != 1 { r.skip(2) }  // cmixlev
        if h.acmod & 4 == 4 { r.skip(2) }  // surmixlev
        if h.acmod == 2 { r.skip(2) }  // dsurmod
        h.lfeon = r.consume(1)
        guard !r.overrun else { return nil }
        return h
    }

    public static func ac3FrameBytes(sampleRateCode: Int, frameSizeCode: Int) -> Int? {
        guard (0..<3).contains(sampleRateCode), (0..<38).contains(frameSizeCode) else { return nil }
        let kbps = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640][frameSizeCode / 2]
        switch sampleRateCode {
        case 0: return kbps * 4
        case 1: return 2 * (kbps * 320 / 147 + (frameSizeCode & 1))
        default: return kbps * 6
        }
    }

    /// Parses the E-AC-3 bit stream information as FFmpeg's `ff_eac3_parse_header` does.
    private static func parseEAC3(_ bytes: [UInt8], at offset: Int, header: SyncFrameHeader) -> SyncFrame? {
        var r = BitReader(bytes: bytes, bitOffset: offset * 8 + 45)  // First bit after bsid.
        var h = SyncFrame(header: header)
        _ = r.consume(5)  // dialnorm
        if r.consume(1) == 1 { _ = r.consume(8) }
        if h.acmod == 0 {
            _ = r.consume(5)
            if r.consume(1) == 1 { _ = r.consume(8) }
        }
        if h.streamType == 1, r.consume(1) == 1 { h.channelMap = r.consume(16) }
        if r.consume(1) == 1 {  // mixmdate
            if h.acmod > 2 { _ = r.consume(2) }
            if h.acmod & 1 == 1, h.acmod > 2 { _ = r.consume(6) }
            if h.acmod & 4 == 4 { _ = r.consume(6) }
            if h.lfeon == 1, r.consume(1) == 1 { _ = r.consume(5) }
            if h.streamType == 0 {
                if r.consume(1) == 1 { _ = r.consume(6) }
                if h.acmod == 0, r.consume(1) == 1 { _ = r.consume(6) }
                if r.consume(1) == 1 { _ = r.consume(6) }
                switch r.consume(2) {
                case 1: r.skip(5)
                case 2: r.skip(12)
                case 3: r.skip((r.consume(5) + 2) * 8)
                default: break
                }
                if h.acmod < 2 {
                    if r.consume(1) == 1 { r.skip(14) }
                    if h.acmod == 0, r.consume(1) == 1 { r.skip(14) }
                }
                if r.consume(1) == 1 {
                    if h.blocks == 1 {
                        r.skip(5)
                    } else {
                        for _ in 0..<h.blocks where r.consume(1) == 1 { r.skip(5) }
                    }
                }
            }
        }
        if r.consume(1) == 1 {  // infomdate
            h.bsmod = r.consume(3)
            r.skip(2)
            if h.acmod == 2 { r.skip(4) }
            if h.acmod >= 6 { r.skip(2) }
            for _ in 0..<(h.acmod == 0 ? 2 : 1) where r.consume(1) == 1 { r.skip(8) }
            if h.fscod < 3 { r.skip(1) }
        }
        if h.streamType == 0, h.blocks != 6 { r.skip(1) }
        if h.streamType == 2 {
            if h.blocks == 6 || r.consume(1) == 1 { r.skip(6) }
        }
        if r.consume(1) == 1 {  // addbsie
            // The first addbsi byte ends in flag_ec3_extension_type_a; the next is the complexity index.
            if r.consume(6) >= 1 {
                r.skip(7)
                if r.consume(1) == 1 { h.complexityIndex = r.consume(8) }
            }
        }
        guard !r.overrun else { return nil }
        return h
    }

    /// Core Audio needs the whole box as the cookie to see the JOC extension.
    public static func dec3Box(_ payloadOrBox: Data) -> Data {
        if payloadOrBox.count > 8, payloadOrBox.dropFirst(4).prefix(4) == Data("dec3".utf8) {
            return payloadOrBox
        }
        var size = UInt32(8 + payloadOrBox.count).bigEndian
        return Data(bytes: &size, count: 4) + Data("dec3".utf8) + payloadOrBox
    }

    /// ISO `ec-3` sample entry with `dec3` for Core Media's big-endian sound description; nil for unsupported rates.
    public static func isoSampleEntry(dec3Payload: Data, sampleRate: Int) -> Data? {
        guard dec3Payload.count >= 5 else { return nil }
        return sampleEntry(type: "ec-3", box: dec3Box(dec3Payload), sampleRate: sampleRate)
    }

    /// ISO `ac-3` sample entry with `dac3`; Core Audio needs it for the speaker layout.
    public static func ac3SampleEntry(accessUnit data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard let frame = parse(bytes, at: 0), frame.isAC3, let sampleRate = frame.sampleRate else { return nil }
        var writer = BitWriter()
        writer.write(frame.fscod, bits: 2)
        writer.write(frame.bsid, bits: 5)
        writer.write(frame.bsmod, bits: 3)
        writer.write(frame.acmod, bits: 3)
        writer.write(frame.lfeon, bits: 1)
        writer.write(Int(bytes[4] & 0x3F) >> 1, bits: 5)  // bit_rate_code
        writer.write(0, bits: 5)  // reserved
        let payload = writer.data
        let box = Data([0, 0, 0, UInt8(8 + payload.count)]) + Data("dac3".utf8) + payload
        return sampleEntry(type: "ac-3", box: box, sampleRate: sampleRate)
    }

    private static func sampleEntry(type: String, box: Data, sampleRate: Int) -> Data? {
        guard [48_000, 44_100, 32_000].contains(sampleRate) else { return nil }
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        append32(UInt32(36 + box.count))
        data.append(contentsOf: Array(type.utf8))
        data.append(Data(repeating: 0, count: 6))  // reserved
        append16(1)  // data_reference_index
        append32(0)  // reserved
        append32(0)
        append16(2)  // channelcount
        append16(16)  // samplesize
        append16(0)  // pre_defined
        append16(0)  // reserved
        append32(UInt32(sampleRate) << 16)
        data.append(box)
        return data
    }
}
