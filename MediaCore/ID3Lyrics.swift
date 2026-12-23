import Foundation

extension SynchronisedLyrics {
    /// SYLT payload after the container reader strips the ID3 frame header.
    public init?(sylt data: Data, mpegFrameDuration: Double? = nil) {
        guard (7...2_000_000).contains(data.count) else { return nil }
        let bytes = Array(data)
        // Other SYLT content types describe events, chords, images or URLs.
        guard bytes[5] <= 2 else { return nil }
        let unit: Double
        switch bytes[4] {
        case 1:
            guard let duration = mpegFrameDuration, duration.isFinite, duration > 0 else { return nil }
            unit = duration
        case 2: unit = 0.001
        default: return nil
        }

        var encoding: String.Encoding
        switch bytes[0] {
        case 0: encoding = .isoLatin1
        case 1: encoding = .utf16LittleEndian
        case 2: encoding = .utf16BigEndian
        case 3: encoding = .utf8
        default: return nil
        }
        let stride = bytes[0] == 1 || bytes[0] == 2 ? 2 : 1
        var cursor = 6
        func readText() -> String? {
            var start = cursor
            while cursor + stride <= bytes.count {
                let end = cursor
                cursor += stride
                guard bytes[end] == 0, bytes[cursor - 1] == 0 else { continue }
                // UTF-16 fields can share the descriptor's byte order or repeat the BOM.
                if bytes[0] == 1, end - start >= 2 {
                    switch (bytes[start], bytes[start + 1]) {
                    case (0xff, 0xfe): encoding = .utf16LittleEndian; start += 2
                    case (0xfe, 0xff): encoding = .utf16BigEndian; start += 2
                    default: break
                    }
                }
                return String(bytes: bytes[start..<end], encoding: encoding)
            }
            return nil
        }
        guard readText() != nil else { return nil } // content descriptor
        var cues: [Word] = []
        while cursor < bytes.count {
            guard cues.count < 32768, let text = readText(), cursor + 4 <= bytes.count else { return nil }
            let stamp = bytes[cursor..<(cursor + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            cursor += 4
            let time = Double(stamp) * unit
            guard time >= (cues.last?.time ?? 0) else { return nil }
            cues.append(Word(time: time, end: nil, text: text))
        }

        // Some writers emit whole lines; syllable-based writers include whitespace/newlines in timed strings.
        let segmented = cues.contains {
            $0.text.contains(where: \.isNewline) || $0.text.first?.isWhitespace == true || $0.text.last?.isWhitespace == true
        }
        var lines: [Line] = []
        var words: [Word] = []
        func flush() {
            guard let first = words.first else { return }
            let text = words.map(\.text).joined()
            lines.append(Line(time: first.time, text: text, words: words.count > 1 ? words : []))
            words.removeAll(keepingCapacity: true)
        }
        for cue in cues {
            if !segmented || cue.text.isEmpty { flush() }
            for (index, part) in cue.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                if index > 0 { flush() }
                if !part.isEmpty { words.append(Word(time: cue.time, end: nil, text: String(part))) }
                guard lines.count <= 4096, words.count <= 2048 else { return nil }
            }
        }
        flush()
        guard lines.count <= 4096, lines.allSatisfy({ $0.text.count <= 2048 }),
              lines.contains(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        self.init(lines: lines)
    }
}
