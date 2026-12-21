import AppKit

// Tiko's memory about you, kept as a readable Markdown file like ChatGPT's or Claude's memory:
// ~/Library/Application Support/Tiko/memory.md. It grows one line at a time as you tell Tiko things
// ("my mom is saved as Mummy on WhatsApp", "I use Comet") and as Tiko notices your habits.
// Every request includes it, so Tiko picks the right app and the right person without asking.
@MainActor
enum Memory {
    static let file = URL.applicationSupportDirectory.appending(path: "Tiko/memory.md")
    static let sections = ["About you", "Apps you prefer", "People", "Habits", "Notes"]

    private static let seed = """
    # What Tiko knows about you

    Tiko adds to this file as you talk. You can edit it any time; Tiko reads it before every request.

    ## About you

    ## Apps you prefer
    - Music: Spotify
    - Videos and YouTube: Comet
    - Browser: Comet (use Safari only when asked)
    - Messages: WhatsApp
    - Email: Gmail in Comet (not the Mail app)

    ## People

    ## Habits

    ## Notes

    """

    static var text: String {
        if let saved = try? String(contentsOf: file, encoding: .utf8), !saved.isEmpty { return saved }
        write(seed)
        return seed
    }

    private static func write(_ content: String) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? content.write(to: file, atomically: true, encoding: .utf8)
    }

    /// The memory for the AI's prompt (the parts that carry facts).
    static var prompt: String {
        let lines = text.split(separator: "\n").filter { $0.hasPrefix("- ") || $0.hasPrefix("## ") }
        return "What Tiko remembers about the user (follow these preferences unless the user says otherwise):\n" + lines.joined(separator: "\n")
    }

    /// "- Key: value" lines inside a section.
    static func value(_ key: String, in section: String = "Apps you prefer") -> String? {
        lines(in: section).first { $0.lowercased().hasPrefix("- \(key.lowercased()):") }
            .map { String($0.dropFirst(key.count + 3)).trimmingCharacters(in: .whitespaces) }
    }

    /// The app name from a preference like "Comet (use Safari only when asked)".
    static func app(_ key: String) -> String? {
        guard let raw = value(key) else { return nil }
        for app in Apps.all where raw.lowercased().hasPrefix(app.name.lowercased()) { return app.name }
        return raw.split(separator: " ").first.map(String.init)
    }

    static func lines(in section: String) -> [String] {
        var inside = false
        var found: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("## ") { inside = line.dropFirst(3).lowercased() == section.lowercased(); continue }
            if inside && line.hasPrefix("- ") { found.append(line) }
        }
        return found
    }

    /// Adds a line to a section. A "Key: value" line replaces the earlier value for that key.
    static func add(_ entry: String, to section: String) {
        var lines = text.components(separatedBy: "\n")
        let line = "- " + entry.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = entry.split(separator: ":", maxSplits: 1)
        let key = parts.count == 2 ? "- " + parts[0].lowercased() + ":" : nil
        guard let start = lines.firstIndex(where: { $0.lowercased() == "## " + section.lowercased() }) else {
            lines += ["", "## " + section, line]
            write(lines.joined(separator: "\n"))
            return
        }
        var end = start + 1
        while end < lines.count && !lines[end].hasPrefix("## ") { end += 1 }
        let range = (start + 1)..<end
        if range.contains(where: { lines[$0].lowercased() == line.lowercased() }) { return }
        if let key, let index = range.first(where: { lines[$0].lowercased().hasPrefix(key) }) {
            lines[index] = line
        } else {
            let last = range.last(where: { lines[$0].hasPrefix("- ") }) ?? start
            lines.insert(line, at: last + 1)
        }
        write(lines.joined(separator: "\n"))
        Debug.log("memory: \(section) ← \(entry)")
    }

    static func forget(_ phrase: String) -> Int {
        let needle = phrase.lowercased()
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false).filter {
            !($0.hasPrefix("- ") && $0.lowercased().contains(needle))
        }
        let removed = text.split(separator: "\n", omittingEmptySubsequences: false).count - kept.count
        write(kept.joined(separator: "\n"))
        return removed
    }

    static func reset() { write(seed) }

    static func open() { NSWorkspace.shared.open(file) }

    /// Picks up facts from what you say. Returns a short acknowledgement if something was learned.
    static func learn(from said: String) -> String? {
        let text = said.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<found.numberOfRanges).map { found.range(at: $0).location == NSNotFound ? "" : String(text[Range(found.range(at: $0), in: text)!]) }
        }
        if let parts = match(#"^(?:my name is|call me)\s+(.+)$"#) {
            add("Name: \(parts[0].capitalized)", to: "About you")
            return "Nice to meet you, \(parts[0].capitalized). I’ll remember that."
        }
        if let parts = match(#"^i (?:live|stay) in\s+(.+)$"#) {
            add("City: \(parts[0].capitalized)", to: "About you")
            return "Got it, you’re in \(parts[0].capitalized)."
        }
        // "my mom is saved as Mummy on WhatsApp", "my mom's WhatsApp is Mummy"
        if let parts = match(#"^my ([a-z ]{2,20}?)(?:'s)? (?:whatsapp|contact|chat|number)? ?(?:is )?(?:saved |named |called )?(?:as )?["“]?([^"”]+?)["”]?(?: on (whatsapp|messages|telegram|instagram))?$"#),
           parts[0].split(separator: " ").count <= 3, !parts[1].isEmpty, text.lowercased().contains(" is ") || text.lowercased().contains(" saved ") {
            let person = parts[0].capitalized
            let app = parts[2].isEmpty ? (value("Messages") ?? "WhatsApp") : parts[2].capitalized
            add("\(person): “\(parts[1])” on \(app)", to: "People")
            return "Okay, \(person) is “\(parts[1])” on \(app). I’ll use that."
        }
        // "use Comet for YouTube", "I prefer Apple Music for music"
        if let parts = match(#"^(?:i )?(?:always )?(?:use|prefer)\s+([a-z0-9 .]+?)\s+for\s+(.+)$"#), let app = Apps.named(parts[0]) {
            let topic = parts[1].lowercased()
            let key = topic.contains("music") || topic.contains("song") ? "Music"
                : topic.contains("video") || topic.contains("youtube") ? "Videos and YouTube"
                : topic.contains("mail") ? "Email" : topic.contains("messag") || topic.contains("text") ? "Messages"
                : topic.contains("brows") || topic.contains("web") ? "Browser" : topic.capitalized
            add("\(key): \(app.name)", to: "Apps you prefer")
            return "Noted: \(app.name) for \(topic)."
        }
        if let parts = match(#"^i (?:like|love|enjoy)\s+(.+)$"#) {
            add("Likes \(parts[0])", to: "About you")
            return "I’ll remember you like \(parts[0])."
        }
        return nil
    }

    // MARK: Habits Tiko notices

    /// Counts which app you pick for a kind of task; after a few times it becomes your preference.
    static func noticed(_ app: String, for key: String) {
        let defaultsKey = "habit.\(key).\(app)"
        let count = UserDefaults.standard.integer(forKey: defaultsKey) + 1
        UserDefaults.standard.set(count, forKey: defaultsKey)
        if count == 3, value(key) == nil || self.app(key) != app {
            add("\(key): \(app) (you chose it \(count) times)", to: "Apps you prefer")
        }
    }

    /// The browser to use: your preference, else the one you use most, else the system default.
    static var browser: String? {
        if let preferred = app("Browser"), Apps.named(preferred) != nil { return preferred }
        return nil
    }
}
