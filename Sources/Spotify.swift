import AppKit

/// Match visible Spotify search results locally. Coordinates here are in Cocoa points.
@MainActor
enum Spotify {
    static let id = "com.spotify.client"

    static func transport(_ phrase: String) -> String? {
        let command = normalized(phrase)
        let pause = #"(?:pause|stop)(?: (?:playing )?(?:(?:the|this|current|my) )?(?:music|song|track|playback|it))?(?: (?:on|in))?"#
        let quit = #"(?:quit|close|exit|shut down)"#
        if command.range(of: "^\(quit) (?:the )?spotify(?: app)?$", options: .regularExpression) != nil { return "spotifyQuit" }
        if command.range(of: "^\(pause) spotify(?: playback| music)?$", options: .regularExpression) != nil { return "spotifyPause" }
        if command.contains("spotify"),
           command.range(of: "^\(pause)(?: spotify)?(?: and then| and| then)? \(quit) (?:spotify|it|the app)(?: app)?$", options: .regularExpression) != nil {
            return "spotifyPauseQuit"
        }
        return nil
    }

    /// Address only the running Spotify instance. A generic media key could resume a paused track.
    static func control(_ command: String) async throws -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { return "Spotify’s already closed." }
        var paused = false
        if command != "spotifyQuit", AXIsProcessTrusted() {
            let buttons = Desktop.elements(limit: 400, in: app).filter { $0.role == "button" }
            if let pause = buttons.filter({ normalized($0.title) == "pause" }).max(by: { $0.frame.midY < $1.frame.midY }) {
                paused = AXUIElementPerformAction(pause.element, kAXPressAction as CFString) == .success
            } else if command == "spotifyPause", buttons.contains(where: { normalized($0.title) == "play" }) {
                return "Spotify’s already paused."
            }
        }
        if command == "spotifyPause" {
            guard paused else { throw TikoError("I couldn’t reach Spotify’s pause control.") }
            return "Paused Spotify."
        }
        if paused { try await Task.sleep(for: .milliseconds(180)) }
        try Task.checkCancellation()
        if !app.isTerminated && !app.terminate() { throw TikoError("Spotify didn’t accept the quit request.") }
        for _ in 0..<40 where !app.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
        guard app.isTerminated else { throw TikoError("Spotify is still open.") }
        return paused ? "Paused and closed Spotify." : "Closed Spotify."
    }

    struct Request {
        let title: String
        let artist: String
        let top: Bool
        var search: String { [title, artist].filter { !$0.isEmpty }.joined(separator: " ") }

        init(_ query: String) {
            let raw = query.replacingOccurrences(of: "+", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let direction = #"^(?:(?:the )?(?:song |track |result )?(?:on top|at the top)|(?:the )?(?:top|first) (?:result|match|song|track|one))\b[ ,:.-]*|\s+(?:on top|at the top)$"#
            let clean = raw.replacingOccurrences(of: direction, with: "", options: [.caseInsensitive, .regularExpression])
            top = clean != raw
            let words = clean.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if let by = words.range(of: " by ", options: .backwards) {
                title = String(words[..<by.lowerBound])
                artist = String(words[by.upperBound...])
            } else if let possessive = words.range(of: #"['’]s "#, options: .regularExpression) {
                title = String(words[possessive.upperBound...])
                artist = String(words[..<possessive.lowerBound])
            } else {
                title = words
                artist = ""
            }
        }
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// Check the title and the line immediately below it, avoiding the library, query field and player.
    static func heading(_ request: Request, labels: [ScreenLabel], window: CGRect) -> ScreenLabel? {
        let wanted = normalized(request.title)
        let artist = normalized(request.artist)
        let candidates = labels.filter { label in
            let r = label.rect
            guard window.contains(r), r.midY < window.maxY - 85, r.midY > window.midY,
                  r.minX > window.minX + window.width * 0.14, r.midX < window.maxX - window.width * 0.17,
                  r.height >= 14, wanted.isEmpty || normalized(label.text) == wanted else { return false }
            return labels.contains { line in
                let delta = r.midY - line.rect.midY
                guard delta > 8, delta < max(38, r.height * 2), abs(line.rect.minX - r.minX) < 45 else { return false }
                let subtitle = " " + normalized(line.text) + " "
                return (artist.isEmpty || subtitle.contains(" " + artist + " ")) &&
                    [" song ", " artist ", " album ", " playlist ", " single ", " track "].contains(where: subtitle.contains)
            }
        }
        return candidates.max { $0.rect.midY < $1.rect.midY }
    }

    /// Find a green circular control containing a dark right-facing triangle on this row.
    /// Work at one pixel per point regardless of Retina scale or display origin.
    nonisolated static func playButton(image: CGImage, screen: CGRect, window: CGRect, heading: CGRect) -> CGPoint? {
        let width = Int(screen.width), height = Int(screen.height)
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.draw(image, in: CGRect(origin: .zero, size: screen.size))
        func green(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < width, y < height else { return false }
            let offset = (y * width + x) * 4
            let g = Int(data[offset + 1])
            return g > 135 && g > Int(data[offset]) + 70 && g > Int(data[offset + 2]) + 55
        }
        let start = max(0, Int(heading.maxX - screen.minX))
        let end = min(width, Int(window.maxX - screen.minX))
        let line = Int(screen.maxY - heading.midY)
        guard end > start else { return nil }
        for y in (line - 14)...(line + 38) {
            var x = start
            while x < end {
                if !green(x, y) { x += 1; continue }
                let left = x
                while x < end && green(x, y) { x += 1 }
                // At the widest part of the circle, the triangle splits the row in two.
                guard (6...28).contains(x - left) else { continue }
                let gap = x
                while x < end && x - gap <= 30 && !green(x, y) { x += 1 }
                let right = x
                while x < end && green(x, y) { x += 1 }
                let diameter = x - left
                guard (32...74).contains(diameter), (6...28).contains(right - gap), x - right >= 5 else { continue }
                let center = left + diameter / 2
                let edge = diameter * 3 / 8
                guard !green(center, y), green(center, y - edge), green(center, y + edge),
                      !green(center - edge, y - edge), !green(center + edge, y + edge),
                      green(center + diameter / 10, y - diameter / 10),
                      green(center + diameter / 10, y + diameter / 10) else { continue }
                return CGPoint(x: screen.minX + CGFloat(center), y: screen.maxY - CGFloat(y))
            }
        }
        return nil
    }

    static func window() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == id else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let value = Desktop.attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID(),
              let rect = Desktop.frame(of: value as! AXUIElement) else { return nil }
        return Desktop.cocoaRect(rect)
    }

    static func playCard(_ request: Request) async throws -> String? {
        guard CGPreflightScreenCaptureAccess(), let bounds = window() else { return nil }
        let (image, screen) = try await Desktop.capture(at: CGPoint(x: bounds.midX, y: bounds.midY), maxSide: 4096)
        let labels = try await Desktop.recognize(image, frame: screen)
        guard let title = heading(request, labels: labels, window: bounds), window() == bounds else { return nil }
        func locate(_ frame: CGImage) -> CGPoint? {
            playButton(image: frame, screen: screen, window: bounds, heading: title.rect)
        }
        func refresh() async throws -> CGPoint? {
            try await Task.sleep(for: .milliseconds(170))
            guard window() == bounds else { throw CancellationError() }
            let (frame, display) = try await Desktop.capture(at: CGPoint(x: title.rect.midX, y: title.rect.midY), maxSide: 4096)
            guard display == screen else { return nil }
            return locate(frame)
        }
        var point = locate(image)
        if point == nil {
            // Some Spotify builds reveal the control only when hovering over the card.
            try await Desktop.glide(to: Desktop.eventPoint(title.rect))
            point = try await refresh()
        }
        guard let target = point else { throw TikoError("I found the top result but couldn’t verify its green Play button.") }
        try await Desktop.glide(to: Desktop.eventPoint(CGRect(origin: target, size: .zero)))
        guard let verified = try await refresh(), hypot(target.x - verified.x, target.y - verified.y) < 5,
              window() == bounds else { throw TikoError("Spotify changed before I could press Play.") }
        try Task.checkCancellation()
        Desktop.click(at: Desktop.eventPoint(CGRect(origin: verified, size: .zero)))
        return "Pressed Play on \(title.text)."
    }
}
