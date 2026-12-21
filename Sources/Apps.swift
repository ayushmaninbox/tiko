import AppKit

// Tiko's knowledge of your Mac: every installed app, what kind it is, and what's running.
// Used to open the right app, suggest alternatives for missing ones, and drive any app's menus.
@MainActor
enum Apps {
    struct App {
        let name: String
        let url: URL
        let bundle: String
        let kind: String
    }

    private static var cache: [App]?
    private static var cachedAt = Date.distantPast

    private static let kinds: [String: String] = [
        "public.app-category.productivity": "productivity", "public.app-category.music": "music",
        "public.app-category.developer-tools": "developer tools", "public.app-category.social-networking": "chat",
        "public.app-category.entertainment": "entertainment", "public.app-category.graphics-design": "design",
        "public.app-category.photography": "photos", "public.app-category.video": "video", "public.app-category.games": "game",
        "public.app-category.utilities": "utility", "public.app-category.business": "business", "public.app-category.education": "education",
        "public.app-category.news": "news", "public.app-category.finance": "finance", "public.app-category.lifestyle": "lifestyle",
        "public.app-category.reference": "reference", "public.app-category.weather": "weather", "public.app-category.travel": "travel",
    ]

    /// All installed apps, refreshed every few minutes.
    static var all: [App] {
        if let cache, Date().timeIntervalSince(cachedAt) < 300 { return cache }
        let browsers = Set(NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com/")!)
            .compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() })
        var found: [App] = []
        var seen = Set<String>()
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       URL.homeDirectory.appending(path: "Applications").path]
        for folder in folders {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let url = URL(fileURLWithPath: folder).appending(path: file)
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, seen.insert(id).inserted,
                      id != Bundle.main.bundleIdentifier else { continue }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? String(file.dropLast(4))
                var kind = kinds[bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String ?? ""] ?? "app"
                if browsers.contains(id.lowercased()) { kind = "browser" }
                found.append(App(name: String(file.dropLast(4)) == name ? name : String(file.dropLast(4)), url: url, bundle: id, kind: kind))
            }
        }
        cache = found.sorted { $0.name.lowercased() < $1.name.lowercased() }
        cachedAt = Date()
        return cache!
    }

    static func named(_ name: String) -> App? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        return all.first { $0.name.lowercased() == wanted }
            ?? all.first { $0.name.lowercased().replacingOccurrences(of: " ", with: "") == wanted.replacingOccurrences(of: " ", with: "") }
            ?? all.first { wanted.count >= 4 && $0.name.lowercased().contains(wanted) }
    }

    /// What kind of app a missing name probably is ("chrome" → browser), from well-known names.
    static func guessKind(_ name: String) -> String? {
        let text = name.lowercased()
        let known: [(String, [String])] = [
            ("browser", ["chrome", "firefox", "edge", "brave", "opera", "arc", "vivaldi", "comet", "safari", "browser", "duckduckgo"]),
            ("music", ["spotify", "apple music", "tidal", "deezer", "youtube music", "soundcloud"]),
            ("chat", ["whatsapp", "telegram", "discord", "slack", "messenger", "signal", "teams", "zoom"]),
            ("developer tools", ["vs code", "visual studio", "xcode", "cursor", "intellij", "pycharm", "terminal", "iterm", "ghostty", "warp"]),
            ("productivity", ["notion", "obsidian", "word", "excel", "powerpoint", "pages", "numbers", "keynote", "notes", "todoist"]),
            ("video", ["vlc", "iina", "quicktime", "netflix", "prime video"]),
        ]
        return known.first { $0.1.contains(where: text.contains) }?.0 ?? all.first { $0.name.lowercased() == text }?.kind
    }

    /// Installed apps that could stand in for a missing one.
    static func alternatives(to name: String) -> [App] {
        guard let kind = guessKind(name) else { return [] }
        return Array(all.filter { $0.kind == kind }.prefix(5))
    }

    /// A short summary for the AI: what kinds of apps exist and what's running.
    static func summary() -> String {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        let grouped = Dictionary(grouping: all.filter { $0.kind != "app" && $0.kind != "utility" }, by: \.kind)
            .map { "\($0.key): \($0.value.map(\.name).prefix(8).joined(separator: ", "))" }.sorted()
        return "Running apps: \(running.joined(separator: ", ")). Installed by kind: \(grouped.joined(separator: "; "))."
    }

    // MARK: Menus: works in almost every Mac app

    /// The front app's menu commands, as "Menu > Item" paths.
    static func menus(limit: Int = 120) -> [String] {
        guard let app = NSWorkspace.shared.frontmostApplication else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let bar = Desktop.attribute(root, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        var paths: [String] = []
        for top in (Desktop.attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() {
            let title = Desktop.attribute(top, kAXTitleAttribute) as? String ?? ""
            for menu in Desktop.attribute(top, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                for item in Desktop.attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    guard let name = Desktop.attribute(item, kAXTitleAttribute) as? String, !name.isEmpty,
                          (Desktop.attribute(item, kAXEnabledAttribute) as? Bool) ?? true else { continue }
                    paths.append("\(title) > \(name)")
                    if paths.count >= limit { return paths }
                }
            }
        }
        return paths
    }

    /// Presses a menu command like "File > New Tab" (or just "New Tab") in the front app.
    static func press(_ path: String) throws -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { throw TikoError("No app is in front.") }
        let parts = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let wanted = parts.last, !wanted.isEmpty else { throw TikoError("Which menu command?") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar = Desktop.attribute(root, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            throw TikoError("\(app.localizedName ?? "This app") has no menus I can use.")
        }
        func clean(_ text: String) -> String { text.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "") }
        for top in (Desktop.attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() {
            let title = clean(Desktop.attribute(top, kAXTitleAttribute) as? String ?? "")
            if parts.count > 1 && title != parts[0] { continue }
            for menu in Desktop.attribute(top, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                for item in Desktop.attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    let name = clean(Desktop.attribute(item, kAXTitleAttribute) as? String ?? "")
                    if name == clean(wanted) {
                        AXUIElementPerformAction(item, kAXPressAction as CFString)
                        return "Pressed \(title) > \(name) in \(app.localizedName ?? "the app")."
                    }
                }
            }
        }
        throw TikoError("No menu command called “\(parts.last ?? "")” in \(app.localizedName ?? "this app").")
    }

    // MARK: Apple Shortcuts

    static func shortcuts() -> [String] {
        let output = run("/usr/bin/shortcuts", ["list"])
        return output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    static func runShortcut(_ name: String) -> String {
        let match = shortcuts().first { $0.lowercased() == name.lowercased() } ?? shortcuts().first { $0.lowercased().contains(name.lowercased()) }
        guard let match else { return "Failed: there's no shortcut called \(name)." }
        let output = run("/usr/bin/shortcuts", ["run", match])
        return "Ran the shortcut “\(match)”." + (output.isEmpty ? "" : " It said: \(output.prefix(300))")
    }

    private static func run(_ tool: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
