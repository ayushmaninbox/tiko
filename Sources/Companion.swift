import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI

@MainActor
final class Companion: NSObject, ObservableObject {
    @Published var mood: Mood = .sleep {
        didSet {
            guard oldValue != mood else { return }
            iconChanged(mood)
        }
    }
    @Published var caption = "Type a request or enable hands-free mode."
    @Published var level: Float = 0
    @Published var active = false
    @Published var micAccess = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var control = AXIsProcessTrusted()
    @Published var screen = false
    @Published var atLogin = SMAppService.mainApp.status == .enabled
    @Published var input = ""
    @Published var lastReply = ""
    @Published var result = ""
    @Published var talking = UserDefaults.standard.object(forKey: "talk") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(talking, forKey: "talk")
            if !talking && Voice.shared.isSpeaking { cancel() }
        }
    }
    @Published var followUp = UserDefaults.standard.bool(forKey: "follow") {
        didSet { UserDefaults.standard.set(followUp, forKey: "follow") }
    }
    var iconChanged: (Mood) -> Void = { _ in }
    var dismissPanel: () -> Void = {}
    let brain = Brain()
    let trainer = Trainer()
    private var voiceSession = false
    private var engine: AVAudioEngine?
    private var listener: Listener?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var pending: (label: ScreenLabel, pid: pid_t, date: Date)?
    private var enabled: Bool { UserDefaults.standard.bool(forKey: "handsFree") }
    private lazy var bubble = Overlay(self)
    private var locked = false
    private var leaving = false
    private var lastTarget: ScreenLabel?
    private var recentApp: (name: String, when: Date)?
    private var choices: [String] = []
    private var lastTyped: String?
    @Published var personaChanged = 0
    @Published var reminders: [Life.Reminder] = Life.reminders()

    #if TIKO_TEST
    var testAnnouncement: ((String) -> Void)?
    #endif
    private var reminderClock: Task<Void, Never>?
    var countdownChanged: (String, Int) -> Void = { _, _ in }

    private func addReminder(_ date: Date, _ note: String) {
        reminders.append(.init(when: date, text: note))
        reminders.sort { $0.when < $1.when }
        Life.store(reminders)
        refreshClock()
    }

    func cancelReminder(_ reminder: Life.Reminder) {
        reminders.removeAll { $0.id == reminder.id }
        Life.store(reminders)
        refreshClock()
    }

    private var pendingSend: (summary: String, send: () async throws -> Void)?
    var showSettings: () -> Void = {}

    /// One clock for the whole queue. Read wall time on each tick and after waking.
    func refreshClock() {
        reminderClock?.cancel()
        guard !locked else { return }
        let now = Date()
        if let first = reminders.first, first.when <= now, mood == .ready || mood == .sleep || (mood == .puzzled && !Voice.shared.isSpeaking) {
            let due = reminders.prefix { $0.when <= now }
            let message = due.map { Life.announcement($0.text) }.joined(separator: " ")
            reminders.removeFirst(due.count)
            Life.store(reminders)
            timer?.cancel()
            voiceSession = false
            announce(message)
        }
        guard let next = reminders.first else {
            countdownChanged("", 0)
            return
        }
        countdownChanged(Menu.remaining(next.when, now: now), reminders.count)
        let remaining = next.when.timeIntervalSince(now)
        let wait = remaining > 0 ? remaining - ceil(remaining) + 1 : 0.5
        reminderClock = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.02, wait))) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refreshClock()
        }
    }

    private func announce(_ message: String) {
        #if TIKO_TEST
        if let testAnnouncement { testAnnouncement(message); return }
        #endif
        if !talking { NSSound(named: "Glass")?.play() }
        respond(message)
    }

    /// Changes Tiko itself. Used by voice commands, the AI and the settings card.
    @discardableResult
    func applySetting(_ change: String) -> String {
        let parts = change.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "card":
            showSettings()
            return "Here are my settings. Tap a voice to hear it."
        case "voice":
            guard let persona = Persona.all.first(where: { $0.id == parts.last || $0.name.lowercased() == parts.last?.lowercased() }) else {
                return "I have Tiko, Sunny, Sage, Max, Nova and Leo. Which one?"
            }
            UserDefaults.standard.set(persona.id, forKey: "persona")
            personaChanged += 1
            return persona.intro
        case "speed":
            let speeds = ["slower": 0.88, "normal": 1.0, "faster": 1.14]
            let value = speeds[parts.last ?? "normal"] ?? 1
            UserDefaults.standard.set(value, forKey: "voiceSpeed")
            personaChanged += 1
            return value > 1 ? "Okay, I’ll talk a bit faster." : value < 1 ? "Sure, I’ll slow down." : "Back to my normal pace."
        case "talk":
            talking = parts.last == "on"
            return talking ? "I’ll talk out loud again." : "Okay, I’ll reply in text only."
        case "listen":
            disable()
            return "I’ve stopped listening. Turn me back on from the menu bar."
        default:
            return "I’m not sure which setting you mean."
        }
    }

    /// True when the front app is a chat app (WhatsApp, Messages, Telegram, Slack…).
    static func inChatApp() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let chats = ["whatsapp", "messages", "telegram", "signal", "discord", "slack", "messenger", "teams", "instagram", "mail", "gmail"]
        let name = (front.localizedName ?? "").lowercased()
        let title = (Desktop.windowTitle() ?? "").lowercased()
        return chats.contains(where: name.contains) || title.contains("gmail") || Apps.named(front.localizedName ?? "")?.kind == "chat"
    }

    /// Messages can't be taken back, so Tiko names the chat and waits for a "yes" before sending.
    private func askBeforeSending(_ send: @escaping () async throws -> Void) -> String {
        let process = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let window = Desktop.windowTitle()
        let expires = Date().addingTimeInterval(30)
        let chat = window.flatMap { $0.isEmpty ? nil : $0 } ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "this chat"
        let message = lastTyped.map { "“\($0.prefix(60))”" } ?? "the message"
        pendingSend = ("Send \(message) in \(chat)?", {
            guard Date() < expires, let process, NSWorkspace.shared.frontmostApplication?.processIdentifier == process,
                  Desktop.windowTitle() == window else { throw TikoError("The chat changed or timed out. I didn’t send anything.") }
            try await send()
        })
        return "Not sent yet. Tell the user exactly: Send \(message) in \(chat)? Say yes to send. Then stop."
    }
    private var unfinished: String?
    /// The last few things Tiko did, so every request starts with context.
    private var recentActions: [String] = []

    func recentAction(_ line: String) {
        recentActions.append("\(Date().formatted(date: .omitted, time: .shortened)) \(line)")
        if recentActions.count > 6 { recentActions.removeFirst() }
    }

    /// Everything Tiko knows about the moment: front app, page, what's clickable, music, recent actions.
    func situation() -> String {
        var lines = [Memory.prompt, Desktop.snapshot(), Apps.summary()]
        if let song = Media.nowPlaying() { lines.append("Now playing: \(song).") }
        if let last = lastTarget { lines.append("Last thing Tiko clicked or pointed at: “\(last.text)” (what “that” or “it” means).") }
        if !recentActions.isEmpty { lines.append("Tiko's recent actions: " + recentActions.joined(separator: "; ") + ".") }
        return lines.joined(separator: "\n")
    }
    private var speaking = ""

    override init() {
        super.init()
        watchShortcut()
        Voice.shared.onSentence = { [weak self] sentence in self?.caption = sentence }
        Pointer.shared.onTakeover = { [weak self] in
            guard let self, self.mood == .act || self.mood == .think else { return }
            self.recentAction("stopped because the user moved the mouse")
            self.cancel()
        }
        Voice.shared.onSpeaking = { [weak self] speaking in
            guard let self else { return }
            if speaking { self.listener?.muted = true; return }
            // A short tail so the end of Tiko's own sentence can't wake it.
            Task { try? await Task.sleep(for: .milliseconds(1200)); if !Voice.shared.isSpeaking { self.listener?.muted = false } }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(suspend), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(resume), name: NSWorkspace.didWakeNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(suspend), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(resume), name: .init("com.apple.screenIsUnlocked"), object: nil)
    }

    /// Double-tap the right Option key: Tiko listens right away, even when music is too loud to hear its name.
    func listenNow() {
        if !active { start() }
        guard active, let listener else { return }
        Debug.log("listening from the keyboard shortcut")
        listener.listen(requireName: false)
        wake()
        mood = .listen
    }

    private var lastOption: Date?
    private var keyWatchers: [Any] = []

    func watchShortcut() {
        guard keyWatchers.isEmpty else { return }
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard event.keyCode == 61 else { return }          // right Option
            let pressed = event.modifierFlags.contains(.option)
            guard pressed else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let last = self.lastOption, Date().timeIntervalSince(last) < 0.4 {
                    self.lastOption = nil
                    self.listenNow()
                } else {
                    self.lastOption = Date()
                }
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler) { keyWatchers.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { handler($0); return $0 }) { keyWatchers.append(local) }
    }

    func pauseForTraining() { disable(temporary: true) }
    func resumeAfterTraining() { if enabled && micAccess { start() } }

    @objc func suspend() {
        locked = true
        reminderClock?.cancel()
        disable(temporary: true)
    }

    @objc func resume() {
        locked = false
        if enabled && micAccess && !active { start() }
        refreshClock()
    }

    func refresh() {
        micAccess = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        control = AXIsProcessTrusted()
        screen = CGPreflightScreenCaptureAccess()
        atLogin = SMAppService.mainApp.status == .enabled
        if !micAccess && active { disable() }
        brain.refresh()
    }

    func login(_ enable: Bool) {
        do {
            if enable { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            atLogin = SMAppService.mainApp.status == .enabled
            if enable && !atLogin { SMAppService.openSystemSettingsLoginItems() }
        } catch { caption = "Move Tiko to Applications and check Login Items." }
    }

    func settings(_ pane: String) {
        let prefix = "x-apple.systempreferences:com.apple.preference.security?Privacy_"
        NSWorkspace.shared.open(URL(string: prefix + pane)!)
    }

    func requestMic() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            Debug.log("microphone access: \(granted)")
            if granted {
                micAccess = true
                start()
            } else { settings("Microphone") }
        }
    }

    func start() {
        guard !active && !locked else { return }
        guard micAccess else { requestMic(); return }
        do {
            let voice = try Listener()
            let audio = AVAudioEngine()
            let node = audio.inputNode
            // Apple's echo cancellation, like FaceTime: Tiko's voice is played through this same engine,
            // so the mic can subtract it. Other audio is ducked as little as macOS allows.
            var cancelling = false
            do {
                try node.setVoiceProcessingEnabled(true)
                node.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false, duckingLevel: .min)
                cancelling = true
            } catch {
                Debug.log("echo cancellation unavailable: \(error.localizedDescription)")
            }
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0 && format.channelCount > 0 else {
                throw TikoError("Connect a microphone, then enable hands-free mode again.")
            }
            Debug.log("starting mic: \(format)")
            voice.onWake = { [weak self] in Debug.log("wake"); self?.wake() }
            voice.onReject = { [weak self] heard in Debug.log("ignored, no name in: \(heard)"); self?.cancel() }
            voice.isEcho = { [weak self] heard in self?.isEcho(heard) ?? true }
            voice.onStop = { [weak self] in
                guard let self else { return }
                self.cancel()
                self.caption = "Okay, stopped."
                if self.talking { Voice.shared.speak("Okay.") {} }
            }
            voice.onTimeout = { [weak self] in self?.cancel() }
            voice.onText = { [weak self] text, level in
                guard let self else { return }
                self.level = level
                self.mood = .listen
                self.caption = text.isEmpty ? "Listening…" : text
            }
            voice.onCommand = { [weak self] request in
                Debug.log("command: \(request)")
                Media.unduck()
                self?.submit(request, spoken: true)
            }
            let converter = MonoConverter()
            node.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self, weak voice] buffer, _ in
                let samples = converter.convert(buffer)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let voice, self.listener === voice else { return }
                        voice.accept(samples)
                    }
                }
            }
            try audio.start()
            engine = audio
            if cancelling { Debug.log("echo cancellation on") }
            voice.muted = Voice.shared.isSpeaking
            listener = voice
            NotificationCenter.default.addObserver(self, selector: #selector(reconnect),
                name: .AVAudioEngineConfigurationChange, object: audio)
            active = true
            UserDefaults.standard.set(true, forKey: "handsFree")
            idle()
        } catch {
            Debug.log("mic start failed: \(error)")
            mood = .puzzled
            caption = error.localizedDescription
        }
    }

    @objc nonisolated func reconnect() {
        Task { @MainActor in
            guard active else { return }
            disable(temporary: true)
            try? await Task.sleep(for: .milliseconds(500))
            if enabled { start() }
        }
    }

    func disable(temporary: Bool = false) {
        if !temporary { UserDefaults.standard.set(false, forKey: "handsFree") }
        if let engine {
            NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        listener = nil
        engine = nil
        active = false
        cancel()
    }

    private func interrupt() {
        timer?.cancel()
        work?.cancel()
        brain.stop()
        Voice.shared.stop()
        bubble.hide()
        level = 0
    }

    private func idle() {
        Media.unduck()
        listener?.reset()
        mood = active ? .ready : .sleep
        caption = active ? "Say “Hey Tiko” or type below." : "Type a request or enable hands-free mode."
        bubble.hide()
    }

    func cancel() {
        leaving = false
        pending = nil
        pendingSend = nil
        interrupt()
        idle()
    }

    private func wake() {
        interrupt()
        if talking { Voice.shared.prepare() }
        Media.duck()
        voiceSession = true
        if let chime = NSSound(named: "Pop") { chime.volume = 0.35; chime.play() }
        mood = .awake
        caption = "Listening…"
        bubble.show()
    }

    func submit(_ text: String, spoken: Bool = false) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !locked else { return }
        input = ""
        interrupt()
        listener?.reset()
        listener?.busy = true
        voiceSession = spoken
        // "my mom is saved as Mummy on WhatsApp", "I live in Pune", "use Comet for YouTube": remembered right away.
        if let learned = Memory.learn(from: Action.plain(request)) {
            mood = .happy
            respond(learned)
            return
        }
        var actions = Action.sequence(request)
        // Answering "Want Safari or Comet instead?": "Safari", "the second one", or just "yes".
        if !choices.isEmpty {
            let said = Action.plain(request).lowercased()
            let options = choices
            choices = []
            if let pick = options.first(where: { said.contains($0.lowercased()) }) { actions = [.open(pick)] }
            else if Companion.agrees(request) { actions = [.open(options[0])] }
        }
        // "try again", "continue": re-run the last task that didn't finish.
        if let unfinished, ["try again", "retry", "continue", "continue the task", "keep going", "do it again", "finish it", "go on", "resume the task"]
            .contains(Action.plain(request).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))) {
            self.unfinished = nil
            submit(unfinished, spoken: spoken)
            return
        }
        if let waiting = pendingSend {
            pendingSend = nil
            if Companion.agrees(request) {
                dismissPanel()
                work = Task {
                    do {
                        try await waiting.send()
                        lastTyped = nil
                        recentAction("sent a message after the user said yes")
                        respond("Sent.")
                    } catch { respond(error.localizedDescription, problem: true) }
                }
                return
            }
        }
        if pending != nil && Companion.agrees(request) { actions = [.confirm] }
        if let last = lastTarget, Companion.refersBack(request) {
            actions = [Action.plain(request).lowercased().hasPrefix("click") || Action.plain(request).lowercased().hasPrefix("press") || Action.plain(request).lowercased().hasPrefix("open")
                       ? .click(last.text) : .point(last.text)]
        }
        if actions != [.confirm] { pending = nil }
        if actions == [.sleep] || actions == [.stop] { cancel(); return }
        if actions.count == 1, case let .remind(date, note) = actions[0] {
            dismissPanel()
            voiceSession = false
            idle()
            addReminder(date, note)
            return
        }
        if actions == [.bye] {
            dismissPanel()
            leaving = true
            respond(Persona.current.goodbyes.randomElement() ?? "Bye!")
            return
        }
        dismissPanel()
        mood = .think
        caption = "One moment…"
        bubble.show()
        if brain.canAct && Companion.needsPlanner(request, actions) {
            work = Task { [self] in
                do {
                    // A routine that worked before replays with no AI requests at all.
                    if let routine = Routines.find(request) {
                        if await replay(routine) {
                            Routines.used(request)
                            respond("Done, the way I learned last time.")
                            return
                        }
                        Routines.forget(request)
                    }
                    brain.onWaiting = { [weak self] note in self?.caption = note }
                    let wantsToGo = Companion.asksToGo(request)
                    let recent = ""
                    var steps: [Routines.Step] = []
                    var clean = true
                    var done: [String: String] = [:]
                    let reply = try await brain.act(Action.plain(request), context: self.situation() + recent) { name, arguments in
                        if !wantsToGo && ["open_url", "open_app", "web_search"].contains(name) {
                            Debug.log("blocked \(name): the request didn't ask to go anywhere")
                            return "Not allowed: the user didn't ask to open or visit anything. Work with what's on screen, or reply."
                        }
                        // Never do the same thing twice in one task (that's how Gmail opened three times).
                        let signature = name + " " + arguments.keys.sorted().map { "\($0)=\(arguments[$0] ?? "")" }.joined(separator: " ")
                        if ["open_app", "open_url", "web_search", "app_search", "play_music", "press_menu", "run_shortcut"].contains(name),
                           let earlier = done[signature] {
                            return "Already done earlier in this task: \(earlier.prefix(120)) Don't repeat it. \(Desktop.snapshot())"
                        }
                        let result = await self.tool(name, arguments)
                        if ["Failed", "Not ", "Unknown"].contains(where: result.hasPrefix) { clean = false } else { done[signature] = result }
                        if !["read_screen", "mac_status", "look", "wait"].contains(name) {
                            self.recentAction("\(name) \(arguments.values.map { "\($0)" }.joined(separator: " ")): \(result.prefix(60))")
                        }
                        steps.append(Routines.Step(tool: name, arguments: arguments.mapValues { "\($0)" }))
                        return result
                    }
                    try Task.checkCancellation()
                    if clean && !reply.hasPrefix("I got part of the way") { Routines.save(request, steps: steps) }
                    if reply.hasPrefix("I got part of the way") { self.unfinished = request }
                    respond(reply)
                } catch {
                    self.unfinished = request
                    if !Task.isCancelled { respond(error.localizedDescription + " Say “try again” when you’re ready.", problem: true) }
                }
            }
            return
        }
        work = Task {
            do {
                try await Task.sleep(for: .milliseconds(160))
                var response = ""
                for (index, action) in actions.enumerated() {
                    if index > 0 { try await Task.sleep(for: .milliseconds(550)) }
                    try Task.checkCancellation()
                    response = try await perform(action)
                }
                try Task.checkCancellation()
                respond(response)
            } catch {
                if !Task.isCancelled { respond(error.localizedDescription, problem: true) }
            }
        }
    }

    /// Compares what the mic heard with what Tiko is saying right now.
    func isEcho(_ heard: String) -> Bool {
        let spoken = Set(Listener.words(Voice.shared.recentText))
        let words = Listener.words(heard).filter { $0.count > 1 }
        guard !words.isEmpty else { return true }
        let matched = words.filter(spoken.contains).count
        return Double(matched) / Double(words.count) >= 0.4
    }

    /// Questions that need to look at or act on the Mac go to the planner; plain questions get one fast answer.
    static func needsHands(_ question: String) -> Bool {
        let text = " " + question.lowercased() + " "
        let hands = [" how do i", " how can i", " how to ", " show me how", " text ", " message ", " email ", " mail ", " reply ",
                     " screen", " this ", " that ", " these ", " here ", " page", " tab", " window", " open", " click", " go ",
                     " play", " search", " find ", " type", " show", " app", " settings", " my mac", " my computer", " folder",
                     " file", " send", " write", " close", " turn ", " set ", " change", " scroll", " watch", " listen"]
        return hands.contains(where: text.contains)
    }

    /// "yes", "yeah do it", "go ahead", "I confirm"… while a click is waiting.
    static func agrees(_ request: String) -> Bool {
        let text = " " + Action.plain(request).lowercased().replacingOccurrences(of: #"[^a-z ]"#, with: " ", options: .regularExpression) + " "
        guard text.split(separator: " ").count <= 8, ![" don t ", " dont ", " not ", " never ", " cancel ", " stop ", " wait "].contains(where: text.contains) else { return false }
        return [" yes ", " yeah ", " yep ", " yup ", " sure ", " confirm ", " do it ", " go ahead ", " ok ", " okay ", " please do ", " click it "]
            .contains(where: text.contains) && !text.contains(" no ") && !text.contains(" don't ")
    }

    /// "click that", "point to it again", "open that one"
    static func refersBack(_ request: String) -> Bool {
        let text = Action.plain(request).lowercased().replacingOccurrences(of: #"[^a-z ]"#, with: "", options: .regularExpression)
        return ["click that", "click it", "click there", "click on that", "click on it", "press that", "press it", "open that", "open it",
                "point to that", "point to it", "show that", "show it again", "that one", "click that one"].contains(text)
    }

    /// True when the request asks to go somewhere: open an app or site, visit, search, browse.
    static func asksToGo(_ request: String) -> Bool {
        let text = request.lowercased()
        let verbs = ["open", "go to", "goto", "visit", "search", "google", "look up", "lookup", "browse", "launch", "start",
                     "navigate", "take me", "show me the website", "play", "find me", "website", "site", ".com", ".space",
                     ".org", ".io", ".dev", ".in", "youtube", "spotify", "netflix"]
        return verbs.contains(where: text.contains)
    }

    /// Buttons that send personal data, spend money or can't be undone always need a spoken "confirm" first.
    /// Only clicks the AI chose itself that spend money or destroy things ask first. Clicks you ask for never do.
    static let riskyWords = ["delete", "erase", "buy", "pay ", "pay now", "purchase", "place order", "checkout", "check out",
                             "transfer", "send money", "empty trash"]

    /// Simple, exact commands stay local and instant. Anything open-ended goes to the AI planner.
    static func needsPlanner(_ request: String, _ actions: [Action]) -> Bool {
        let text = Action.plain(request).lowercased()
        if actions.count == 1, case .remind = actions[0] { return false }
        if actions.count == 1, case let .media(command) = actions[0], command.hasPrefix("spotify") { return false }
        let multiStep = actions.count == 1 && [" and ", " then ", " after that "].contains { text.contains($0) }
        if multiStep { return true }
        for action in actions {
            switch action {
            case .screen: return true
            case .question(let question): return Companion.needsHands(question)
            case .youtube, .brief, .readAloud, .remind, .memory, .tiko: continue
            case .open(let name) where Desktop.appURL(name) == nil && Desktop.site(name) == nil: return true
            case .point(let name), .click(let name):
                if Desktop.find(Desktop.cleanLabel(name)) == nil {
                    Debug.log("no local match for “\(Desktop.cleanLabel(name))” among \(Desktop.elements(limit: 250).count) items in \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
                    return true
                }
            default: continue
            }
        }
        return false
    }

    /// Replays saved steps. Returns false (and forgets the routine) if anything doesn't work any more.
    private func replay(_ routine: Routines.Routine) async -> Bool {
        Debug.log("replaying routine: \(routine.steps.map(\.tool))")
        caption = "On it, I’ve done this before…"
        for step in routine.steps {
            if Task.isCancelled { return false }
            let result = await tool(step.tool, step.arguments)
            if ["Failed", "Not ", "Unknown"].contains(where: result.hasPrefix) {
                Debug.log("routine step \(step.tool) failed: \(result.prefix(120)); planning fresh")
                return false
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return true
    }

    /// Runs one tool the AI asked for and reports back in plain words.
    private func tool(_ name: String, _ arguments: [String: Any]) async -> String {
        let text = { (key: String) in (arguments[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        mood = .act
        do {
            switch name {
            case "open_app" where Desktop.isFront(text("name")):
                return "\(text("name")) is already in front, nothing to open. \(Desktop.snapshot())"
            case "mac_status":
                return Desktop.status()
            case "set_reminder":
                let date = Life.when(text("when")) ?? Life.when("in " + text("when"))
                guard let date else { return "Failed: couldn't understand the time \(text("when"))." }
                return try await perform(.remind(date, text("note")))
            case "tiko_settings":
                return applySetting(text("change"))
            case "app_search":
                caption = "Searching for \(text("query"))…"
                let app = text("app").isEmpty ? nil : text("app")
                return try await Media.search(text("query"), in: app) + " " + Desktop.snapshot()
            case "play_music":
                caption = "Finding \(text("query"))…"
                return try await Media.play(text("query"), in: text("app").isEmpty ? "Spotify" : text("app"))
            case "media":
                switch text("action") {
                case "next": Media.next()
                case "previous": Media.previous()
                default: Media.playPause()
                }
                return "Pressed \(text("action")). Now playing: \(Media.nowPlaying() ?? "unknown")."
            case "look":
                caption = "Taking a look…"
                let (picture, _) = try await Desktop.snapshotJPEG()
                return "What the screen shows: " + (try await brain.see(text("question") + " Answer briefly.", image: picture))
            case "click_visual":
                caption = "Looking for \(text("description"))…"
                let (picture, frame) = try await Desktop.snapshotJPEG()
                guard let box = try await brain.find(text("description"), image: picture, frame: frame) else {
                    return "Failed: couldn't see \(text("description")) on screen."
                }
                let center = Desktop.eventPoint(box)
                try await Desktop.glide(to: center)
                try await Task.sleep(for: .milliseconds(120))
                Desktop.click(at: center)
                lastTarget = ScreenLabel(text: text("description"), rect: box)
                try await Task.sleep(for: .milliseconds(800))
                return "Clicked \(text("description")). \(Desktop.snapshot())"
            case "open_app" where Desktop.appURL(text("name")) == nil:
                let options = Apps.alternatives(to: text("name")).map(\.name)
                choices = options
                return "Failed: \(text("name")) isn't installed." + (options.isEmpty ? " Tell the user." :
                    " Installed alternatives: \(options.joined(separator: ", ")). Stop and ask the user which one to use; don't search the web.")
            case "list_menus":
                let menus = Apps.menus()
                return menus.isEmpty ? "This app has no menus I can read." : "Menu commands: " + menus.joined(separator: " | ")
            case "press_menu":
                let result = try Apps.press(text("path"))
                try await Task.sleep(for: .milliseconds(600))
                return result + " " + Desktop.snapshot()
            case "run_shortcut":
                caption = "Running \(text("name"))…"
                return Apps.runShortcut(text("name"))
            case "list_shortcuts":
                let list = Apps.shortcuts()
                return list.isEmpty ? "The user has no shortcuts." : "Shortcuts: " + list.prefix(60).joined(separator: ", ")
            case "open_app":
                caption = "Opening \(text("name"))…"
                try await Desktop.open(text("name"))
                try await Task.sleep(for: .milliseconds(700))
                return "Opened \(text("name")). \(Desktop.snapshot())"
            case "open_url":
                caption = "Going to \(text("url"))…"
                if AXIsProcessTrusted() { try await Desktop.visit(text("url"), app: arguments["app"] as? String) }
                else { try await Desktop.openURL(text("url"), app: arguments["app"] as? String) }
                return "Went to \(text("url")). \(Desktop.snapshot())"
            case "web_search":
                caption = "Searching for \(text("query"))…"
                if AXIsProcessTrusted() { try await Desktop.visit(text("query")) }
                else {
                    var parts = URLComponents(string: "https://www.google.com/search")!
                    parts.queryItems = [URLQueryItem(name: "q", value: text("query"))]
                    try await Desktop.openURL(parts.url!.absoluteString)
                }
                return "Searched for \(text("query")). \(Desktop.snapshot())"
            case "type_text":
                lastTyped = text("text")
                caption = "Typing…"
                try await Desktop.type(text("text")) { [weak self] rect in self?.bubble.show(target: rect, ring: false) }
                return "Typed it."
            case "press_key" where text("key") == "return" && Companion.inChatApp() && lastTyped != nil:
                return askBeforeSending { try Desktop.press("return") }
            case "click" where Companion.inChatApp() && text("label").lowercased().contains("send"):
                let label = text("label")
                return askBeforeSending {
                    if let target = Desktop.find(label) {
                        Desktop.click(at: CGPoint(x: target.frame.midX, y: target.frame.midY))
                    } else {
                        try await Desktop.click(try await Desktop.locate(label))
                    }
                }
            case "press_key":
                try Desktop.press(text("key"))
                try await Task.sleep(for: .milliseconds(700))
                return "Pressed \(text("key")). \(Desktop.snapshot())"
            case "scroll":
                try Desktop.requireControl()
                CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                        wheel1: text("direction") == "up" ? 9 : -9, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(400))
                return "Scrolled \(text("direction")). \(Desktop.snapshot())"
            case "highlight":
                let label = try await Desktop.locate(text("label"))
                let note = text("note").isEmpty ? label.text : text("note")
                caption = note
                bubble.highlight(label.rect, note: String(note.prefix(60)))
                return "Drew a box around “\(label.text)” with the note “\(note)”."
            case "click" where Desktop.find(text("label")) != nil:
                let target = Desktop.find(text("label"))!
                let cocoa = Desktop.cocoaRect(target.frame)
                caption = "Clicking \(target.title)…"
                let risky = Companion.riskyWords
                let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
                if risky.contains(where: target.title.lowercased().contains), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    bubble.highlight(cocoa, note: "Say “confirm” to click")
                    try await Desktop.glide(to: center)
                    pending = (ScreenLabel(text: target.title, rect: cocoa), pid, Date())
                    return "Not clicked yet: “\(target.title)” needs the user to say confirm first. Tell them that."
                }
                try await Desktop.press(target)
                try await Task.sleep(for: .milliseconds(900))
                lastTarget = ScreenLabel(text: target.title, rect: cocoa)
                return "Clicked the \(target.role) “\(target.title)”. \(Desktop.snapshot())"
            case "highlight" where Desktop.find(text("label")) != nil, "point" where Desktop.find(text("label")) != nil:
                let target = Desktop.find(text("label"))!
                let note = text("note").isEmpty ? target.title : text("note")
                caption = note
                bubble.highlight(Desktop.cocoaRect(target.frame), note: String(note.prefix(60)))
                lastTarget = ScreenLabel(text: target.title, rect: Desktop.cocoaRect(target.frame))
                if name == "point" { try await Desktop.glide(to: CGPoint(x: target.frame.midX, y: target.frame.midY)) }
                return "Marked the \(target.role) “\(target.title)”."
            case "click", "point":
                let found = try? await Desktop.locate(text("label"))
                if found == nil && name == "click" && brain.connected.contains(.gemini) {
                    // No readable name on screen: look at the picture instead.
                    return await tool("click_visual", ["description": text("label")])
                }
                let label: ScreenLabel
                if let found { label = found } else { label = try await Desktop.locate(text("label")) }
                caption = name == "click" ? "Clicking \(label.text)…" : "Here’s \(label.text)."
                if name == "point" {
                    bubble.highlight(label.rect, note: label.text)
                    try await Desktop.glide(to: Desktop.eventPoint(label.rect))
                    return "Pointed at \(label.text)."
                }
                let risky = Companion.riskyWords
                if risky.contains(where: label.text.lowercased().contains), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    bubble.highlight(label.rect, note: "Say “confirm” to click")
                    try await Desktop.glide(to: Desktop.eventPoint(label.rect))
                    pending = (label, pid, Date())
                    return "Not clicked yet: “\(label.text)” needs the user to say confirm first. Tell them that."
                }
                try await Desktop.click(label)
                return "Clicked \(label.text)."
            case "read_screen":
                caption = "Looking at your screen…"
                let things = Desktop.elements(limit: 45).map { "- \($0.role): \($0.title)" }
                let seen = (try? await Desktop.read().map(\.text).joined(separator: " · ")) ?? ""
                var report = Desktop.context()
                if !things.isEmpty { report += "\nThings you can click (pass the exact text to click/highlight):\n" + things.joined(separator: "\n") }
                if !seen.isEmpty { report += "\nOther visible text: " + String(seen.prefix(things.count > 15 ? 600 : 1400)) }
                return report
            case "wait":
                let seconds = min(4, max(0.2, arguments["seconds"] as? Double ?? 1))
                try await Task.sleep(for: .seconds(seconds))
                return "Waited. \(Desktop.context())"
            default:
                return "Unknown tool \(name)."
            }
        } catch {
            return "Failed: \(error.localizedDescription)"
        }
    }

    private func perform(_ action: Action) async throws -> String {
        mood = .act
        switch action {
        case .open(let app) where Desktop.site(app) == nil && Desktop.isFront(app):
            recentApp = (app, Date())
            return "You’re already in \(app)."
        case .open(let name) where Desktop.site(name) != nil:
            // A website, not an app: open the site itself in the preferred browser.
            let address = Desktop.site(name)!
            recentApp = (name, Date())
            caption = "Opening \(name)…"
            try await Desktop.visit(address, app: name.lowercased() == "youtube" ? Memory.app("Videos and YouTube") ?? Memory.browser : Memory.browser)
            recentAction("opened \(address)")
            return "Here’s \(name.capitalized)."
        case .open(let app) where Desktop.appURL(app) == nil && !["downloads", "documents", "desktop", "home"].contains(app.lowercased()):
            let options = Apps.alternatives(to: app).map(\.name)
            guard !options.isEmpty else { throw TikoError("I couldn’t find \(app) on this Mac.") }
            choices = options
            let list = options.count == 1 ? options[0] : options.dropLast().joined(separator: ", ") + " or " + options.last!
            return "You don’t have \(app). Want me to open \(list) instead?"
        case .open(let app):
            recentApp = (app, Date())
            recentAction("opened \(app)")
            if let known = Apps.named(app), known.kind == "browser" { Memory.noticed(known.name, for: "Browser") }
            caption = "Opening \(app)…"
            try await Desktop.open(app)
            return "Opened \(app)."
        case .search(let raw) where AXIsProcessTrusted():
            // "search for X on Spotify", or right after "open Spotify": search inside that app, not the browser.
            var query = raw
            var app: String?
            if let range = raw.range(of: #"\s+(?:on|in)\s+([A-Za-z][\w .]{1,30})$"#, options: .regularExpression) {
                let name = raw[range].replacingOccurrences(of: #"^\s+(?:on|in)\s+"#, with: "", options: .regularExpression)
                if Desktop.appURL(name) != nil, !Desktop.browsers.contains(Bundle(url: Desktop.appURL(name)!)?.bundleIdentifier ?? "") {
                    app = name
                    query = String(raw[..<range.lowerBound])
                }
            }
            if let recent = recentApp, Date().timeIntervalSince(recent.when) < 30, recent.name.lowercased().contains("youtube") {
                var parts = URLComponents(string: "https://www.youtube.com/results")!
                parts.queryItems = [URLQueryItem(name: "search_query", value: query)]
                try await Desktop.visit(parts.url!.absoluteString, app: Memory.app("Videos and YouTube") ?? Memory.browser)
                return "Here’s YouTube for \(query)."
            }
            if app == nil, let recent = recentApp, Date().timeIntervalSince(recent.when) < 20, Desktop.appURL(recent.name) != nil { app = recent.name }
            if app == nil, let front = NSWorkspace.shared.frontmostApplication, !Desktop.browsers.contains(front.bundleIdentifier ?? ""),
               front.bundleIdentifier != Bundle.main.bundleIdentifier, Media.searchLinks[front.bundleIdentifier ?? ""] != nil {
                app = front.localizedName
            }
            caption = "Searching for \(query)…"
            if let app {
                recentAction("searched \(app) for \(query)")
                return try await Media.search(query, in: app)
            }
            try await Desktop.visit(query)
            recentAction("searched the web for \(query)")
            return "Searching for \(query)."
        case .media(let command) where command.hasPrefix("spotify"):
            let response = try await Spotify.control(command)
            recentAction(response)
            return response
        case .media(let what):
            switch what {
            case "next": Media.next()
            case "previous": Media.previous()
            default: Media.playPause()
            }
            recentAction("media \(what)")
            return what == "pause" ? "Paused." : what == "play" ? "Playing." : what == "next" ? "Next song." : "Previous song."
        case .volume(let change):
            let now = Media.volume ?? 50
            switch change {
            case "up": Media.setVolume(now + 15); return "Volume \(min(100, now + 15))."
            case "down": Media.setVolume(now - 15); return "Volume \(max(0, now - 15))."
            case "mute": Media.setMuted(true); return "Muted."
            case "unmute": Media.setMuted(false); return "Sound’s back."
            default: Media.setVolume(Int(change) ?? now); return "Volume \(Int(change) ?? now)."
            }
        case .play(let query, let app):
            caption = "Finding \(query) on \(app)…"
            recentApp = (app, Date())
            do {
                let result = try await Media.play(query, in: app)
                recentAction("played \(query) on \(app)")
                return result
            } catch where !Task.isCancelled && app.lowercased() == "music" && Desktop.isFront(app) && brain.connected.contains(.gemini) {
                // No readable play button: look at the screen and press the top result's play button.
                let result = await tool("click_visual", ["description": "the play button on the top result for \(query)"])
                if result.hasPrefix("Failed") { throw error }
                recentAction("played \(query) on \(app)")
                return "Playing \(query)."
            }
        case .tiko("apple"):
            return await brain.testApple()
        case .tiko(let change):
            return applySetting(change)
        case .nowPlaying:
            return Media.nowPlaying().map { "That’s \($0)." } ?? "Nothing seems to be playing in Spotify or Music."
        case .search(let query):
            var parts = URLComponents(string: "https://www.google.com/search")!
            parts.queryItems = [URLQueryItem(name: "q", value: query)]
            guard let url = parts.url, NSWorkspace.shared.open(url) else { throw TikoError("Couldn’t open your browser.") }
            return "Searching for \(query)."
        case .type(let text):
            caption = "Typing…"
            try await Desktop.type(text) { [weak self] rect in self?.bubble.show(target: rect, ring: false) }
            return "Typed it."
        case .shortcut(let name):
            try Desktop.requireControl()
            if name.hasPrefix("scroll") {
                CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                        wheel1: name == "scroll down" ? -9 : 9, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
            } else if let key = Action.shortcuts[name] { try Desktop.key(key) }
            else { try Desktop.key(48, flags: name == "next tab" ? .maskControl : [.maskControl, .maskShift]) }
            return "Done."
        case .point(let name), .click(let name):
            let clicking = action == .click(name)
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let label: ScreenLabel
            if let element = Desktop.find(Desktop.cleanLabel(name)) {
                label = ScreenLabel(text: element.title, rect: Desktop.cocoaRect(element.frame))
            } else {
                label = try await Desktop.locate(Desktop.cleanLabel(name), exact: clicking)
            }
            try Task.checkCancellation()
            lastTarget = label
            _ = pid
            if clicking {
                // You asked for this click yourself, so Tiko just does it.
                try await Desktop.click(label)
                return "Clicked \(label.text)."
            }
            bubble.highlight(label.rect, note: label.text)
            if AXIsProcessTrusted() { try await Desktop.glide(to: Desktop.eventPoint(label.rect)) }
            return "Here’s \(label.text)."
        case .confirm:
            guard let target = pending, Date().timeIntervalSince(target.date) < 45 else {
                throw TikoError("There’s no recent click to confirm.")
            }
            pending = nil
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else {
                throw TikoError("You switched apps, so I didn’t click. Ask me again.")
            }
            try await Desktop.click(target.label)
            lastTarget = target.label
            return "Clicked \(target.label.text)."
        case .time: return Date().formatted(date: .omitted, time: .shortened)
        case .status: return Desktop.status()
        case .read, .screen:
            caption = "Reading the display…"
            let text = try await Desktop.read().map(\.text).joined(separator: "\n")
            try Task.checkCancellation()
            guard !text.isEmpty else { throw TikoError("I couldn’t read text on this screen.") }
            if case .screen(let question) = action {
                mood = .think
                return try await brain.answer(question, screen: text, remember: false)
            }
            return String(text.prefix(1300))
        case .question(let question):
            mood = .think
            return try await brain.answer(question)
        case .remember(let note):
            if let learned = Memory.learn(from: note) { return learned }
            Memory.add(String(note.prefix(300)), to: "Notes")
            return "Got it, I’ve added that to my memory."
        case .recall, .memory("show"):
            let facts = ["About you", "People", "Apps you prefer", "Notes"].flatMap { Memory.lines(in: $0) }
                .map { $0.dropFirst(2).replacingOccurrences(of: ":", with: " is") }
            return facts.isEmpty ? "I don’t know much about you yet. Tell me things like “my mom is saved as Mummy on WhatsApp”."
                : "Here’s what I know: " + facts.prefix(8).joined(separator: ". ") + ". Say “open your memory” to see it all."
        case .memory(let request) where request == "open":
            Memory.open()
            return "Here’s my memory file. You can edit it, and I’ll read your changes."
        case .memory(let request):
            let phrase = String(request.dropFirst("forget:".count))
            let removed = Memory.forget(phrase)
            return removed > 0 ? "Forgotten." : "I didn’t have anything about \(phrase)."
        case .forget:
            Memory.reset()
            Routines.forgetAll()
            brain.clear()
            return "I’ve cleared my memory and kept just your app preferences."
        case .brief:
            caption = "Getting your day together…"
            return await Life.brief()
        case .readAloud:
            caption = "Reading…"
            let text = try await Life.readable()
            guard !text.isEmpty else { throw TikoError("I couldn’t find text to read here.") }
            return text
        case .remind(let date, let note):
            addReminder(date, Life.reminderNote(note))
            return "Reminder saved."
        case .youtube(let query):
            caption = "Finding \(query) on YouTube…"
            let browser = Memory.app("Videos and YouTube") ?? Memory.browser
            recentAction("played \(query) on YouTube in \(browser ?? "the browser")")
            return try await Life.youtube(query, in: browser)
        case .help: return "Try “open Safari”, “scroll down”, “point to Share”, or “summarize my screen”."
        case .stop, .sleep, .bye: return ""
        }
    }

    private func respond(_ raw: String, problem: Bool = false) {
        let text = Voice.natural(raw)
        Debug.log("said: \(text.prefix(300))")
        lastReply = text
        caption = text
        mood = problem ? .puzzled : .happy
        result = problem ? "Needs attention" : "Last reply"
        if talking {
            if !problem { mood = .speak }
            speaking = text
            Voice.shared.speak(text) { [weak self] in
                guard let self else { return }
                if self.mood == .speak { self.mood = .happy }
                self.finish(delay: .milliseconds(550))
            }
        } else { finish(delay: .seconds(pending == nil ? 4 : 1)) }
    }

    private func finish(delay: Duration) {
        timer = Task {
            try? await Task.sleep(for: leaving ? .milliseconds(250) : delay)
            guard !Task.isCancelled else { return }
            if leaving {
                leaving = false
                voiceSession = false
                bubble.leave()
                Debug.log("said goodbye and left the screen")
                listener?.reset()
                mood = active ? .ready : .sleep
                caption = active ? "Say “Hey Tiko” or type below." : "Type a request or enable hands-free mode."
                return
            }
            if active && voiceSession && (followUp || pending != nil) {
                listener?.listen()
                mood = .listen
                caption = "Listening…"
            } else { idle() }
        }
    }
}

// Only development builds may emit sensitive diagnostics.
enum Debug {
    static func log(_ line: @autoclosure () -> String) {
        #if DEBUG
        if CommandLine.arguments.contains("--debug") { print(line()) }
        #endif
    }
}

// Voice training, like setting up "Hey Siri": record three takes of "Hey Tiko",
// pick the strictest wake sensitivity that still catches them, and learn how
// Apple's transcriber spells this person's "Tiko".
@MainActor
final class Trainer: ObservableObject {
    static let phrases = ["Hey Tiko", "Tiko, open Safari", "Hey Tiko, what time is it?"]
    @Published var take = 0
    @Published var level: Float = 0
    @Published var status = ""
    @Published var busy = false
    @Published var trained = UserDefaults.standard.bool(forKey: "voiceTrained")
    private var engine: AVAudioEngine?
    private var clip: [Float] = []

    func run(_ companion: Companion) {
        guard !busy else { return }
        busy = true
        status = ""
        companion.pauseForTraining()
        Task {
            defer {
                stop()
                busy = false
                take = 0
                level = 0
                companion.resumeAfterTraining()
            }
            do {
                try listen()
                var takes: [[Float]] = []
                try await Task.sleep(for: .milliseconds(400))
                for number in 1...3 {
                    clip = []
                    take = number
                    try await Task.sleep(for: .seconds(number == 1 ? 2.6 : 3.4))
                    takes.append(clip)
                    take = 0
                    try await Task.sleep(for: .milliseconds(600))
                }
                stop()
                status = "Learning your voice…"
                var variants = Listener.learned
                var named = 0
                for sample in takes {
                    let dictation = Dictation { _ in }
                    dictation.feed(sample)
                    let heard = (try? await dictation.finish()) ?? ""
                    Debug.log("training heard: \(heard)")
                    if let name = Listener.spokenName(heard), Listener.soundsLikeName(name) {
                        variants.insert(name)
                        named += 1
                    }
                }
                var best: (hits: Int, threshold: Float) = (0, 0.05)
                for threshold: Float in [0.25, 0.2, 0.16, 0.12, 0.09, 0.07, 0.05, 0.035, 0.025, 0.018] {
                    let hits = try takes.filter { try Listener.detects($0, threshold: threshold) }.count
                    if hits > best.hits { best = (hits, threshold) }
                    if hits == takes.count { break }
                }
                Debug.log("training: name heard in \(named)/3, quick detector \(best.hits)/3 at \(best.threshold), learned \(variants.sorted())")
                guard named > 0 else {
                    throw TikoError("I couldn’t hear “Hey Tiko”. Get a little closer, pause any music, and try again.")
                }
                if best.hits > 0 { UserDefaults.standard.set(max(0.015, best.threshold * 0.8), forKey: "wakeThreshold") }
                UserDefaults.standard.set(Array(variants.prefix(8)), forKey: "nameVariants")
                UserDefaults.standard.set(true, forKey: "voiceTrained")
                trained = true
                status = named >= 2 ? "Tuned to your voice." : "Tuned. Train again in a quieter spot for better results."
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func listen() throws {
        let audio = AVAudioEngine()
        let node = audio.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw TikoError("Connect a microphone first.") }
        let converter = MonoConverter()
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            let samples = converter.convert(buffer)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.take > 0, !samples.isEmpty else { return }
                    self.clip += samples
                    let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
                    self.level = min(1, rms * 14)
                }
            }
        }
        try audio.start()
        engine = audio
    }

    private func stop() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
    }
}
