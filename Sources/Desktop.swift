import AppKit
import IOKit.ps
import ScreenCaptureKit
import Vision

struct ScreenLabel {
    let text: String
    let rect: CGRect
}

@MainActor
enum Desktop {
    // Adapted from Clicky’s CompanionScreenCaptureUtility. Capture only the
    // pointer display and pass CGImage straight to Vision, without JPEG encoding.
    static func read() async throws -> [ScreenLabel] {
        let (image, frame) = try await capture()
        return try await recognize(image, frame: frame)
    }

    /// A picture of the screen under the pointer (Tiko's own windows left out), and that screen's frame.
    static func capture(at point: CGPoint? = nil, maxSide: CGFloat = 2560) async throws -> (CGImage, CGRect) {
        guard CGPreflightScreenCaptureAccess() else {
            throw TikoError("Enable Screen Recording in setup, then reopen Tiko.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mouse = point ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == id }) else {
            throw TikoError("I couldn’t find the active display.")
        }
        let ownAppWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownAppWindows)
        let configuration = SCStreamConfiguration()
        let frame = screen.frame
        let scale = min(2, maxSide / max(frame.width, frame.height))
        configuration.width = Int(frame.width * scale)
        configuration.height = Int(frame.height * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return (image, frame)
    }

    /// The screen as a small JPEG for sending to a vision model.
    static func snapshotJPEG() async throws -> (Data, CGRect) {
        let (image, frame) = try await capture(maxSide: 1280)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else {
            throw TikoError("Couldn’t take a picture of the screen.")
        }
        return (data, frame)
    }

    nonisolated static func recognize(_ image: CGImage, frame: CGRect) async throws -> [ScreenLabel] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { item in
            guard let candidate = item.topCandidates(1).first, candidate.confidence > 0.32 else { return nil }
            let bounds = VNImageRectForNormalizedRect(item.boundingBox, Int(frame.width), Int(frame.height))
            return ScreenLabel(text: candidate.string, rect: bounds.offsetBy(dx: frame.minX, dy: frame.minY))
        }
    }

    static func locate(_ name: String, exact: Bool = false) async throws -> ScreenLabel {
        let labels = try await read()
        let matches = labels.filter { $0.text.localizedCaseInsensitiveCompare(name) == .orderedSame }
        let results = matches.isEmpty && !exact ? labels.filter { $0.text.localizedCaseInsensitiveContains(name) } : matches
        guard results.count == 1, let result = results.first else {
            throw TikoError(results.isEmpty ? "I couldn’t find “\(name)” on this display." : "I see several matches. Try a more specific label.")
        }
        return result
    }

    static func requireControl() throws {
        if !AXIsProcessTrusted() { throw TikoError("Allow Tiko in Accessibility to control apps.") }
    }

    /// Center of a screen-text rect (bottom-left origin) in event coordinates (top-left origin).
    static func eventPoint(_ rect: CGRect) -> CGPoint {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: rect.midX, y: top - rect.midY)
    }

    /// Converts an Accessibility frame (top-left origin) to a Cocoa rect for the overlay.
    static func cocoaRect(_ rect: CGRect) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Moves the real pointer along a gentle eased arc, so you can see where Tiko is going.
    static func glide(to target: CGPoint) async throws {
        try requireControl()
        Pointer.shared.show()
        let start = CGEvent(source: nil)?.location ?? target
        Pointer.shared.gliding = true
        Pointer.shared.path = (Pointer.cocoa(start), Pointer.cocoa(target))
        defer { Pointer.shared.gliding = false; Pointer.shared.moved(to: target) }
        let dx = target.x - start.x, dy = target.y - start.y
        let distance = hypot(dx, dy)
        let steps = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : max(10, min(40, Int(distance / 22)))
        for step in 1...steps {
            try Task.checkCancellation()
            guard Pointer.shared.riding else { throw CancellationError() }
            let t = Double(step) / Double(steps)
            let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            let bend = sin(t * .pi) * 0.07
            let point = CGPoint(x: start.x + dx * eased - dy * bend, y: start.y + dy * eased + dx * bend)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            Pointer.shared.moved(to: point)
            try await Task.sleep(for: .milliseconds(11))
        }
        Debug.log("pointer moved to \(Int(target.x)),\(Int(target.y))")
    }

    static func click(at point: CGPoint) {
        Pointer.shared.tap()
        for eventType in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    static func click(_ label: ScreenLabel) async throws {
        let point = eventPoint(label.rect)
        try await glide(to: point)
        try await Task.sleep(for: .milliseconds(120))
        click(at: point)
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private static func isText(_ element: AXUIElement) -> Bool {
        textRoles.contains(attribute(element, kAXRoleAttribute) as? String ?? "")
    }

    static func isSecure(_ element: AXUIElement) -> Bool {
        attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    /// Where typing will land: the text cursor if the app reports it, else the visible middle of the field.
    static func aim(_ element: AXUIElement, frame: CGRect, app: NSRunningApplication) -> CGPoint {
        var visible = frame
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if let window = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID(),
           let windowFrame = Desktop.frame(of: window as! AXUIElement) {
            let clipped = frame.intersection(windowFrame)
            if !clipped.isNull && clipped.width > 4 && clipped.height > 4 { visible = clipped }
        }
        if let range = attribute(element, kAXSelectedTextRangeAttribute) {
            var bounds: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds) == .success,
               let bounds, CFGetTypeID(bounds) == AXValueGetTypeID() {
                var caret = CGRect.zero
                AXValueGetValue(bounds as! AXValue, .cgRect, &caret)
                let point = CGPoint(x: caret.maxX + 3, y: caret.midY)
                if caret.height > 2 && visible.insetBy(dx: -2, dy: -2).contains(point) { return point }
            }
        }
        return CGPoint(x: visible.midX, y: visible.minY + min(visible.height / 2, 24))
    }

    /// The text box to type into: the focused one, or else the first visible one in the front window.
    static func textTarget(_ app: NSRunningApplication) -> (element: AXUIElement, frame: CGRect, focused: Bool)? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if let focused = attribute(root, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let element = focused as! AXUIElement
            if isText(element), let frame = frame(of: element) { return (element, frame, true) }
        }
        guard let window = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var queue = [window as! AXUIElement]
        var visited = 0
        while !queue.isEmpty && visited < 2500 {
            let element = queue.removeFirst()
            visited += 1
            if isText(element), !isSecure(element), let frame = frame(of: element), frame.width > 30, frame.height > 12 {
                return (element, frame, false)
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] { queue += children }
        }
        return nil
    }

    /// Refuses to send keys when a password field or a system security prompt has keyboard focus,
    /// so Tiko's typing or Return can never land in a password box by accident.
    static func guardFocus() throws {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        guard let focused = attribute(system, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return }
        let element = focused as! AXUIElement
        if isSecure(element) { throw TikoError("A password box has focus, so I stopped. Please fill that part in yourself.") }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let owner = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let guarded = ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent", "com.apple.coreservices.uiagent",
                       "com.apple.Passwords", "com.apple.keychainaccess", "com.apple.systempreferences.PasswordsSettings"]
        if guarded.contains(owner) || owner.lowercased().contains("password") {
            throw TikoError("A system password prompt is open, so I stopped typing. Please handle it yourself, then ask me again.")
        }
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags = .maskCommand, text: String? = nil) throws {
        try requireControl()
        try guardFocus()
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
                throw TikoError("Couldn’t send keystrokes.")
            }
            event.flags = flags
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.post(tap: .cghidEventTap)
        }
    }

    /// True when the text cursor sits right after a letter or punctuation, so new words need a space.
    static func needsSpace(_ element: AXUIElement) -> Bool {
        guard let value = attribute(element, kAXValueAttribute) as? String, let range = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(range) == AXValueGetTypeID() else { return false }
        var selection = CFRange()
        AXValueGetValue(range as! AXValue, .cfRange, &selection)
        let text = value as NSString
        guard selection.location > 0, selection.location <= text.length else { return false }
        let previous = text.substring(with: NSRange(location: selection.location - 1, length: 1))
        return previous.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    static func type(_ text: String, onTarget: (CGRect) -> Void = { _ in }) async throws {
        try requireControl()
        let app = NSWorkspace.shared.frontmostApplication
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw TikoError("Focus a text field in another app first.")
        }
        var text = text
        if let target = textTarget(app) {
            if isSecure(target.element) { throw TikoError("This is a password field.") }
            if target.focused && needsSpace(target.element) && !(text.first?.isPunctuation ?? false) { text = " " + text }
            onTarget(cocoaRect(target.frame))
            let point = target.focused ? aim(target.element, frame: target.frame, app: app)
                                       : CGPoint(x: target.frame.midX, y: target.frame.midY)
            try await glide(to: point)
            if !target.focused {
                try await Task.sleep(for: .milliseconds(120))
                click(at: point)
                try await Task.sleep(for: .milliseconds(180))
            }
        }
        for character in text.prefix(1500) {
            try Task.checkCancellation()
            guard NSWorkspace.shared.frontmostApplication == app else { throw TikoError("Focus changed. Typing stopped.") }
            try key(0, flags: [], text: String(character))
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func open(_ name: String) async throws {
        let workspace = NSWorkspace.shared
        let key = name.lowercased()
        let folders: [String: URL] = ["downloads": .downloadsDirectory, "documents": .documentsDirectory,
                                      "desktop": .desktopDirectory, "home": .homeDirectory]
        if let folder = folders[key], workspace.open(folder) { return }
        let aliases = ["chrome": "Google Chrome", "visual studio code": "Visual Studio Code",
                       "vs code": "Visual Studio Code", "settings": "System Settings", "text edit": "TextEdit",
                       "sophari": "Safari", "safari browser": "Safari", "the calculator": "Calculator"]
        let title = aliases[key] ?? name
        guard let url = appURL(title) else { throw TikoError("I couldn’t find an app named \(title).") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await workspace.openApplication(at: url, configuration: configuration)
    }

    /// Finds an installed app by name, also loosely (e.g. "chrome" → Google Chrome).
    static func appURL(_ name: String) -> URL? {
        if let app = Apps.named(name) { return app.url }
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == wanted })?.bundleURL {
            return running
        }
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       "/System/Library/CoreServices", URL.homeDirectory.appending(path: "Applications").path]
        var loose: URL?
        for folder in folders {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasSuffix(".app") {
                let app = file.dropLast(4).lowercased()
                if app == wanted { return URL(fileURLWithPath: folder).appending(path: file) }
                if loose == nil && wanted.count >= 3 && app.contains(wanted) { loose = URL(fileURLWithPath: folder).appending(path: file) }
            }
        }
        return loose
    }

    /// Well-known sites people ask for by name.
    static let sites: [String: String] = [
        "youtube": "https://www.youtube.com/", "gmail": "https://mail.google.com/", "google": "https://www.google.com/",
        "github": "https://github.com/", "twitter": "https://x.com/", "x": "https://x.com/", "instagram": "https://www.instagram.com/",
        "facebook": "https://www.facebook.com/", "linkedin": "https://www.linkedin.com/", "reddit": "https://www.reddit.com/",
        "netflix": "https://www.netflix.com/", "amazon": "https://www.amazon.in/", "chatgpt": "https://chatgpt.com/",
        "google drive": "https://drive.google.com/", "google docs": "https://docs.google.com/", "google calendar": "https://calendar.google.com/",
        "maps": "https://maps.google.com/", "wikipedia": "https://www.wikipedia.org/", "forke": "https://forke.space/",
    ]

    /// "youtube" → https://www.youtube.com/, "forke.space" → https://forke.space/
    static func site(_ name: String) -> String? {
        let key = name.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"^(the )|( website| site| dot com)$"#, with: "", options: .regularExpression)
        if let known = sites[key] { return known }
        if key.contains("."), !key.contains(" ") { return key.hasPrefix("http") ? key : "https://" + key + (key.contains("/") ? "" : "/") }
        return nil
    }

    static func openURL(_ text: String, app: String? = nil) async throws {
        var raw = text.trimmingCharacters(in: .whitespaces)
        if !raw.contains("://") { raw = "https://" + raw }
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw TikoError("That doesn’t look like a web address.")
        }
        if let app, let browser = appURL(app) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: configuration)
        } else if !NSWorkspace.shared.open(url) {
            throw TikoError("Couldn’t open your browser.")
        }
    }

    /// What the user is looking at: the front app, its window title and, for browsers, the page address.
    static func context() -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "no app is in front." }
        var parts = ["front app \(app.localizedName ?? "unknown")"]
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if let window = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
            let element = window as! AXUIElement
            if let title = attribute(element, kAXTitleAttribute) as? String, !title.isEmpty { parts.append("window “\(title.prefix(160))”") }
            if let document = attribute(element, kAXDocumentAttribute) as? String, !document.isEmpty { parts.append("address \(document.prefix(200))") }
        }
        parts.append("time \(Date().formatted(date: .abbreviated, time: .shortened))")
        return parts.joined(separator: ", ") + "."
    }

    struct Element {
        let role: String
        let title: String
        let frame: CGRect   // event coordinates, top-left origin
        let element: AXUIElement
    }

    private static let clickable: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "field", "AXSearchField": "field", "AXTextArea": "field",
        "AXComboBox": "field", "AXCheckBox": "checkbox", "AXRadioButton": "option", "AXPopUpButton": "menu",
        "AXMenuButton": "menu", "AXTab": "tab", "AXMenuItem": "menu item", "AXDisclosureTriangle": "toggle",
    ]

    /// Everything you could click in the front window, with names, read from Accessibility like VoiceOver does.
    /// Web-based apps (Spotify, Comet, Chrome, Slack, Discord, VS Code…) hide their buttons from
    /// accessibility unless an assistive app asks. This asks, once per app launch.
    private static var opened = Set<pid_t>()

    static func revealAccessibility(_ app: NSRunningApplication) {
        guard opened.insert(app.processIdentifier).inserted else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.25)   // the app builds its accessibility tree
    }

    static func elements(limit: Int = 90) -> [Element] {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return [] }
        revealAccessibility(app)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let window = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return [] }
        let windowElement = window as! AXUIElement
        let visible = frame(of: windowElement) ?? .infinite
        var found: [Element] = []
        var seen = Set<String>()
        var queue = [windowElement]
        var visited = 0
        let started = Date()
        while !queue.isEmpty && visited < 3500 && found.count < limit && Date().timeIntervalSince(started) < 1.5 {
            let element = queue.removeFirst()
            visited += 1
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if let kind = clickable[role], let box = frame(of: element), box.width > 4, box.height > 4, visible.intersects(box) {
                let name = label(of: element)
                if !name.isEmpty, seen.insert("\(kind)|\(name)|\(box.midX)|\(box.midY)").inserted {
                    found.append(Element(role: kind, title: name, frame: box, element: element))
                }
                if role != "AXTextArea" && role != "AXComboBox" { /* children of controls rarely add anything */ }
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] { queue += children }
        }
        return found
    }

    private static func label(of element: AXUIElement) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            if let text = attribute(element, key) as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            }
        }
        if let value = attribute(element, kAXValueAttribute) as? String, !value.isEmpty, (attribute(element, kAXRoleAttribute) as? String) != "AXTextArea" {
            return String(value.prefix(80))
        }
        // Web links often keep their words in a child text element.
        if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
            let words = children.prefix(4).compactMap { attribute($0, kAXValueAttribute) as? String ?? attribute($0, kAXTitleAttribute) as? String }
            return String(words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        }
        return ""
    }

    /// "the back to forke space link" → "back to forke space"
    static func cleanLabel(_ name: String) -> String {
        var words = name.lowercased().split(separator: " ").map(String.init)
        while let first = words.first, ["the", "a", "an", "that", "this"].contains(first) { words.removeFirst() }
        while let last = words.last, ["link", "button", "tab", "field", "box", "icon", "option", "menu", "text"].contains(last) { words.removeLast() }
        return words.joined(separator: " ")
    }

    /// Presses an item the way VoiceOver does, which works even for buttons that only appear on hover.
    /// The pointer still glides there so you can see what's happening.
    static func press(_ item: Element, in app: NSRunningApplication? = nil) async throws {
        let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
        try await glide(to: center)
        try await Task.sleep(for: .milliseconds(120))
        if let app, !app.isActive || frame(of: item.element) != item.frame { throw CancellationError() }
        Pointer.shared.tap()
        if AXUIElementPerformAction(item.element, kAXPressAction as CFString) != .success {
            if app != nil { throw TikoError("The music app didn’t accept Play.") }
            click(at: center)
        }
    }

    /// Finds a clickable thing by name: exact match first, then the closest containing match.
    static func find(_ name: String) -> Element? {
        func plain(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: #"[^a-z0-9 ]"#, with: " ", options: .regularExpression)
                .split(separator: " ").joined(separator: " ")
        }
        let wanted = plain(name)
        guard !wanted.isEmpty else { return nil }
        let all = elements(limit: 250)
        if let exact = all.first(where: { plain($0.title) == wanted })
            ?? all.filter({ plain($0.title).contains(wanted) }).min(by: { $0.title.count < $1.title.count }) { return exact }
        return all.first { $0.title.lowercased() == wanted }
            ?? all.filter { $0.title.lowercased().contains(wanted) }.min { $0.title.count < $1.title.count }
            ?? all.filter { wanted.contains($0.title.lowercased()) && $0.title.count >= 3 }.max { $0.title.count < $1.title.count }
    }

    static let browsers = ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox",
                           "com.brave.Browser", "com.microsoft.edgemac", "ai.perplexity.comet", "com.operasoftware.Opera"]

    /// Hand exact URLs directly to the browser so history cannot substitute a different page.
    static func visit(_ address: String, app: String? = nil) async throws {
        if let url = URL(string: address), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil {
            let before = windowTitle()
            try await openURL(address, app: app ?? Memory.browser)
            if AXIsProcessTrusted() {
                for _ in 0..<12 {
                    try await Task.sleep(for: .milliseconds(200))
                    if let now = windowTitle(), now != before, !now.isEmpty { break }
                }
            }
            return
        }
        try requireControl()
        let workspace = NSWorkspace.shared
        var browser = workspace.frontmostApplication.flatMap { browsers.contains($0.bundleIdentifier ?? "") ? $0 : nil }
        if let app, let url = appURL(app), browser?.bundleURL != url {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            browser = try await workspace.openApplication(at: url, configuration: configuration)
        } else if browser == nil, let url = Memory.browser.flatMap(appURL) ?? workspace.urlForApplication(toOpen: URL(string: "https://example.com")!) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            browser = try await workspace.openApplication(at: url, configuration: configuration)
        }
        guard let browser else { throw TikoError("I couldn’t find a browser.") }
        browser.activate()
        try await Task.sleep(for: .milliseconds(500))
        if browser.isActive == false { try await Task.sleep(for: .milliseconds(400)) }
        try key(37)                     // ⌘L focuses the address bar
        try await Task.sleep(for: .milliseconds(250))
        let before = windowTitle()
        try await type(address)
        try await Task.sleep(for: .milliseconds(200))
        // Browsers fill in a remembered page from history as selected text after what you typed
        // (youtube.com/watch?v=…). Forward-delete removes that suggestion so the exact site opens.
        try key(117, flags: [])         // ⌦ forward delete
        try await Task.sleep(for: .milliseconds(80))
        try key(36, flags: [])          // Return
        // Wait until the page has actually changed (up to 5 s), so nobody thinks it didn't work.
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(200))
            if let now = windowTitle(), now != before, !now.isEmpty, !now.lowercased().contains("loading") { break }
        }
        try await Task.sleep(for: .milliseconds(400))
    }

    static func windowTitle() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.3)
        guard let window = attribute(root, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return attribute(window as! AXUIElement, kAXTitleAttribute) as? String
    }

    /// Facts read from the Mac itself, so Tiko never has to guess them.
    static func status() -> String {
        var facts: [String] = []
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let list = info.flatMap { IOPSCopyPowerSourcesList($0)?.takeRetainedValue() as? [CFTypeRef] } ?? []
        for source in list {
            guard let info, let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let now = details[kIOPSCurrentCapacityKey] as? Int, let max = details[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let charging = details[kIOPSIsChargingKey] as? Bool ?? false
            let plugged = (details[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            facts.append("battery \(now * 100 / max)%" + (charging ? ", charging" : plugged ? ", plugged in" : ", on battery"))
        }
        if facts.isEmpty { facts.append("no battery (desktop Mac)") }
        facts.append("time \(Date().formatted(date: .complete, time: .shortened))")
        if let free = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            facts.append("free storage \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))")
        }
        if let script = NSAppleScript(source: "output volume of (get volume settings)"), let volume = script.executeAndReturnError(nil).stringValue {
            facts.append("volume \(volume)%")
        }
        facts.append("front app \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown")")
        return facts.joined(separator: ", ") + "."
    }

    /// True when the named app is already the one in front.
    static func isFront(_ name: String) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        if front.localizedName?.lowercased() == wanted { return true }
        if let url = appURL(name), front.bundleURL == url { return true }
        return false
    }

    /// A compact view of what's on screen now, attached to every action's result so the AI needs fewer steps.
    static func snapshot() -> String {
        let items = elements(limit: 30).map { "\($0.role): \($0.title)" }
        return context() + (items.isEmpty ? "" : " Now clickable: " + items.joined(separator: " | "))
    }

    static let keys: [String: (CGKeyCode, CGEventFlags)] = [
        "return": (36, []), "escape": (53, []), "tab": (48, []), "space": (49, []), "fullscreen": (3, [.maskCommand, .maskControl]),
        "next tab": (48, .maskControl), "previous tab": (48, [.maskControl, .maskShift]),
    ]

    static func press(_ name: String) throws {
        if let (code, flags) = keys[name] { try key(code, flags: flags) }
        else if let code = Action.shortcuts[name] { try key(code) }
        else { throw TikoError("I don’t know the key “\(name)”.") }
    }
}

enum Action: Equatable {
    case open(String), search(String), point(String), click(String), type(String), shortcut(String)
    case screen(String), read, question(String), time, remember(String), recall, forget, sleep, stop, confirm, help, bye, status
    case media(String), volume(String), play(String, String), nowPlaying, tiko(String)
    case brief, remind(Date, String), readAloud, memory(String), youtube(String)

    static let shortcuts: [String: CGKeyCode] = [
        "new tab": 17, "close tab": 13, "undo": 6, "copy": 8, "paste": 9, "select all": 0,
        "save": 1, "zoom in": 24, "zoom out": 27, "find": 3, "refresh": 15, "go back": 33, "go forward": 30
    ]

    /// "can you please open Safari" → "open Safari"
    static func plain(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: #"\b(uh+|um+|erm|hmm+)\b,?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        let openers = ["can you please ", "could you please ", "would you please ", "can you ", "could you ", "would you ",
                       "can u ", "please ", "i want you to ", "i need you to ", "go ahead and ", "just "]
        var changed = true
        while changed {
            changed = false
            for opener in openers where text.lowercased().hasPrefix(opener) {
                text = String(text.dropFirst(opener.count))
                changed = true
            }
        }
        return text.replacingOccurrences(of: #"[,.!]?\s*please[.!?]?$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    @MainActor static func parse(_ input: String) -> Action {
        let text = plain(input)
        let key = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "?!.,"))
        switch key {
        case "sleep", "go to sleep": return .sleep
        case "stop", "cancel", "never mind", "nevermind": return .stop
        case "confirm", "yes click", "yes click it": return .confirm
        case "help", "what can you do": return .help
        case "what time is it", "what's the time", "time": return .time
        case "read the screen", "read my screen", "read screen", "read this": return .read
        case "recall", "what did i tell you": return .recall
        case "forget everything", "clear memory", "reset your memory": return .forget
        case "good morning", "good morning tiko", "morning brief", "brief me", "give me my brief", "daily brief", "what's my day like",
             "what is my day like", "how's my day looking", "give me a rundown", "good evening", "good afternoon":
            return .brief
        case "read it", "read this aloud", "read it out loud", "read this out loud", "read this page", "read the article",
             "read this to me", "read aloud", "read the page", "read this article", "read the email", "read this email":
            return .readAloud
        case "what do you know about me", "what do you remember", "what do you remember about me", "what have you learned about me":
            return .memory("show")
        case "open your memory", "show your memory", "show me your memory", "show your memory file", "open your memory file", "edit your memory":
            return .memory("open")
        case "open a new tab", "open new tab": return .shortcut("new tab")
        case "scroll down", "scroll up", "next tab", "previous tab": return .shortcut(key)
        case "pause", "pause music", "pause the music", "pause it", "pause the song", "stop the music", "stop music", "stop the song":
            return .media("pause")
        case "play", "resume", "play music", "resume music", "continue playing", "unpause", "play it", "resume the music":
            return .media("play")
        case "next", "next song", "skip", "skip song", "skip this", "skip this song", "next track", "play the next song":
            return .media("next")
        case "previous", "previous song", "last song", "previous track", "go back a song", "play the previous song":
            return .media("previous")
        case "volume up", "louder", "turn it up", "turn up the volume", "turn the volume up", "increase volume", "increase the volume":
            return .volume("up")
        case "volume down", "quieter", "turn it down", "turn down the volume", "turn the volume down", "decrease volume", "lower the volume":
            return .volume("down")
        case "mute", "mute the sound", "mute sound", "mute it": return .volume("mute")
        case "unmute", "unmute the sound", "unmute it": return .volume("unmute")
        case "what's playing", "what is playing", "what song is this", "what's this song", "what is this song", "which song is this":
            return .nowPlaying
        default: break
        }
        if shortcuts[key] != nil { return .shortcut(key) }
        if let match = key.range(of: #"^(?:set )?(?:the )?volume (?:to )?(\d{1,3})(?: percent|%)?$"#, options: .regularExpression) {
            return .volume(String(key[match].filter(\.isNumber)))
        }
        // "play Creep by Radiohead on Spotify", "play some lofi"
        if key.hasPrefix("play ") && key.count > 6 {
            var query = String(text.dropFirst(5))
            var app = Memory.app("Music") ?? "Spotify"
            for (suffix, name) in [(" on spotify", "Spotify"), (" in spotify", "Spotify"), (" on apple music", "Music"), (" in apple music", "Music"),
                                   (" in music", "Music"), (" on music", "Music")] where query.lowercased().hasSuffix(suffix) {
                query = String(query.dropLast(suffix.count))
                app = name
            }
            let generic = ["music", "something", "it", "the song", "that"]
            if !generic.contains(query.lowercased()) && !query.lowercased().contains("youtube") {
                if Spotify.Request(query).top { return .play(query, app) }
                let cleaned = query.replacingOccurrences(of: #"^(?:the song |some |a |an |me )|\s+(?:for me|please|song|songs|track)$"#,
                                                         with: "", options: [.regularExpression, .caseInsensitive])
                return .play(cleaned.replacingOccurrences(of: #"\s+(?:song|songs|track)\b"#, with: "", options: [.regularExpression, .caseInsensitive]), app)
            }
        }
        if farewell(key) { return .bye }
        // Reminders and timers: "remind me in 20 minutes to stretch", "set a timer for 5 minutes", "remind me at 5 pm to call mom"
        if key.hasPrefix("remind me") || key.contains("reminder") || key.contains("timer") || key.hasPrefix("alert me") || key.hasPrefix("tell me in"),
           let date = Life.when(key) {
            var note = key.replacingOccurrences(of: #"^(remind me|alert me|tell me|((please )?(set|create|make) )?(a |an )?(reminder|timer|alarm))\b"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(in|at|for|of|after) (half an|an|a|one|two|three|four|five|ten|fifteen|twenty|thirty|\d+)(:\d{2})? ?(seconds?|secs?|minutes?|mins?|hours?|hrs?|am|pm)?"#,
                                      with: "", options: .regularExpression)
                .replacingOccurrences(of: #"^\s*(and )?(tell me |remind me )?(to|that|about|saying)\s+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if key.contains("timer") || note.isEmpty { note = "" }
            return .remind(date, note)
        }
        if key.hasPrefix("forget that ") || (key.hasPrefix("forget ") && !key.contains("everything")) {
            return .memory("forget:" + key.replacingOccurrences(of: #"^forget (that )?(about )?"#, with: "", options: .regularExpression))
        }
        // YouTube goes to your preferred browser: "play lofi on youtube", "watch michael reeves on youtube"
        if let match = key.range(of: #"^(?:play|watch|search|find|open)?\s*(?:a )?(?:youtube video (?:of|about|on|from) |video (?:of|about|from) )(.+)$"#, options: .regularExpression) {
            return .youtube(String(key[match]).replacingOccurrences(of: #"^.*(?:video (?:of|about|on|from) )"#, with: "", options: .regularExpression))
        }
        if (key.hasPrefix("play ") || key.hasPrefix("watch ") || key.hasPrefix("search youtube for ")) && (key.hasSuffix(" on youtube") || key.hasPrefix("search youtube for ")) {
            return .youtube(key.replacingOccurrences(of: #"^(play|watch|search youtube for) "#, with: "", options: .regularExpression)
                .replacingOccurrences(of: " on youtube", with: ""))
        }
        if let change = tikoSetting(key) { return .tiko(change) }
        if ["battery", "charge", "charging", "storage", "disk space", "volume level"].contains(where: key.contains)
            && !["open", "show", "settings", "click", "turn", "set"].contains(where: key.contains) { return .status }
        let prefixes: [(String, (String) -> Action)] = [
            ("search the web for ", search), ("search for ", search), ("google ", search), ("search ", search),
            ("open ", open), ("launch ", open), ("point to ", point), ("show me where ", point),
            ("click on ", click), ("click ", click), ("type ", type), ("dictate ", type),
            ("remember that ", remember), ("remember ", remember)
        ]
        for (prefix, makeAction) in prefixes where key.hasPrefix(prefix) && key.count > prefix.count {
            return makeAction(String(text.dropFirst(prefix.count)))
        }
        if ["screen", "summarize this", "summarise this", "explain this", "what is this", "this error", "looking at", "this page"].contains(where: key.contains) {
            return .screen(text)
        }
        return .question(text)
    }

    /// Requests about Tiko itself: its voice, speed, talking and listening, or its settings card.
    static func tikoSetting(_ key: String) -> String? {
        let text = " " + key + " "
        for persona in Persona.all {
            let name = persona.name.lowercased()
            if [" use \(name)", " switch to \(name)", " be \(name)", " \(name)'s voice", " \(name) voice", " change to \(name)",
                " change your voice to \(name)", " talk like \(name)"].contains(where: text.contains) { return "voice:\(persona.id)" }
        }
        if [" change your voice", " change voice", " different voice", " another voice", " new voice", " your settings", " tiko settings",
            " open settings", " customize you", " customise you", " change your settings", " show your settings"].contains(where: text.contains) {
            return "card"
        }
        if [" talk faster", " speak faster", " faster please", " talk quicker"].contains(where: text.contains) { return "speed:faster" }
        if [" talk slower", " speak slower", " slow down", " slower please"].contains(where: text.contains) { return "speed:slower" }
        if [" normal speed", " regular speed"].contains(where: text.contains) { return "speed:normal" }
        if [" stop talking out loud", " don't talk", " dont talk", " be silent", " text only", " mute yourself", " stop speaking out loud",
            " no voice"].contains(where: text.contains) { return "talk:off" }
        if [" talk to me", " start talking", " speak again", " unmute yourself", " talk again", " use your voice"].contains(where: text.contains) {
            return "talk:on"
        }
        if [" stop listening", " stop hearing me", " turn off listening"].contains(where: text.contains) { return "listen:off" }
        return nil
    }

    /// "bye Tiko", "goodbye", "thanks", "thank you so much", "see you", "that's all", "good night"…
    static func farewell(_ key: String) -> Bool {
        let words = key.split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard !words.isEmpty, words.count <= 7 else { return false }
        let commands: Set<String> = ["open", "search", "type", "click", "scroll", "point", "read", "launch", "google",
                                     "remember", "dictate", "show", "find", "summarize", "summarise", "explain", "what", "how", "why"]
        if words.contains(where: commands.contains) { return false }
        let joined = " " + words.joined(separator: " ") + " "
        let partings = [" bye ", " goodbye ", " byebye ", " bye bye ", " see you ", " see ya ", " cya ", " catch you later ", " talk later ", " good night ",
                        " goodnight ", " that's all ", " that's it ", " that is all ", " i'm done ", " we're done ", " peace ", " ciao "]
        if partings.contains(where: joined.contains) { return true }
        let thanks = ["thanks", "thank", "thx", "ty", "cheers", "appreciate"]
        return words.count <= 6 && words.contains(where: thanks.contains)
    }

    @MainActor static func sequence(_ request: String) -> [Action] {
        let initial = parse(request)
        switch initial {
        case .open, .shortcut, .search, .point, .click, .play, .media: break
        default: return [initial]
        }
        let parts = request.replacingOccurrences(of: " and then ", with: " then ", options: .caseInsensitive)
            .replacingOccurrences(of: " and ", with: " then ", options: .caseInsensitive)
            .replacingOccurrences(of: " then ", with: "\n", options: .caseInsensitive).components(separatedBy: "\n")
        guard parts.count > 1, parts.count <= 6 else { return [initial] }
        let actions = parts.map(parse)
        for action in actions {
            switch action {
            case .open, .shortcut, .search, .point, .click, .type, .read, .screen, .play, .media, .volume: continue
            default: return [initial]
            }
        }
        return actions
    }
}
