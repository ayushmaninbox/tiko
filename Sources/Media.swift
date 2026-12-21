import AppKit

// Music and in-app search without any AI: media keys for play/pause/skip, system volume,
// Spotify and Apple Music search links, and pressing the right "Play" button on a result.
@MainActor
enum Media {
    // MARK: Media keys (work for Spotify, Music, YouTube and most players, no permission needed)

    private static func mediaKey(_ key: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    static func playPause() { mediaKey(16) }   // NX_KEYTYPE_PLAY
    static func next() { mediaKey(17) }        // NX_KEYTYPE_NEXT
    static func previous() { mediaKey(18) }    // NX_KEYTYPE_PREVIOUS

    // MARK: Volume

    static var volume: Int? {
        NSAppleScript(source: "output volume of (get volume settings)")?.executeAndReturnError(nil).stringValue.flatMap { Int($0) }
    }

    static func setVolume(_ level: Int) {
        let clamped = max(0, min(100, level))
        _ = NSAppleScript(source: "set volume output volume \(clamped)")?.executeAndReturnError(nil)
    }

    static func setMuted(_ muted: Bool) {
        _ = NSAppleScript(source: "set volume output muted \(muted)")?.executeAndReturnError(nil)
    }

    // MARK: Ducking: music goes quiet while you talk to Tiko, then comes back

    private static var restore: Int?

    static func duck() {
        guard restore == nil, let level = volume, level > 15 else { return }
        restore = level
        setVolume(max(8, level / 4))
        Debug.log("lowered volume \(level) → \(max(8, level / 4)) while listening")
    }

    static func unduck() {
        guard let level = restore else { return }
        restore = nil
        setVolume(level)
    }

    // MARK: What's playing

    /// Spotify and Music show "Song – Artist" in their window title while playing.
    static func nowPlaying() -> String? {
        for id in ["com.spotify.client", "com.apple.Music"] {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { continue }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            let windows = Desktop.attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for window in windows {
                if let title = Desktop.attribute(window, kAXTitleAttribute) as? String,
                   !title.isEmpty, !["spotify", "spotify premium", "spotify free", "music"].contains(title.lowercased()) {
                    return "\(title) (in \(app.localizedName ?? "a music app"))"
                }
            }
        }
        return nil
    }

    // MARK: Searching inside apps

    static let searchLinks: [String: (String) -> URL?] = [
        "com.spotify.client": { query in URL(string: "spotify:search:" + (query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query)) },
        "com.apple.Music": { query in
            var parts = URLComponents(string: "music://music.apple.com/search")
            parts?.queryItems = [URLQueryItem(name: "term", value: query)]
            return parts?.url
        },
    ]

    /// Searches inside the front app (or the named one): its own search link, else its search box, else ⌘F.
    static func search(_ query: String, in appName: String? = nil) async throws -> String {
        var app = NSWorkspace.shared.frontmostApplication
        if let appName {
            guard let url = Desktop.appURL(appName) else { throw TikoError("I couldn’t find \(appName) on this Mac.") }
            app = NSWorkspace.shared.runningApplications.first { $0.bundleURL == url }
            if app == nil {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                try await Task.sleep(for: .seconds(1.5))
            }
        }
        guard let app else { throw TikoError("No app is in front to search in.") }
        let name = app.localizedName ?? "the app"
        Desktop.revealAccessibility(app)
        if let id = app.bundleIdentifier, let link = searchLinks[id]?(query) {
            guard NSWorkspace.shared.open(link) else { throw TikoError("Couldn’t open the music search.") }
            try await Task.sleep(for: .seconds(1.3))
            return "Searched \(name) for \(query)."
        }
        app.activate()
        try await Task.sleep(for: .milliseconds(350))
        let fields = Desktop.elements(limit: 120).filter { $0.role == "field" }
        if let box = fields.first(where: { $0.title.lowercased().contains("search") }) ?? fields.first {
            let center = CGPoint(x: box.frame.midX, y: box.frame.midY)
            try await Desktop.glide(to: center)
            Desktop.click(at: center)
            try await Task.sleep(for: .milliseconds(250))
        } else {
            try Desktop.key(3)          // ⌘F
            try await Task.sleep(for: .milliseconds(300))
        }
        try await Desktop.type(query)
        try Desktop.key(36, flags: [])  // Return
        return "Searched \(name) for \(query)."
    }

    /// Prefer matching Play buttons higher in the results, independent of accessibility tree order.
    static func playTarget(_ request: Spotify.Request, items: [Desktop.Element]) -> Desktop.Element? {
        let title = Spotify.normalized(request.title)
        let artist = Spotify.normalized(request.artist)
        guard !title.isEmpty else { return nil }
        let candidates = items.filter { button in
            guard button.role == "button", button.title.lowercased().hasPrefix("play ") else { return false }
            let label = Spotify.normalized(String(button.title.dropFirst(5)))
            if !artist.isEmpty {
                return label == title + " by " + artist || label == title + " " + artist ||
                    (label == title && items.contains { $0.role == "link" && Spotify.normalized($0.title) == artist &&
                        abs($0.frame.midY - button.frame.midY) < 22 })
            }
            return label == title || label.hasPrefix(title + " by ")
        }
        return candidates.min { $0.frame.midY < $1.frame.midY }
    }

    static func play(_ query: String, in appName: String = "Spotify") async throws -> String {
        try Desktop.requireControl()
        let request = Spotify.Request(query)
        let spotify = appName.lowercased() == "spotify"
        if spotify && request.top && !CGPreflightScreenCaptureAccess() {
            throw TikoError("Allow screen reading in Setup so I can verify Spotify’s top result.")
        }
        if spotify && request.top && Desktop.isFront(appName) {
            if let result = try await Spotify.playCard(request) { return result }
        }
        guard !request.search.isEmpty else { throw TikoError("I couldn’t verify the top result. Tell me the song name.") }
        _ = try await search(request.search, in: appName)
        guard Desktop.isFront(appName), let app = NSWorkspace.shared.frontmostApplication,
              !spotify || app.bundleIdentifier == Spotify.id else { throw TikoError("The music app isn’t in front.") }
        for attempt in 0..<4 {
            try await Task.sleep(for: .milliseconds(350))
            guard app.isActive else { throw CancellationError() }
            if spotify && attempt < 2, let result = try await Spotify.playCard(request) { return result }
            if request.top { continue }
            if spotify && attempt == 0 && CGPreflightScreenCaptureAccess() { continue }
            let items = Desktop.elements(limit: 400)
            if let best = playTarget(request, items: items) {
                guard app.isActive else { throw CancellationError() }
                try await Desktop.press(best, in: app)
                return "Pressed Play on \(best.title.dropFirst(5))."
            }
        }
        throw TikoError("I couldn’t verify a matching Play button for \(request.search). I left the results open.")
    }
}
