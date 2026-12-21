import Foundation

// Saved routines: when a multi-step task works, Tiko keeps the exact steps and replays them
// next time you ask the same thing, with no AI requests at all. If a step fails, the routine is
// dropped and the AI plans it fresh. Stored in ~/Library/Application Support/Tiko/routines.json.
@MainActor
enum Routines {
    struct Step: Codable, Equatable {
        let tool: String
        let arguments: [String: String]
    }

    struct Routine: Codable {
        var steps: [Step]
        var uses: Int
        var saved: Date
    }

    static let replayable: Set<String> = ["open_app", "open_url", "web_search", "click", "type_text", "press_key", "scroll", "wait", "highlight", "point"]
    private static let file = URL.applicationSupportDirectory.appending(path: "Tiko/routines.json")
    private static var cache: [String: Routine]?

    /// Same words, same routine: "Open Spotify and play lofi!" and "open spotify and play lofi" match.
    static func key(_ request: String) -> String {
        Action.plain(request).lowercased()
            .replacingOccurrences(of: #"[^a-z0-9 ]"#, with: " ", options: .regularExpression)
            .split(separator: " ").filter { !["please", "tiko", "hey", "now", "for", "me"].contains($0) }
            .joined(separator: " ")
    }

    private static func all() -> [String: Routine] {
        if let cache { return cache }
        let loaded = (try? JSONDecoder().decode([String: Routine].self, from: Data(contentsOf: file))) ?? [:]
        cache = loaded
        return loaded
    }

    private static func store(_ routines: [String: Routine]) {
        cache = routines
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(routines) { try? data.write(to: file) }
    }

    static func find(_ request: String) -> Routine? {
        // Music results change. Always resolve the current result afresh.
        guard !Listener.words(request).contains("play") else { return nil }
        return all()[key(request)]
    }

    static func save(_ request: String, steps: [Step]) {
        guard !Listener.words(request).contains("play"), steps.allSatisfy({ replayable.contains($0.tool) }) else { return }
        var useful: [Step] = []
        for step in steps where replayable.contains(step.tool) && useful.last != step { useful.append(step) }
        guard useful.count >= 2, !key(request).isEmpty else { return }
        var routines = all()
        routines[key(request)] = Routine(steps: useful, uses: 0, saved: Date())
        if routines.count > 200, let oldest = routines.min(by: { $0.value.saved < $1.value.saved })?.key { routines[oldest] = nil }
        store(routines)
        Debug.log("saved routine for “\(key(request))”: \(useful.map(\.tool))")
    }

    static func used(_ request: String) {
        var routines = all()
        routines[key(request)]?.uses += 1
        store(routines)
    }

    static func forget(_ request: String) {
        var routines = all()
        routines[key(request)] = nil
        store(routines)
    }

    static func forgetAll() { store([:]) }
}
