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

    /// "in 20 minutes", "in an hour", "at 5 pm" → a date.
    nonisolated static func when(_ text: String) -> Date? {
        let lower = text.lowercased()
        let words = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "ten": 10, "fifteen": 15, "twenty": 20, "thirty": 30, "half an": 30]
        if let match = lower.range(of: #"(?:in|for|of|after) (half an|an|a|one|two|three|four|five|ten|fifteen|twenty|thirty|\d+) ?(second|sec|minute|min|hour|hr)s?"#, options: .regularExpression) {
            let piece = String(lower[match]).replacingOccurrences(of: #"^(in|for|of|after) "#, with: "", options: .regularExpression)[...]
            let number = words.first { piece.hasPrefix($0.key + " ") || piece.hasPrefix($0.key) && !$0.key.allSatisfy(\.isNumber) }?.value
                ?? Int(piece.prefix { $0.isNumber }) ?? 1
            let unit: Double = piece.contains("hour") || piece.contains("hr") ? 3600 : piece.contains("sec") ? 1 : 60
            let amount = piece.hasPrefix("half an") ? 30 * 60 : Double(number) * unit
            guard amount > 0, amount <= 365 * 86400 else { return nil }
            return Date().addingTimeInterval(amount)
        }
        if let match = lower.range(of: #"at (\d{1,2})(?::(\d{2}))? ?(am|pm)?"#, options: .regularExpression) {
            let piece = lower[match].dropFirst(3)
            let digits = piece.split { !$0.isNumber }.compactMap { Int($0) }
            guard var hour = digits.first else { return nil }
            let minute = digits.count > 1 ? digits[1] : 0
            guard hour < 24, minute < 60, !(piece.contains("m") && !(1...12).contains(hour)) else { return nil }
            if piece.contains("pm") && hour < 12 { hour += 12 }
            if piece.contains("am") && hour == 12 { hour = 0 }
            var date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
            if date < Date() { date = Calendar.current.date(byAdding: .day, value: 1, to: date) ?? date }
            return date
        }
        return nil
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
