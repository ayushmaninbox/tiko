import SwiftUI
import AVFoundation

@main
@MainActor
enum Check {
    static func load(_ path: String) throws -> [Float] {
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length))!
        try audio.read(into: buffer)
        return MonoConverter().convert(buffer)
    }
    static func main() async throws {
        _ = NSApplication.shared
        expect(Brain.passedLocalCheck("5.\n"))
        expect(!Brain.passedLocalCheck("15"))
        let secure = NSSecureTextField(frame: NSRect(x: 10, y: 10, width: 300, height: 26))
        let editWindow = SetupWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 60),
                                     styleMask: .titled, backing: .buffered, defer: false)
        editWindow.contentView?.addSubview(secure)
        expect(editWindow.makeFirstResponder(secure))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func shortcut(_ key: String, flags: NSEvent.ModifierFlags = .command) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: editWindow.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: key == "v" ? 9 : 0)!
        }
        expect(!TextEditing.handle(shortcut("v", flags: []), in: editWindow, board: pasteboard))
        for value in ["dummy-key-1", "dummy-key-2"] {
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
            expect(editWindow.performKeyEquivalent(with: shortcut("a")))
            expect(TextEditing.handle(shortcut("v"), in: editWindow, board: pasteboard))
            expect(secure.stringValue == value)
        }
        editWindow.makeFirstResponder(nil)
        expect(!TextEditing.handle(shortcut("v"), in: editWindow, board: pasteboard))
        print("Secure field paste and selection passed")
        expect(Action.parse("type hello then stop") == .type("hello then stop"))
        expect(Action.parse("Click on Share") == .click("Share"))
        expect(Action.parse("what time is it?") == .time)
        expect(Action.sequence("open Safari and then new tab") == [.open("Safari"), .shortcut("new tab")])
        expect(Action.parse("confirm") == .confirm)
        expect(Listener.removeName("Hey, Tiko, what time is it?") == "what time is it")
        expect(Listener.removeName("Chico, scroll down.") == "scroll down")
        expect(Listener.removeName("Tiko so what time is it") == "what time is it")
        expect(Listener.afterName("I said hey Tiko, open Safari") == "open safari")
        expect(Listener.afterName("this is a conversation about taking care of a cat") == nil)
        expect(Listener.removeName("take a screenshot") == "take a screenshot")
        expect(try Listener.detects(Self.load(".build/wake.aiff"), threshold: 0.08))
        expect(!(try Listener.detects(Self.load(".build/negative.aiff"), threshold: 0.08)))
        expect(Listener.afterName("Hetiko, what time is it") == "what time is it")
        expect(Listener.afterName("Hey, T Ko, open Safari") == "open safari")
        print("Name check and voice training detector passed")
        for line in ["bye tiko", "goodbye", "thanks", "thank you so much", "ok see you", "that's all", "good night tiko", "cheers"] {
            expect(Action.parse(line) == .bye)
        }
        for line in ["remind me later", "thanks, now open Safari", "type goodbye everyone", "what does bye mean"] {
            expect(Action.parse(line) != .bye)
        }
        expect(Action.plain("can you please open Safari please") == "open Safari")
        expect(!Companion.needsPlanner("can you please open safari and search for youtube", Action.sequence(Action.plain("can you please open safari and search for youtube"))))
        expect(Companion.needsPlanner("what am I watching right now", Action.sequence("what am I watching right now")))
        expect(!Companion.needsPlanner("open Safari", Action.sequence("open Safari")))
        expect(!Companion.needsPlanner("scroll down", Action.sequence("scroll down")))
        expect(Action.parse("good way thank you") == .bye)
        let sounds = Phonemizer(folder: URL(fileURLWithPath: ".build/kokoro"))
        for line in ["Add a free Gemini or Groq key in setup.", "OpenRouter has an API with 20 free models.", "Hi, I'm Tiko!"] {
            print("  pronounce:", line, "→", sounds.phonemes(line))
        }
        expect(!sounds.phonemes("Groq").isEmpty)
        expect(Companion.asksToGo("go to forke.space and show me where to sign up"))
        expect(!Companion.asksToGo("point to the join the waitlist button"))
        expect(!Companion.asksToGo("what am I looking at"))
        expect(Action.sequence("open safari and search for forke") == [.open("safari"), .search("forke")])
        expect(Companion.agrees("yeah it's visible I confirm"))
        expect(!Companion.agrees("no don't"))
        expect(Companion.refersBack("click that"))
        expect(Listener.stopWords("stop"))
        expect(Listener.stopWords("wait wait"))
        expect(!Listener.stopWords("open safari"))
        expect(Action.parse("play creep by radiohead on spotify") == .play("creep by radiohead", "Spotify"))
        expect(Action.parse("play Creep by Radiohead") == .play("Creep by Radiohead", "Spotify"))
        expect(Action.parse("pause the music") == .media("pause"))
        expect(Action.parse("next song") == .media("next"))
        expect(Action.parse("set volume to 30") == .volume("30"))
        expect(Action.parse("play music") == .media("play"))
        expect(Action.sequence("open spotify and search for radiohead creep") == [.open("spotify"), .search("radiohead creep")])
        let browsers = Apps.alternatives(to: "Google Chrome").map(\.name)
        expect(browsers.contains("Safari"))
        expect(Apps.named("spotify") != nil || Apps.named("Safari") != nil)
        expect(Action.parse("can you maybe change your voice") == .tiko("card"))
        expect(Action.parse("use Leo") == .tiko("voice:leo"))
        expect(Action.parse("talk slower please") == .tiko("speed:slower"))
        expect(Action.parse("stop talking out loud") == .tiko("talk:off"))
        if case .remind(let date, let note) = Action.parse("remind me in 20 minutes to stretch") {
            expect(note == "stretch" && abs(date.timeIntervalSinceNow - 1200) < 5)
        } else { expect(false) }
        if case .remind(_, let note) = Action.parse("set a timer for 5 minutes") { expect(note.isEmpty) } else { expect(false) }
        print("  youtube parse:", Action.parse("play michael reeves on youtube"))
        expect(Action.parse("play michael reeves on youtube") == .youtube("michael reeves"))
        expect(Action.parse("good morning") == .brief)
        expect(Action.parse("read this page") == .readAloud)
        expect(Action.parse("what do you know about me") == .memory("show"))
        let query = "play the song on top fake plastic trees"
        if case let .play(raw, _) = Action.parse(query) {
            let request = Spotify.Request(raw)
            expect(request.top && request.search == "fake plastic trees")
        } else { expect(false) }
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let heading = ScreenLabel(text: "Fake Plastic Trees", rect: CGRect(x: 230, y: 530, width: 150, height: 22))
        let captions = [heading, ScreenLabel(text: "Song · Radiohead", rect: CGRect(x: 230, y: 510, width: 120, height: 15))]
        expect(Spotify.heading(.init("fake plastic trees by radiohead"), labels: captions, window: bounds) != nil)
        expect(Spotify.heading(.init("fake plastic trees by another artist"), labels: captions, window: bounds) == nil)
        let play = Spotify.Request("fake plastic trees by Radiohead")
        let node = AXUIElementCreateSystemWide()
        func control(_ name: String, _ y: CGFloat, _ role: String = "button") -> Desktop.Element {
            .init(role: role, title: name, frame: CGRect(x: 240, y: y, width: 40, height: 40), element: node)
        }
        let controls = [control("Play Fake Plastic Trees by Radiohead", 370),
                        control("Play Fake Plastic Trees - 2 Meter Session by Radiohead", 300),
                        control("Play Fake Plastic Trees by Radiohead", 195),
                        control("Play Fake Plastic Trees by Radiohead", 100, "link")]
        expect(Media.playTarget(play, items: controls)?.frame.minY == 195)
        expect(Media.playTarget(.init("fake plastic trees by another artist"), items: controls) == nil)
        expect(Media.playTarget(.init("creep"), items: controls) == nil)
        expect(!Companion.agrees("okay don't do it"))
        expect(Desktop.site("YouTube") == "https://www.youtube.com/")
        expect(!Companion.needsPlanner("open YouTube", Action.sequence("open YouTube")))
        for phrase in ["pause the song on Spotify and quit Spotify", "pause the music and quit Spotify",
                       "pause Spotify then quit it", "pause the song on Spotify, and then close the app"] {
            let actions = Action.sequence(phrase)
            expect(actions == [.media("spotifyPauseQuit")])
            expect(!Companion.needsPlanner(phrase, actions))
        }
        expect(Action.parse("quit Spotify") == .media("spotifyQuit"))
        expect(Action.parse("pause Spotify") == .media("spotifyPause"))
        expect(Spotify.transport("don't quit spotify") == nil)
        expect(Spotify.transport("pause spotify and quit safari") == nil)
        expect(Action.parse("test apple intelligence") == .tiko("apple"))
        expect(Voice.natural("Sure \u{2014} I can do that.") == "Sure, I can do that.")
        expect(Voice.natural("Done.\u{2014}What’s next?") == "Done. What’s next?")
        for phrase in ["add a reminder in 10 seconds to drink water", "add a reminder to drink water in ten seconds",
                       "set a 10-second reminder to drink water", "add a reminder for 10 seconds and tell me to drink water",
                       "add a reminder at 5 pm to drink water", "add a timer of 10 seconds to drink water"] {
            if case .remind(_, let note) = Action.parse(phrase) {
                expect(note == "drink water")
                expect(Life.announcement(note) == "Hey, time to drink water.")
            } else { expect(false) }
        }
        expect(Life.reminderNote("add a reminder for 10 seconds") == "")
        expect(Life.reminderNote("remind me in 20 minutes to check in at the hotel") == "check in at the hotel")
        let reminder = "a reminder of 30 seconds and tell me to continue working"
        if case .remind(let date, let note) = Action.parse(reminder) {
            expect(note == "continue working" && abs(date.timeIntervalSinceNow - 30) < 3)
            expect(!Companion.needsPlanner(reminder, Action.sequence(reminder)))
        } else { expect(false) }
        let now = Date()
        expect(Menu.remaining(now.addingTimeInterval(0.1), now: now) == "0:01")
        expect(Menu.remaining(now.addingTimeInterval(65), now: now) == "1:05")
        expect(Menu.remaining(now.addingTimeInterval(3661), now: now) == "1:01:01")
        expect(Menu.remaining(now, now: now) == "now")
        expect(Life.when("at 25:80") == nil)
        expect(Life.when("in 0 seconds") == nil)
        print("Command parser passed")
        if CommandLine.arguments.contains("--echo") {
            let audio = AVAudioEngine()
            try audio.inputNode.setVoiceProcessingEnabled(true)
            let format = audio.inputNode.outputFormat(forBus: 0)
            var buffers = 0
            audio.inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { _, _ in buffers += 1 }
            let converter = MonoConverter()
            var samples = 0
            audio.inputNode.removeTap(onBus: 0)
            audio.inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
                buffers += 1
                samples += converter.convert(buffer).count
            }
            try audio.start()
            try await Task.sleep(for: .seconds(2))
            print("Echo cancellation:", audio.inputNode.isVoiceProcessingEnabled, format, "buffers", buffers, "mono samples", samples)
            expect(buffers > 10 && samples > 16000)
            audio.stop()
            return
        }
        expect(await Voice.shared.verifyModel())
        print("Offline voice synthesis and model reload passed")
        let companion = Companion()
        companion.talking = false
        if ProcessInfo.processInfo.environment["TIKO_VERIFY_LOCAL"] == "1" {
            expect(companion.brain.connected.isEmpty)
            print("Apple-only check:", await companion.brain.testApple())
            expect(!companion.brain.canAct)
        }
        companion.submit("add a reminder for 30 seconds and tell me to drink water")
        expect(companion.reminders.first?.text == "drink water" && companion.lastReply.isEmpty && companion.mood == .sleep)
        companion.cancelReminder(companion.reminders[0])
        var announced: [String] = []
        companion.testAnnouncement = { announced.append($0) }
        companion.submit("add a reminder in one second to stretch")
        expect(announced.isEmpty)
        try await Task.sleep(for: .milliseconds(1400))
        expect(announced == ["Hey, time to stretch."] && companion.reminders.isEmpty)
        companion.testAnnouncement = nil
        print("Silent scheduling and timed announcement passed")
        companion.submit("what time is it")
        try await Task.sleep(for: .milliseconds(450))
        expect(!companion.lastReply.isEmpty)
        print("Typed response:", companion.lastReply)
        companion.cancel()
        let first = Life.Reminder(when: Date().addingTimeInterval(125), text: "Stretch")
        let second = Life.Reminder(when: first.when, text: "Refill water")
        companion.reminders = [first, second, .init(when: Date().addingTimeInterval(1500), text: "")]
        var title = ""
        companion.countdownChanged = { text, _ in title = text }
        companion.refreshClock()
        let initial = title
        try await Task.sleep(for: .milliseconds(1100))
        expect(!title.isEmpty && title != initial)
        // AppKit controls and scroll views need a real hosting window for snapshot tests.
        let host = NSHostingView(rootView: Menu(companion: companion, brain: companion.brain, setup: {}).environment(\.colorScheme, .dark))
        let preview = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        preview.contentView = host
        preview.appearance = NSAppearance(named: .darkAqua)
        preview.setContentSize(host.fittingSize)
        preview.layoutIfNeeded()
        preview.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let panel = bitmap.cgImage!
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/reminders.png"))
        let panelText = try await Desktop.recognize(panel, frame: CGRect(x: 0, y: 0, width: panel.width, height: panel.height))
        expect(panelText.contains { $0.text.lowercased().contains("reminders") })
        expect(panelText.contains { $0.text.lowercased().contains("stretch") })
        expect(!panelText.contains { $0.text.lowercased().contains("last reply") })
        companion.cancelReminder(first)
        expect(Life.reminders().first?.id == second.id)
        companion.cancelReminder(second)
        expect(companion.reminders.count == 1)
        companion.cancelReminder(companion.reminders[0])
        expect(title.isEmpty && Life.reminders().isEmpty)
        print("Reminder clock, cancellation and panel passed")
        for page in Setup.Page.allCases {
            let setup = Setup(companion: companion, brain: companion.brain, trainer: companion.trainer, done: {}, page: page)
            let view = NSHostingView(rootView: setup.environment(\.colorScheme, .dark))
            let window = SetupWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.contentView = view
            window.appearance = NSAppearance(named: .darkAqua)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.setContentSize(view.fittingSize)
            window.layoutIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            let snapshot = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: snapshot)
            let image = snapshot.cgImage!
            try snapshot.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/setup-\(page).png"))
            let labels = try await Desktop.recognize(image, frame: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            expect(labels.contains { $0.text.contains("Tiko") })
            if page == .start { expect(labels.contains { $0.text.contains("Apple Intelligence") }) }
            if page == .online { expect(labels.contains { $0.text.contains("Paste") || $0.text.contains("Connected") }) }
        }
        print("Screen text recognition passed")
        try await nameOnly([".build/time.aiff", ".build/negative.aiff", ".build/solo.aiff"])
        let listener = try Listener()
        var wakes = 0
        var commands: [String] = []
        listener.onWake = { wakes += 1 }
        listener.onCommand = { commands.append($0) }
        listener.onTimeout = { print("  timeout") }
        for file in CommandLine.arguments.dropFirst() {
            listener.reset()
            let audio = try AVAudioFile(forReading: URL(fileURLWithPath: file))
            let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length))!
            try audio.read(into: buffer)
            let converter = MonoConverter()
            let samples = [Float](repeating: 0, count: 6400) + converter.convert(buffer) + [Float](repeating: 0, count: 16000 * 9)
            let before = wakes
            commands = []
            for i in stride(from: 0, to: samples.count, by: 800) {
                listener.accept(Array(samples[i..<min(i+800, samples.count)]))
                try await Task.sleep(for: .milliseconds(25))
                if !commands.isEmpty { break }
            }
            for _ in 0..<60 where commands.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            print(file, wakes-before, commands)
        }
    }
}

// Exercises waking by name alone: the quick detector is set so it never fires.
@MainActor
func nameOnly(_ files: [String]) async throws {
    let listener = try Listener(threshold: 0.99)
    for file in files {
        listener.reset()
        var woke = false
        var command = ""
        listener.onWake = { woke = true }
        listener.onCommand = { command = $0 }
        let samples = [Float](repeating: 0, count: 8000) + (try Check.load(file)) + [Float](repeating: 0, count: 16000 * 9)
        for i in stride(from: 0, to: samples.count, by: 800) where command.isEmpty {
            listener.accept(Array(samples[i..<min(i + 800, samples.count)]))
            try await Task.sleep(for: .milliseconds(25))
        }
        print("name only:", file, woke, command)
    }
}

// Fails without a crash report, so test runs never pop "quit unexpectedly" dialogs.
func expect(_ condition: Bool, file: StaticString = #fileID, line: UInt = #line) {
    if !condition { print("FAILED at \(file):\(line)"); exit(1) }
}
