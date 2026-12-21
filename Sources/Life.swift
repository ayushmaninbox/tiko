import AppKit
import EventKit

// Everyday helpers that need no AI: the morning brief, reminders and timers, reading a page aloud,
// and playing YouTube in the browser you prefer.
@MainActor
enum Life {
    // MARK: Morning brief

    static func brief() async -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        let greeting = hour < 12 ? "Good morning" : hour < 17 ? "Good afternoon" : "Good evening"
        let name = Memory.value("Name", in: "About you").map { ", \($0)" } ?? ""
        var parts = ["\(greeting)\(name)! It’s \(Date().formatted(date: .omitted, time: .shortened)) on \(Date().formatted(.dateTime.weekday(.wide).day().month(.wide)))."]
        if let battery = Desktop.status().split(separator: ",").first(where: { $0.contains("battery") }) {
            parts.append("Your \(battery.trimmingCharacters(in: .whitespaces)).")
        }
        if let weather = await weather() { parts.append(weather) }
        parts.append(await today())
        let waiting = reminders().count
        if waiting > 0 { parts.append("You have \(waiting) reminder\(waiting == 1 ? "" : "s") coming up.") }
        if let song = Media.nowPlaying() { parts.append("Playing right now: \(song).") }
        return parts.joined(separator: " ")
    }

    /// Today's calendar events. Asks for calendar access the first time.
    static func today() async -> String {
        let store = EKEventStore()
        if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            guard (try? await store.requestFullAccessToEvents()) == true else {
                return "I can’t see your calendar yet. Allow it in System Settings, Privacy, Calendars."
            }
        }
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        let events = store.events(matching: store.predicateForEvents(withStart: Date(), end: end, calendars: nil))
            .filter { !$0.isAllDay }.sorted { $0.startDate < $1.startDate }
        guard !events.isEmpty else { return "Nothing else on your calendar today." }
        let list = events.prefix(4).map { "\($0.title ?? "an event") at \($0.startDate.formatted(date: .omitted, time: .shortened))" }
        return "On your calendar: " + list.joined(separator: ", ") + "."
    }

    /// Current weather for the city in Tiko's memory, from the free Open-Meteo service (no key).
    static func weather() async -> String? {
        guard let city = Memory.value("City", in: "About you"),
              let encoded = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let lookup = URL(string: "https://geocoding-api.open-meteo.com/v1/search?count=1&name=\(encoded)"),
              let (data, _) = try? await URLSession.shared.data(from: lookup),
              let place = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["results"] as? [[String: Any]])?.first,
              let latitude = place["latitude"] as? Double, let longitude = place["longitude"] as? Double,
              let forecast = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(latitude)&longitude=\(longitude)&current=temperature_2m,weather_code"),
              let (body, _) = try? await URLSession.shared.data(from: forecast),
              let current = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["current"] as? [String: Any],
              let temperature = current["temperature_2m"] as? Double else { return nil }
        let code = current["weather_code"] as? Int ?? 0
        let sky = code == 0 ? "clear" : code < 4 ? "partly cloudy" : code < 50 ? "foggy" : code < 70 ? "rainy" : code < 80 ? "snowy" : "stormy"
        return "It’s \(Int(temperature.rounded())) degrees and \(sky) in \(city)."
    }

    // MARK: Reminders and timers

    struct Reminder: Codable, Identifiable {
        let id: UUID
        init(when: Date, text: String) {
            id = UUID()
            self.when = when
            self.text = text
        }

        // Preserve timers from builds that used the deadline as the identifier.
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            when = try values.decode(Date.self, forKey: .when)
            text = try values.decode(String.self, forKey: .text)
        }

        let when: Date
        let text: String
    }

    static func reminders() -> [Reminder] {
        guard let data = UserDefaults.standard.data(forKey: "reminders"),
              let saved = try? JSONDecoder().decode([Reminder].self, from: data) else { return [] }
        return saved.sorted { $0.when < $1.when }
    }

    static func store(_ list: [Reminder]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: "reminders")
    }

    private nonisolated static let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "fifteen": 15,
        "twenty": 20, "thirty": 30, "forty": 40, "forty five": 45, "sixty": 60]
    private nonisolated static let relative = #"\b(?:(?:in|for|of|after)\s+)?(half an|an?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty five|forty|sixty|\d+)[ -]?(second|sec|minute|min|hour|hr)s?\b"#
    private nonisolated static let absolute = #"\b(?:at|for)\s+(\d{1,2})(?::(\d{2}))?\s*([ap]\.?m\.?)?(?![\w:])"#

    /// Share the exact matched time range between scheduling and extracting the spoken task.
    nonisolated static func timeMatch(_ text: String) -> (Date, Range<String.Index>)? {
        for pattern in [relative, absolute] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let hit = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(hit.range, in: text) else { continue }
            func group(_ n: Int) -> String {
                guard let value = Range(hit.range(at: n), in: text) else { return "" }
                return text[value].lowercased()
            }
            if pattern == relative {
                let value = group(1)
                let unit = group(2)
                guard let number = numbers[value] ?? Int(value) ?? (value == "half an" ? 1 : nil) else { return nil }
                let seconds = Double(number) * (unit.hasPrefix("h") ? 3600 : unit.hasPrefix("m") ? 60 : 1)
                    * (value == "half an" ? 0.5 : 1)
                guard seconds > 0 && seconds <= 365 * 86400 else { return nil }
                return (Date().addingTimeInterval(seconds), range)
            }
            let minute = Int(group(2)) ?? 0
            let period = group(3)
            guard var hour = Int(group(1)), hour < 24, minute < 60, period.isEmpty || (1...12).contains(hour) else { return nil }
            if !period.isEmpty { hour = hour % 12 + (period.hasPrefix("p") ? 12 : 0) }
            guard let date = Calendar.current.nextDate(after: Date(), matching: DateComponents(hour: hour, minute: minute, second: 0),
                                                        matchingPolicy: .nextTime) else { return nil }
            return (date, range)
        }
        return nil
    }

    nonisolated static func when(_ text: String) -> Date? { timeMatch(text)?.0 }

    nonisolated static func reminderNote(_ text: String) -> String {
        var task = text
        if let (_, range) = timeMatch(task) { task.replaceSubrange(range, with: " ") }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.!?:;"))
        task = task.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: trim)
        for pattern in [
            #"^(?:please )?(?:(?:add|set up|set|make|create|start|put|give)(?: me)? )?(?:a |an |the )?(?:reminder|timer|alarm)\b"#,
            #"^(?:and )?(?:(?:tell|remind|alert|notify) me|say)\b"#,
            #"^(?:to|that|about|saying|for|called|named)\b"#
        ] {
            task = task.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive]).trimmingCharacters(in: trim)
        }
        return task
    }

    nonisolated static func announcement(_ task: String) -> String {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Time’s up!" }
        let first = text.split(separator: " ").first?.lowercased() ?? ""
        if ["you", "your", "the", "it", "it’s", "it's", "we", "i", "there"].contains(first) { return "Hey, \(text)." }
        return "Hey, time to \(text)."
    }

    // MARK: Reading aloud

    /// The readable text of the front window, top to bottom, without menus, buttons and other short bits.
    static func readable() async throws -> String {
        let labels = try await Desktop.read()
        var window = NSScreen.main?.frame ?? .zero
        if let app = NSWorkspace.shared.frontmostApplication {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            if let focused = Desktop.attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID(),
               let frame = Desktop.frame(of: focused as! AXUIElement) { window = Desktop.cocoaRect(frame) }
        }
        let content = window.insetBy(dx: 0, dy: 0).divided(atDistance: window.height * 0.12, from: .maxYEdge).remainder
        let text = labels
            .filter { content.intersects($0.rect) && $0.text.split(separator: " ").count >= 4 }
            .sorted { abs($0.rect.maxY - $1.rect.maxY) > 6 ? $0.rect.maxY > $1.rect.maxY : $0.rect.minX < $1.rect.minX }
            .map(\.text)
            .joined(separator: " ")
        return String(text.prefix(3000))
    }

    // MARK: YouTube in your browser

    static func youtube(_ query: String, in browser: String?) async throws -> String {
        var parts = URLComponents(string: "https://www.youtube.com/results")!
        parts.queryItems = [URLQueryItem(name: "search_query", value: query)]
        try await Desktop.visit(parts.url!.absoluteString, app: browser)
        let words = Set(Listener.words(query).filter { $0.count > 2 })
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(500))
            let links = Desktop.elements(limit: 250).filter { $0.role == "link" && $0.title.count > 15 && $0.frame.minY > 160 }
                .filter { !["shorts", "sign in", "youtube home", "filters"].contains(where: $0.title.lowercased().contains) }
            let best = links.max { a, b in
                Set(Listener.words(a.title)).intersection(words).count < Set(Listener.words(b.title)).intersection(words).count
            }
            if let best {
                let center = CGPoint(x: best.frame.midX, y: best.frame.midY)
                try await Desktop.glide(to: center)
                try await Task.sleep(for: .milliseconds(120))
                Desktop.click(at: center)
                return "Playing “\(best.title.prefix(70))” on YouTube."
            }
        }
        return "Here are the YouTube results for \(query)."
    }
}
