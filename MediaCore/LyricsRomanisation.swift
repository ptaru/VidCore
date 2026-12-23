import Foundation

/// Latin spellings for singing along (system text services only); familiar, not reversible. Leaves
/// Arabic/Hebrew/Thai alone.
public enum LyricsRomanisation {
    /// One entry per line; nil if nothing to romanise.
    public static func lines(_ lines: [String]) -> [String?] {
        // Kana anywhere in a song means its Han characters are read as Japanese.
        var kana = 0, han = 0
        for scalar in lines.lazy.flatMap(\.unicodeScalars) {
            switch Script(scalar) {
            case .kana: kana += 1
            case .han: han += 1
            default: break
            }
        }
        let japanese = kana > 0 && kana * 10 >= han
        return lines.map { Task.isCancelled ? nil : romanise($0, japanese: japanese) }
    }

    public static func applies(to text: String) -> Bool {
        text.unicodeScalars.contains { Script($0) != nil }
    }

    enum Script: Equatable {
        case devanagari, bengali, gurmukhi, gujarati, odia, tamil, telugu, kannada, malayalam
        case hangul, kana, han

        init?(_ scalar: Unicode.Scalar) {
            switch scalar.value {
            case 0x0964, 0x0965: return nil // Dandas are punctuation shared by the Indian scripts.
            case 0x0900...0x097F: self = .devanagari
            case 0x0980...0x09FF: self = .bengali
            case 0x0A00...0x0A7F: self = .gurmukhi
            case 0x0A80...0x0AFF: self = .gujarati
            case 0x0B00...0x0B7F: self = .odia
            case 0x0B80...0x0BFF: self = .tamil
            case 0x0C00...0x0C7F: self = .telugu
            case 0x0C80...0x0CFF: self = .kannada
            case 0x0D00...0x0D7F: self = .malayalam
            case 0xAC00...0xD7A3: self = .hangul
            case 0x30FB: return nil // The katakana middle dot is punctuation.
            case 0x3041...0x30FF: self = .kana
            case 0x3005, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: self = .han
            default: return nil
            }
        }
    }

    private static func romanise(_ line: String, japanese: Bool) -> String? {
        var output = "", run = ""
        var script: Script?
        var changed = false
        func flush() {
            defer { run = "" }
            guard let script, !run.isEmpty else { output += run; return }
            let latin: String
            switch script {
            case .hangul: latin = Korean.romanise(run)
            case .kana, .han: latin = EastAsian.romanise(run, japanese: japanese)
            default: latin = Indic.romanise(run, script: script)
            }
            // Han and kana have no spaces, so text beside them can run straight on.
            if script == .han, let last = output.last, last.isLetter || last.isNumber { output += " " }
            output += latin
            changed = true
        }
        for character in line.precomposedStringWithCanonicalMapping {
            // Joiners only shape Indian text; they have no sound.
            let scalars = character.unicodeScalars
            var next = scalars.lazy.compactMap { Script($0) }.first
            if next == .kana { next = .han }
            if next != script {
                let wasHan = script == .han
                flush()
                script = next
                if wasHan, character.isLetter || character.isNumber { output += " " }
            }
            if next == nil {
                run.append(punctuation[character] ?? String(character))
            } else {
                run.unicodeScalars.append(contentsOf: scalars.filter { $0.value != 0x200B && $0.value != 0x200C && $0.value != 0x200D })
            }
        }
        flush()
        guard changed else { return nil }
        return output.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let punctuation: [Character: String] = [
        "、": ", ", "，": ", ", "。": ". ", "！": "! ", "？": "? ", "　": " ", "・": " ", "：": ": ",
        "（": " (", "）": ") ", "「": " “", "」": "” ", "『": " “", "』": "” ", "।": ".", "॥": "."
    ]
}

// MARK: - Indian languages

/// Turns ICU's ISO 15919 into informal song spelling, including unwritten vowels/consonants.
private enum Indic {
    private struct Sound {
        var text: String
        var vowel = false
        var nasal = false
        var breaks = false
    }

    static func romanise(_ word: String, script: LyricsRomanisation.Script) -> String {
        var word = script == .gurmukhi ? expandGurmukhiSigns(word) : word
        for (pattern, replacement) in respellings[script] ?? [] {
            word = word.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        guard let iso = word.applyingTransform(.toLatin, reverse: false)?.precomposedStringWithCanonicalMapping else { return word }
        var sounds = split(iso)
        switch script {
        case .devanagari, .gurmukhi, .gujarati: dropSilentVowels(&sounds, medial: true)
        case .bengali: dropSilentVowels(&sounds, medial: false)
        case .tamil: voiceTamilStops(&sounds)
        default: break
        }
        return spell(sounds, script: script)
    }

    /// Letters ICU gets wrong, as regular expressions, and spellings with the same sound that it gets right.
    private static let respellings: [LyricsRomanisation.Script: [(pattern: String, replacement: String)]] = [
        // Kha with a nukta comes out as two consonants, which would keep a silent vowel beside it.
        .devanagari: [("\u{0916}\u{093C}", "\u{0916}")],
        .bengali: [
            // The Assamese ra, then wa, whose own "a" must be written out where no vowel sign or virama follows.
            ("\u{09F0}", "\u{09B0}"), ("\u{09F1}(?![\u{09BE}-\u{09CD}])", "w\u{0985}"), ("\u{09F1}", "w"),
            // The anusvara would become "n" before a consonant; the candrabindu stays "ng".
            // It is left alone before k and g, to give "nk" and "ng" rather than "ngk" and "ngg".
            ("\u{0982}(?![\u{0995}-\u{0998}])", "\u{0981}")
        ],
        // The signs for o, ō and au, as a virama and the independent vowel.
        .malayalam: [("\u{0D4A}", "\u{0D4D}\u{0D12}"), ("\u{0D4B}", "\u{0D4D}\u{0D13}"), ("[\u{0D4C}\u{0D57}]", "\u{0D4D}\u{0D14}")]
    ]

    /// ICU ignores the addak, the Gurmukhi sign that doubles the consonant after it.
    private static func expandGurmukhiSigns(_ word: String) -> String {
        let unaspirated: [UInt32: UInt32] = [0x0A16: 0x0A15, 0x0A18: 0x0A17, 0x0A1B: 0x0A1A, 0x0A1D: 0x0A1C, 0x0A20: 0x0A1F,
                                             0x0A22: 0x0A21, 0x0A25: 0x0A24, 0x0A27: 0x0A26, 0x0A2B: 0x0A2A, 0x0A2D: 0x0A2C]
        var result = String.UnicodeScalarView(), marked = false
        for scalar in word.unicodeScalars {
            if scalar.value == 0x0A71 { marked = true; continue }
            // It also misses the tippi, a second nasal sign with the same sound as the bindi.
            if scalar.value == 0x0A70 { result.append("\u{0A02}"); continue }
            if marked, let first = Unicode.Scalar(unaspirated[scalar.value] ?? scalar.value) {
                result.append(first)
                result.append("\u{0A4D}")
            }
            marked = false
            result.append(scalar)
        }
        return String(result)
    }

    private static let vowels: Set<String> = [
        "a", "ā", "i", "ī", "u", "ū", "e", "ē", "o", "ō", "ê", "ô", "ĕ", "ŏ", "æ", "ai", "au", "r̥", "r̥̄", "l̥", "l̥̄"
    ]
    private static let aspirable: Set<String> = ["k", "g", "c", "j", "ṭ", "ḍ", "t", "d", "p", "b", "ṛ"]

    private static func split(_ iso: String) -> [Sound] {
        let characters = iso.map(String.init)
        var sounds: [Sound] = []
        var i = 0
        while i < characters.count {
            let character = characters[i], next = i + 1 < characters.count ? characters[i + 1] : ""
            i += 1
            if character == "a", next == "i" || next == "u" {
                sounds.append(Sound(text: character + next, vowel: true))
                i += 1
            } else if vowels.contains(character) {
                sounds.append(Sound(text: character, vowel: true))
            } else if character == "ṁ" || character == "m̐" || character == "ṃ" {
                sounds.append(Sound(text: "ṁ", nasal: true))
            } else if aspirable.contains(character), next == "h" {
                sounds.append(Sound(text: character + "h"))
                i += 1
            } else if character == "'" || character == "’" {
                // ICU's own separator, not a sound.
                continue
            } else {
                sounds.append(Sound(text: character, breaks: character.first?.isLetter != true))
            }
        }
        return sounds
    }

    private static func isConsonant(_ sounds: [Sound], _ i: Int) -> Bool {
        sounds.indices.contains(i) && !sounds[i].vowel && !sounds[i].nasal && !sounds[i].breaks
    }

    private static func isVowel(_ sounds: [Sound], _ i: Int) -> Bool { sounds.indices.contains(i) && sounds[i].vowel }

    /// Drops unwritten inherent "a" word-finally (nāma→naam) and usually medially (cāhatā→chahta).
    private static func dropSilentVowels(_ sounds: inout [Sound], medial: Bool) {
        if let last = sounds.last, last.text == "a", sounds.filter(\.vowel).count > 1, isConsonant(sounds, sounds.count - 2) {
            // A final cluster such as "mitra" can't be said without its vowel, but "dosta" can.
            let final = sounds[sounds.count - 2].text
            let cluster = isConsonant(sounds, sounds.count - 3) && sounds[sounds.count - 3].text != final
            if !cluster || !["r", "l", "v", "y", "m", "n", "ṇ"].contains(final) { sounds.removeLast() }
        }
        guard medial, sounds.count > 4 else { return }
        for i in stride(from: sounds.count - 3, through: 2, by: -1) where sounds[i].text == "a" {
            if isConsonant(sounds, i - 1), isVowel(sounds, i - 2),
               isConsonant(sounds, i + 1), isVowel(sounds, i + 2) {
                sounds.remove(at: i)
            }
        }
    }

    /// Tamil has one letter for each voiced and unvoiced pair; position decides the sound.
    private static func voiceTamilStops(_ sounds: inout [Sound]) {
        let original = sounds
        let nasals: Set<String> = ["ṅ", "ñ", "ṇ", "n", "ṉ", "m"]
        for i in original.indices {
            let text = original[i].text
            let previous = i > 0 ? original[i - 1] : nil
            let afterNasal = previous.map { nasals.contains($0.text) } ?? false
            let doubled = previous?.text == text || (i + 1 < original.count && original[i + 1].text == text)
            let soft = !doubled && (afterNasal || (previous.map { $0.vowel || ["r", "l", "ḷ", "ḻ", "y"].contains($0.text) } ?? false))
            switch text {
            case "k" where soft: sounds[i].text = "g"
            case "ṭ" where soft: sounds[i].text = "ḍ"
            case "p" where soft: sounds[i].text = "b"
            case "t" where doubled: sounds[i].text = previous?.text == "t" ? "th" : "t"
            case "t": sounds[i].text = soft ? "dh" : "th"
            case "c" where afterNasal: sounds[i].text = "j"
            case "c" where !doubled && (previous == nil || soft): sounds[i].text = "s"
            case "ṟ" where doubled: sounds[i].text = previous?.text == "ṟ" ? "r" : "t"
            case "ṟ" where afterNasal: sounds[i].text = "dr"
            default: break
            }
        }
    }

    private static func spell(_ sounds: [Sound], script: LyricsRomanisation.Script) -> String {
        let northern = [.devanagari, .gurmukhi, .gujarati].contains(script)
        var result = ""
        for (i, sound) in sounds.enumerated() {
            let next = i + 1 < sounds.count ? sounds[i + 1] : nil
            let previous = i > 0 ? sounds[i - 1] : nil
            let final = next == nil || next?.breaks == true
            switch sound.text {
            case "a" where script == .bengali: result += "o"
            case "ā":
                // Long vowels are doubled inside a word, where the length is heard.
                result += final || script == .bengali || next?.nasal == true ? "a" : "aa"
                if next?.text == "e" || next?.text == "ē" { result += "y" }
            // Hindi "mēṁ" and "hamēṁ" are written "mein" and "hamein".
            case "ē" where script == .devanagari && next?.nasal == true && i + 2 == sounds.count: result += "ei"
            case "ṛ" where northern || script == .bengali: result += northern ? "d" : "r"
            case "ṛh" where northern: result += "dh"
            case "i" where next?.vowel == true, "ī" where next?.vowel == true: result += "iy"
            case "ī": result += final || script == .bengali || next?.nasal == true ? "i" : "ee"
            case "ū": result += final || script == .bengali || next?.nasal == true ? "u" : "oo"
            case "r̥", "r̥̄": result += [.telugu, .kannada, .odia].contains(script) ? "ru" : "ri"
            case "ṁ":
                if script == .bengali { result += "ng" }
                else if final { result += northern ? "n" : "m" }
                else { result += ["p", "b", "m"].contains(next?.text.first.map(String.init) ?? "") ? "m" : "n" }
            case "c":
                // A doubled or aspirated pair keeps one h: "bachcha" is written "baccha".
                result += next?.text == "c" || next?.text == "ch" ? "c" : "ch"
            case "ch": result += previous?.text == "c" ? "ch" : "chh"
            case "ś", "ṣ": result += "sh"
            case "ḻ": result += "zh"
            case "j" where next?.text == "ñ": result += northern || script == .bengali ? "g" : script == .malayalam ? "j" : "g"
            case "ñ" where previous?.text == "j": result += northern || script == .bengali ? "y" : "n"
            case "t" where script == .malayalam: result += next?.text == "t" ? "t" : "th"
            case "ṟ" where script == .malayalam && (previous?.text == "n" || previous?.text == "ṉ" || previous?.text == "ṟ" || next?.text == "ṟ"):
                result += "t"
            default:
                result += sound.text.folding(options: .diacriticInsensitive, locale: nil)
            }
        }
        return result
    }
}

// MARK: - Korean

/// Revised Romanisation of spoken form (같이→gachi, 한국말→hangungmal): link/assimilate across syllables.
private enum Korean {
    private static let onsets = ["g", "kk", "n", "d", "tt", "r", "m", "b", "pp", "s", "ss", "", "j", "jj", "ch", "k", "t", "p", "h"]
    private static let vowels = ["a", "ae", "ya", "yae", "eo", "e", "yeo", "ye", "o", "wa", "wae", "oe", "yo",
                                 "u", "wo", "we", "wi", "yu", "eu", "ui", "i"]
    /// Each final consonant as the part that stays and the onset that links to a following vowel.
    private static let links: [Int: (stays: Int, moves: Int)] = [
        1: (0, 0), 2: (0, 1), 3: (1, 9), 4: (0, 2), 5: (4, 12), 6: (0, 2), 7: (0, 3), 8: (0, 5), 9: (8, 0),
        10: (8, 6), 11: (8, 7), 12: (8, 9), 13: (8, 16), 14: (8, 17), 15: (0, 5), 16: (0, 6), 17: (0, 7),
        18: (17, 9), 19: (0, 9), 20: (0, 10), 22: (0, 12), 23: (0, 14), 24: (0, 15), 25: (0, 16), 26: (0, 17), 27: (0, 11)
    ]
    /// The seven sounds a final consonant can have when nothing links to it.
    private static let codas = ["", "k", "k", "k", "n", "n", "n", "t", "l", "k", "m", "l", "l", "l", "p", "l",
                                "m", "p", "p", "t", "t", "ng", "t", "t", "k", "t", "p", "t"]

    static func romanise(_ word: String) -> String {
        var syllables = word.unicodeScalars.map { scalar -> (onset: Int, vowel: Int, final: Int) in
            let index = Int(scalar.value) - 0xAC00
            return (index / 588, index % 588 / 28, index % 28)
        }
        var result = ""
        for i in syllables.indices {
            let current = syllables[i]
            result += current.onset == 5 && result.hasSuffix("l") ? "l" : onsets[current.onset]
            result += vowels[current.vowel]
            guard i + 1 < syllables.count else { result += codas[current.final]; continue }
            let next = syllables[i + 1]
            var final = current.final, onset = next.onset
            if onset == 11, let link = links[final] {
                final = link.stays
                onset = link.moves
                if next.vowel == 20 { onset = onset == 3 ? 12 : onset == 16 ? 14 : onset }
            } else if onset == 18, let link = links[final], let aspirated = [0: 15, 3: 16, 7: 17, 9: 16, 12: 14, 14: 14, 16: 16][link.moves] {
                // A stop followed by h becomes one aspirated consonant.
                final = link.stays
                onset = aspirated == 16 && next.vowel == 20 && link.moves == 3 ? 14 : aspirated
            } else if [6, 15, 27].contains(final) {
                if let aspirated = [0: 15, 3: 16, 12: 14, 9: 10][onset] { onset = aspirated }
                final = [6: 4, 15: 8, 27: onset == 2 ? 4 : 0][final] ?? 0
            }
            var coda = final == 9 && onset == 0 ? "l" : codas[final]
            if onset == 5 {
                // ㄹ becomes n after any final other than ㄴ or ㄹ.
                if coda == "n" { coda = "l" } else if !coda.isEmpty, coda != "l" { onset = 2 }
            } else if onset == 2, coda == "l" {
                onset = 5
            }
            if onset == 2 || onset == 6 { coda = ["k": "ng", "t": "n", "p": "m"][coda] ?? coda }
            result += coda
            syllables[i + 1].onset = onset
        }
        return result
    }
}

// MARK: - Japanese and Chinese

/// The system tokeniser finds words and their readings: romaji for Japanese, pinyin for Chinese.
private enum EastAsian {
    static func romanise(_ text: String, japanese: Bool) -> String {
        // The Chinese tokeniser misreads Traditional characters that have several readings: 銀行 as "yin hang".
        let simplified = japanese ? nil : text.applyingTransform(StringTransform("Hant-Hans"), reverse: false)
        // It also reads 妳, the feminine "you", as "nai" rather than like 你.
        let string = (simplified?.replacingOccurrences(of: "妳", with: "你") ?? text) as NSString
        let locale = Locale(identifier: japanese ? "ja" : "zh-Hans") as CFLocale
        guard let tokeniser = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: string.length),
                                                      kCFStringTokenizerUnitWordBoundary, locale) else { return text }
        var words: [String] = []
        var doubling = false
        while !CFStringTokenizerAdvanceToNextToken(tokeniser).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokeniser)
            let surface = string.substring(with: NSRange(location: range.location, length: range.length))
            let reading = CFStringTokenizerCopyCurrentTokenAttribute(tokeniser, kCFStringTokenizerAttributeLatinTranscription) as? String
            if japanese {
                // Particles are pronounced differently from their spelling, and 私 is read formally.
                let usual = ["は": "wa", "へ": "e", "を": "o", "こんにちは": "konnichiwa", "こんばんは": "konbanwa",
                             "私": "watashi"][surface]
                var word = usual ?? reading?.replacingOccurrences(of: "'", with: "")
                    .folding(options: .diacriticInsensitive, locale: nil) ?? surface
                // A small っ doubles the next consonant, even when the tokeniser splits after it.
                if doubling, let first = word.first, let last = words.popLast() {
                    word = last + (word.hasPrefix("ch") ? "t" : String(first)) + word
                }
                doubling = word.hasSuffix("~tsu")
                if doubling { word.removeLast(4) }
                words.append(word)
            } else {
                // Tone marks go; ü, which the tokeniser may write as v, stays as a different vowel.
                let plain = (reading ?? surface).decomposedStringWithCanonicalMapping.unicodeScalars
                    .filter { ![0x300, 0x301, 0x304, 0x30C].contains($0.value) }
                    .map { $0 == "v" ? "ü" : String($0) }.joined()
                words.append(plain.precomposedStringWithCanonicalMapping)
            }
        }
        return words.joined(separator: " ")
    }
}
