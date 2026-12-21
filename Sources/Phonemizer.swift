import Foundation

// Turns text into Kokoro's pronunciation symbols, so no word is ever silently skipped.
// Order: Kokoro's 178k-word dictionary, Tiko's own words, then sensible fallbacks:
// numbers become words, "OpenRouter" splits into known parts, short acronyms are spelled,
// and anything else (like "Groq") goes through simple English letter-to-sound rules.
final class Phonemizer: @unchecked Sendable {
    private var words: [String: String] = [:]
    private let allowed: Set<Unicode.Scalar>

    init(folder: URL) {
        let tokens = (try? String(contentsOf: folder.appending(path: "tokens.txt"), encoding: .utf8)) ?? ""
        var symbols = Set<Unicode.Scalar>()
        for line in tokens.split(separator: "\n", omittingEmptySubsequences: false) {
            // Lines are "<symbol> <id>"; the space symbol's line starts with a space.
            guard let last = line.lastIndex(of: " ") else { continue }
            symbols.formUnion(line[..<last].unicodeScalars)
        }
        allowed = symbols
        for file in ["lexicon-us-en.txt", "tiko-lexicon.txt"] {
            guard let text = try? String(contentsOf: folder.appending(path: file), encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2 else { continue }
                words[String(parts[0]).lowercased()] = parts[1].replacingOccurrences(of: " ", with: "")
            }
        }
    }

    var loaded: Bool { !words.isEmpty }

    /// One string of symbols per sentence-sized piece of text.
    func phonemes(_ text: String) -> String {
        var output = ""
        var pendingSpace = false
        for token in Self.tokens(text) {
            if let mark = token.first, token.count == 1, ",.!?;:—…\"()“”".contains(mark) {
                output += String(mark == "\"" || mark == "“" || mark == "”" ? "" : String(mark))
                pendingSpace = true
                continue
            }
            let sound = word(token)
            guard !sound.isEmpty else { continue }
            if pendingSpace || !output.isEmpty { output += " " }
            output += sound
            pendingSpace = false
        }
        return String(String.UnicodeScalarView(output.unicodeScalars.filter { allowed.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
    }

    static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        func flush() { if !current.isEmpty { result.append(current); current = "" } }
        for character in text.replacingOccurrences(of: "’", with: "'") {
            if character.isLetter || character.isNumber || (character == "'" && !current.isEmpty) || (character == "." && current.last?.isNumber == true) {
                current.append(character)
            } else {
                flush()
                if ",.!?;:—…\"()“”".contains(character) { result.append(String(character)) }
                else if character == "-" || character == "–" { result.append(",") }
                else if character == "&" { result.append("and") }
                else if character == "%" { result.append("percent") }
                else if character == "+" { result.append("plus") }
            }
        }
        flush()
        return result
    }

    private func word(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        if lower.isEmpty { return "" }
        if let known = words[lower] { return known }
        if lower.hasSuffix("'s"), let base = words[String(lower.dropLast(2))] { return base + "z" }
        if lower.first?.isNumber == true { return number(lower) }
        // OpenRouter → open router, ChatGPT → chat GPT
        let pieces = Self.camelParts(raw)
        if pieces.count > 1 { return pieces.map(word).joined(separator: " ") }
        // API, URL, GPT: spell short all-capital words
        if raw.count <= 4, raw == raw.uppercased(), raw.allSatisfy(\.isLetter) {
            return raw.lowercased().map { words[String($0)] ?? "" }.joined(separator: " ")
        }
        if let split = compound(lower) { return split }
        return Self.sounds(lower)
    }

    private func number(_ text: String) -> String {
        guard let value = Double(text) else { return "" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .spellOut
        formatter.locale = Locale(identifier: "en_US")
        let spoken = formatter.string(from: NSNumber(value: value)) ?? ""
        return Self.tokens(spoken).map(word).joined(separator: " ")
    }

    static func camelParts(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for character in raw {
            if character.isUppercase, let last = current.last, last.isLowercase { parts.append(current); current = "" }
            current.append(character)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// "smartwatch" → "smart" + "watch" when both halves are real words.
    private func compound(_ text: String) -> String? {
        guard text.count >= 6 else { return nil }
        for cut in stride(from: text.count - 3, through: 3, by: -1) {
            let head = String(text.prefix(cut)), tail = String(text.dropFirst(cut))
            if let first = words[head], let second = words[tail], head.count >= 3, tail.count >= 3 { return first + " " + second }
        }
        return nil
    }

    /// Basic English letter-to-sound rules for names and brand words the dictionary doesn't know.
    static func sounds(_ text: String) -> String {
        let letters = Array(text)
        var out = ""
        var index = 0
        var stressed = false
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        func vowel(_ sound: String) {
            if !stressed { out += "ˈ"; stressed = true }
            out += sound
        }
        func ahead(_ length: Int) -> String {
            String(letters[index..<min(letters.count, index + length)])
        }
        let digraphs: [(String, String, Bool)] = [
            ("tch", "ʧ", false), ("igh", "I", true), ("sch", "sk", false),
            ("ch", "ʧ", false), ("sh", "ʃ", false), ("th", "θ", false), ("ph", "f", false), ("ck", "k", false),
            ("qu", "kw", false), ("ng", "ŋ", false), ("wh", "w", false), ("gh", "ɡ", false), ("kn", "n", false),
            ("ee", "i", true), ("ea", "i", true), ("oo", "u", true), ("ai", "A", true), ("ay", "A", true),
            ("oa", "O", true), ("ou", "W", true), ("ow", "O", true), ("oi", "Y", true), ("oy", "Y", true),
            ("au", "ɔ", true), ("aw", "ɔ", true), ("ie", "i", true), ("ei", "A", true), ("ey", "A", true),
            ("ue", "u", true), ("ew", "u", true), ("ar", "ɑɹ", true), ("or", "ɔɹ", true), ("er", "ɜɹ", true),
            ("ir", "ɜɹ", true), ("ur", "ɜɹ", true),
        ]
        let single: [Character: String] = [
            "b": "b", "c": "k", "d": "d", "f": "f", "g": "ɡ", "h": "h", "j": "ʤ", "k": "k", "l": "l", "m": "m",
            "n": "n", "p": "p", "q": "k", "r": "ɹ", "s": "s", "t": "t", "v": "v", "w": "w", "x": "ks", "z": "z",
        ]
        outer: while index < letters.count {
            for (spelling, sound, isVowel) in digraphs where ahead(spelling.count) == spelling {
                if isVowel { vowel(sound) } else { out += sound }
                index += spelling.count
                continue outer
            }
            let letter = letters[index]
            let last = index == letters.count - 1
            let next = last ? nil : letters[index + 1]
            if vowels.contains(letter) {
                // silent final e ("game"), long vowel before consonant + e ("tiko" style endings keep the vowel)
                if letter == "e" && last && index > 0 { index += 1; continue }
                let magicE = index + 2 == letters.count - 1 && letters.last == "e" && !(next.map(vowels.contains) ?? true)
                switch letter {
                case "a": vowel(magicE ? "A" : last ? "ə" : "æ")
                case "e": vowel(magicE ? "i" : last ? "i" : "ɛ")
                case "i": vowel(magicE ? "I" : last ? "i" : "ɪ")
                case "o": vowel(magicE || last ? "O" : "ɑ")
                default: vowel(magicE ? "u" : last ? "u" : "ʌ")
                }
            } else if letter == "y" {
                if index == 0 { out += "j" } else { vowel(last ? "i" : "ɪ") }
            } else if letter == "c", let next, ["e", "i", "y"].contains(next) {
                out += "s"
            } else if letter == "g", let next, ["e", "i", "y"].contains(next), index > 0 {
                out += "ʤ"
            } else if let sound = single[letter] {
                if index > 0, letters[index - 1] == letter { index += 1; continue }
                out += sound
            }
            index += 1
        }
        return out
    }
}
