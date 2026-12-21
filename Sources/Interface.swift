import AppKit
import SwiftUI

let projectURL = URL(string: "https://github.com/ayushmaninbox/tiko")!

@MainActor
final class Overlay {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
    private let ring = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: true)
    let canvas = Sketch()

    /// Where Tiko's pointy tip is right now, in screen coordinates.
    var tip: CGPoint? { panel.isVisible ? CGPoint(x: panel.frame.minX + 12, y: panel.frame.maxY - 12) : nil }

    /// Flies Tiko next to something and draws a labelled box around it with an arrow.
    func highlight(_ target: CGRect, note: String) {
        show(target: target, ring: false)
        Task {
            try? await Task.sleep(for: .milliseconds(260))
            canvas.add(target, note: note, from: tip)
        }
    }

    /// Puts Tiko's tip exactly on a screen point (Cocoa coordinates), bubble alongside.
    func ride(at point: CGPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let flip = point.x + 340 > (screen?.visibleFrame.maxX ?? .infinity)
        if Pointer.shared.flipped != flip { Pointer.shared.flipped = flip }
        let x = flip ? point.x - (344 - 11) : point.x - 11
        panel.setFrame(CGRect(x: x, y: point.y - 104 + 10.5, width: 344, height: 104), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// You took the mouse back: Tiko fades away and its drawings go with it.
    func vanish() {
        ring.orderOut(nil)
        canvas.clear()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }, completionHandler: { [panel] in
            MainActor.assumeIsolated {
                if !Pointer.shared.riding { panel.orderOut(nil) }
                panel.alphaValue = 1
            }
        })
    }

    init(_ companion: Companion) {
        for window in [panel, ring] {
            window.backgroundColor = .clear
            window.isOpaque = false
            window.ignoresMouseEvents = true
            window.level = .floating
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        }
        panel.contentView = NSHostingView(rootView: Bubble(companion: companion, pointer: Pointer.shared))
        ring.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Color.pear, lineWidth: 3).shadow(color: .black.opacity(0.6), radius: 2).padding(3))
    }

    func show(target: CGRect? = nil, ring showRing: Bool = true) {
        Pointer.shared.overlay = self
        if Pointer.shared.riding {
            // Tiko is the cursor right now: keep it on the pointer, only draw the ring.
            if let target, showRing {
                ring.setFrame(target.insetBy(dx: -10, dy: -8), display: true)
                ring.orderFrontRegardless()
            }
            panel.orderFrontRegardless()
            return
        }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        // Sit beside the target, on whichever side has room.
        let anchor = target.map { rect in
            rect.maxX + 360 < bounds.maxX ? CGPoint(x: rect.maxX + 40, y: rect.midY + 20) : CGPoint(x: rect.minX - 384, y: rect.midY + 20)
        } ?? CGPoint(x: bounds.midX-172, y: bounds.minY+130)
        Pointer.shared.flipped = target.map { $0.maxX + 360 >= bounds.maxX } ?? false
        let frame = CGRect(x: min(max(bounds.minX, anchor.x), bounds.maxX-344),
                           y: min(max(bounds.minY, anchor.y-96), bounds.maxY-104), width: 344, height: 104)
        if let target, showRing {
            ring.setFrame(target.insetBy(dx: -10, dy: -8), display: true)
            ring.orderFrontRegardless()
        }
        panel.setFrame(frame, display: true, animate: panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        panel.orderFrontRegardless()
    }
    func hide() {
        Pointer.shared.stop()
        panel.orderOut(nil)
        ring.orderOut(nil)
        canvas.clear()
    }

    /// Goodbye: Tiko drops down and fades off the screen.
    func leave() {
        Pointer.shared.stop()
        ring.orderOut(nil)
        canvas.clear()
        guard panel.isVisible else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { hide(); return }
        let start = panel.frame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(start.offsetBy(dx: 0, dy: -60), display: true)
        }, completionHandler: { [panel] in
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                panel.alphaValue = 1
                panel.setFrame(start, display: false)
            }
        })
    }
}

struct Bubble: View {
    @ObservedObject var companion: Companion
    @ObservedObject var pointer: Pointer
    @LocalState private var squish = false
    @LocalState private var ripple = false

    private var character: some View {
        Tiko(mood: companion.mood, level: companion.level).frame(width: 50, height: 50)
            .scaleEffect(x: pointer.flipped ? -1 : 1, y: 1)
            .scaleEffect(squish ? 0.82 : 1, anchor: pointer.flipped ? .topTrailing : .topLeading)
            .overlay(alignment: pointer.flipped ? .topTrailing : .topLeading) {
                // A ring pops from Tiko's tip on every click.
                Circle().strokeBorder(Color.pear, lineWidth: 3).frame(width: 30, height: 30)
                    .scaleEffect(ripple ? 1.5 : 0.3).opacity(ripple ? 0 : 0.9)
                    .offset(x: pointer.flipped ? 15 - 5 : 5 - 15, y: 4.5 - 15)
            }
    }

    private var caption: some View {
        Text(companion.caption)
            .font(.system(size: 14, weight: .medium, design: .rounded)).lineLimit(4).minimumScaleFactor(0.8)
            .contentTransition(.opacity).animation(.easeOut(duration: 0.2), value: companion.caption)
            .padding(.horizontal, 15).padding(.vertical, 10)
            .foregroundStyle(Color.cream).background(Color.ink.opacity(0.96), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.pear.opacity(0.45), lineWidth: 1))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if pointer.flipped { caption; character } else { character; caption }
        }
        .shadow(color: .black.opacity(0.24), radius: 4, y: 2)
        .padding(6).frame(width: 344, height: 104, alignment: pointer.flipped ? .topTrailing : .topLeading)
        .onChange(of: pointer.taps) {
            ripple = false
            withAnimation(.spring(duration: 0.12)) { squish = true }
            withAnimation(.easeOut(duration: 0.45)) { ripple = true }
            Task {
                try? await Task.sleep(for: .milliseconds(130))
                withAnimation(.spring(duration: 0.22, bounce: 0.5)) { squish = false }
            }
        }
    }
}

struct Pill: ButtonStyle {
    var primary = false
    /// Stretch to share a row evenly instead of using the standard width.
    var fill = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold, design: .rounded))
            .lineLimit(1).padding(.horizontal, fill ? 10 : 16)
            .frame(minWidth: fill ? 0 : 104, maxWidth: fill ? .infinity : nil).frame(height: 32)
            .foregroundStyle(primary ? Color.ink : Color.pear)
            .background(primary ? Color.pear : Color.pear.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.pear.opacity(primary ? 0 : 0.35), lineWidth: 1)).clipShape(Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

extension Color {
    static let mist = Color.cream.opacity(0.62)
    static let card = Color.white.opacity(0.055)
}

/// Accessory apps have no Edit menu. Route shortcuts only to the active text editor.
@MainActor
enum TextEditing {
    static func handle(_ event: NSEvent, in window: NSWindow, board: NSPasteboard = .general) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let editor = window.firstResponder as? NSTextView, editor.isEditable else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "v":
            guard let value = board.string(forType: .string) else { NSSound.beep(); return true }
            editor.insertText(value, replacementRange: editor.selectedRange())
        case "c": editor.copy(nil)
        case "x": editor.cut(nil)
        case "z": editor.undoManager?.undo()
        default: return false
        }
        return true
    }
}

@MainActor
final class SetupWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        TextEditing.handle(event, in: self) || super.performKeyEquivalent(with: event)
    }
}

struct Setup: View {
    @ObservedObject var companion: Companion
    @ObservedObject var brain: Brain
    @ObservedObject var trainer: Trainer
    let done: () -> Void
    @LocalState private var demo = Mood.awake
    @LocalState private var voiceReady = false
    @LocalState private var voiceBusy = false
    @LocalState private var voiceIssue = ""
    @LocalState private var personaID = Persona.current.id
    @LocalState private var playing: String?
    @LocalState private var keys: [Brain.Provider: String] = [:]
    @LocalState private var keyIssue: [Brain.Provider: String] = [:]
    @LocalState private var checking: Brain.Provider?

    enum Page: String, CaseIterable {
        case start = "Start here", customize = "Voice & access", online = "Online AI"
    }
    @LocalState var page: Page = .start
    @LocalState private var watching = false
    @LocalState private var checked = false
    @LocalState private var lastCheck: Date?

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 4) {
                ForEach(Page.allCases, id: \.self) { tab in
                    Button {
                        page = tab
                    } label: {
                        Text(tab.rawValue).font(.system(size: 13, weight: .semibold, design: .rounded))
                            .frame(maxWidth: .infinity).frame(height: 32)
                            .foregroundStyle(page == tab ? Color.ink : Color.cream)
                            .background(page == tab ? Color.pear : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(page == tab ? .isSelected : [])
                }
            }.padding(4).background(Color.card, in: Capsule()).padding(.horizontal, 22).padding(.top, 15)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch page {
                    case .start:
                        section("ON THIS MAC", detail: brain.connected.isEmpty ? "No API key needed" : "Online AI also enabled")
                        appleCard
                        section("HANDS-FREE", detail: "Optional")
                        step(1, "mic.fill", "Listen for “Hey Tiko”", "Use your microphone to ask out loud. You can always type instead.",
                             ready: companion.active, button: companion.micAccess ? "Enable" : "Allow") {
                            companion.requestMic()
                        }
                        step(2, "waveform", "Speech recognition", voiceIssue.isEmpty
                             ? (voiceReady ? "Your Mac can turn speech into text." : "Get Apple’s speech files directly in Tiko.")
                             : voiceIssue, ready: voiceReady, button: voiceBusy ? "Getting…" : "Get") {
                            guard !voiceBusy else { return }
                            voiceBusy = true
                            Task {
                                do { try await Dictation.install(); voiceIssue = "" } catch { voiceIssue = error.localizedDescription }
                                voiceReady = await Dictation.ready()
                                voiceBusy = false
                            }
                        }
                    case .customize:
                        section("CONTROL YOUR MAC", detail: "Optional permissions")
                        step(3, "cursorarrow.click.2", "Control apps", "Allow Accessibility to type, scroll and click.",
                             ready: companion.control, button: "Allow") { companion.settings("Accessibility") }
                        step(4, "viewfinder", "Read the screen", "Allow screen recording to read visible text and find buttons.",
                             ready: companion.screen, button: "Allow") {
                            if !CGRequestScreenCaptureAccess() { companion.settings("ScreenCapture") }
                            companion.refresh()
                        }
                        training
                        section("PICK TIKO’S VOICE", detail: "Tap to listen")
                        voices
                    case .online:
                        section("ONLINE AI", detail: brain.connected.isEmpty ? "Optional" : "Connected")
                        Text("Skip this tab to keep AI processing on your Mac. Connecting a provider can send requests, memory, app details and screen content to it. Keys are saved in a local file.")
                            .font(.system(size: 12)).foregroundStyle(Color.mist).fixedSize(horizontal: false, vertical: true)
                        ForEach(Brain.Provider.allCases) { provider in keyRow(provider) }
                    }
                }.padding(.horizontal, 22).padding(.bottom, 14)
            }.id(page)
            .frame(height: min(422, max(240, (NSScreen.main?.visibleFrame.height ?? 800) - 310)))
            footer
        }
        .frame(width: 560).background(Color.ink).foregroundStyle(Color.cream)
        .preferredColorScheme(.dark).tint(.pear)
        .onAppear { watching = NSApp.keyWindow is SetupWindow }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if event.object is SetupWindow { watching = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { event in
            if event.object is SetupWindow { watching = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if event.object is SetupWindow { keys.removeAll(); keyIssue.removeAll(); watching = false; page = .start }
        }
        .task(id: watching) {
            guard watching else { return }
            while !Task.isCancelled {
                companion.refresh()
                voiceReady = await Dictation.ready()
                if brain.localState == .waiting { checked = false }
                if !checked && brain.localState == .available && !Task.isCancelled {
                    checked = true
                    await brain.testApple()
                    if Task.isCancelled { checked = false }
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Hey, I’m Tiko.").font(.system(size: 38, weight: .heavy, design: .rounded)).tracking(-1.2)
                Text("Try “Set a timer for five minutes” right away.")
                    .font(.system(size: 14, weight: .medium, design: .rounded)).opacity(0.78)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Image(nsImage: menuIcon(.ready)).renderingMode(.template)
                    Text("Find me in your menu bar").font(.system(size: 12, weight: .semibold, design: .rounded))
                }
                .padding(.horizontal, 10).frame(height: 26).background(Color.ink.opacity(0.1), in: Capsule()).padding(.top, 6)
            }
            Spacer(minLength: 0)
            Button {
                let states = Mood.allCases
                demo = states[(states.firstIndex(of: demo)! + 1) % states.count]
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.ink)
                    Tiko(mood: demo, level: 0.6).frame(width: 78, height: 78).offset(x: 4, y: 4)
                }.frame(width: 100, height: 100)
            }
            .buttonStyle(.plain).help("Tap to see Tiko’s moods")
        }
        .foregroundStyle(Color.ink).padding(.horizontal, 28).padding(.vertical, 16)
        .background(Color.pear)
    }

    private var training: some View {
        HStack(spacing: 13) {
            badge(icon: "person.wave.2.fill", ready: trainer.trained && !trainer.busy)
            VStack(alignment: .leading, spacing: 4) {
                Text("Teach Tiko your voice").font(.system(size: 14, weight: .semibold, design: .rounded))
                if trainer.take > 0 {
                    HStack(spacing: 8) {
                        Text("Say “\(Trainer.phrases[trainer.take - 1])”").font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Color.pear)
                        HStack(spacing: 4) {
                            ForEach(1...3, id: \.self) { index in
                                Circle().fill(index <= trainer.take ? Color.pear : Color.cream.opacity(0.18)).frame(width: 7, height: 7)
                            }
                        }
                    }
                    Capsule().fill(Color.cream.opacity(0.1)).frame(width: 220, height: 5)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.pear).frame(width: max(5, 220 * CGFloat(trainer.level)), height: 5)
                                .animation(.linear(duration: 0.08), value: trainer.level)
                        }
                } else {
                    Text(!trainer.status.isEmpty ? trainer.status : trainer.trained ? "Tuned to your voice. Retrain if Tiko starts missing you."
                         : "Say three short phrases so Tiko learns how you say its name, like setting up Hey Siri.")
                        .font(.system(size: 12))
                        .foregroundStyle(trainer.status.contains("couldn’t") ? Color.coral : Color.mist)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if trainer.busy {
                Text(trainer.take > 0 ? "\(trainer.take) of 3" : "Learning…")
                    .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(Color.pear)
                    .frame(minWidth: 104).frame(height: 32)
            } else if trainer.trained && !trainer.status.contains("couldn’t") {
                Button("Retrain") { trainer.run(companion) }.buttonStyle(Pill())
            } else {
                Button("Start") { trainer.run(companion) }.buttonStyle(Pill())
                    .disabled(!companion.micAccess).opacity(companion.micAccess ? 1 : 0.45)
            }
        }
        .padding(12)
        .background(trainer.trained ? Color.pear.opacity(0.07) : Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(trainer.trained ? Color.pear.opacity(0.32) : Color.cream.opacity(0.08), lineWidth: 1))
    }

    private func section(_ title: String, detail: String) -> some View {
        HStack {
            Text(title).font(.system(size: 11, weight: .bold, design: .rounded)).tracking(1.4)
            Spacer()
            Text(detail).font(.system(size: 11, weight: .semibold, design: .rounded)).opacity(0.7)
        }
        .foregroundStyle(Color.pear).padding(.horizontal, 4).padding(.top, 14).padding(.bottom, 2)
    }

    private var voices: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
            ForEach(Persona.all) { persona in
                let chosen = persona.id == personaID
                Button {
                    personaID = persona.id
                    UserDefaults.standard.set(persona.id, forKey: "persona")
                    playing = persona.id
                    Voice.shared.speak(persona.intro, as: persona) { if playing == persona.id { playing = nil } }
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle().fill(chosen ? Color.pear : Color.pear.opacity(0.12))
                            Image(systemName: playing == persona.id ? "waveform" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(chosen ? Color.ink : Color.pear)
                                .symbolEffect(.variableColor.iterative, isActive: playing == persona.id)
                        }.frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(persona.name).font(.system(size: 14, weight: .semibold, design: .rounded))
                            Text(persona.vibe).font(.system(size: 11)).foregroundStyle(Color.mist)
                        }
                        Spacer(minLength: 0)
                        if chosen { Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy)).foregroundStyle(Color.pear) }
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(chosen ? Color.pear.opacity(0.08) : Color.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(chosen ? Color.pear.opacity(0.45) : Color.cream.opacity(0.08), lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(persona.name), \(persona.vibe). Plays a preview.")
            }
        }
    }

    private var appleCard: some View {
        let verified = brain.localState == .verified
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                badge(icon: "apple.intelligence", ready: verified)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Apple Intelligence").font(.system(size: 15, weight: .bold, design: .rounded))
                    Text(brain.testingApple ? "Testing on this Mac…" : brain.localState.title)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.pear)
                }
                Spacer()
                Button(verified ? "Test again" : "Test locally") {
                    Task { await brain.testApple(); lastCheck = Date() }
                }.buttonStyle(Pill()).disabled(brain.testingApple)
            }
            if let lastCheck, !verified && !brain.testingApple {
                Text("Last checked at \(lastCheck.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 11)).foregroundStyle(Color.mist)
            }
            Text(brain.localState == .waiting
                 ? "macOS prepares this automatically. Stay on Wi-Fi and power. Check that Siri and your Mac use the same supported language. Timers and voice commands already work without this model."
                 : brain.appleStatus)
                .font(.system(size: 12)).foregroundStyle(Color.mist).fixedSize(horizontal: false, vertical: true)
            if !verified {
                HStack(spacing: 16) {
                    Button("Open Siri settings ↗") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!)
                    }.buttonStyle(.plain)
                    Link("Apple’s guide ↗", destination: URL(string: "https://support.apple.com/en-us/121115")!)
                }.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.pear)
            }
        }
        .padding(13).background(Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.pear.opacity(0.24), lineWidth: 1))
    }

    private func keyRow(_ provider: Brain.Provider) -> some View {
        let connected = brain.connected.contains(provider)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 13) {
                badge(icon: provider == .gemini ? "sparkles.rectangle.stack" : "bolt.fill", ready: connected)
                VStack(alignment: .leading, spacing: 3) {
                    Text(provider.title).font(.system(size: 14, weight: .semibold, design: .rounded))
                    Text(connected ? "\(provider.role). Connected." : provider.role + ". Optional.")
                        .font(.system(size: 12)).foregroundStyle(Color.mist)
                }
                Spacer(minLength: 8)
                if connected {
                    Button("Remove") { brain.disconnect(provider) }.buttonStyle(Pill())
                } else {
                    Link(destination: provider.keyPage) {
                        Text("Get key ↗").font(.system(size: 13, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 16).frame(minWidth: 104).frame(height: 32)
                            .foregroundStyle(Color.pear).background(Color.pear.opacity(0.12), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.pear.opacity(0.35), lineWidth: 1))
                    }.buttonStyle(.plain).clipShape(Capsule())
                }
            }
            if !connected {
                HStack(spacing: 8) {
                    SecureField("Paste your \(provider.title) key", text: Binding(get: { keys[provider] ?? "" }, set: { keys[provider] = $0; keyIssue[provider] = nil }))
                        .textFieldStyle(.plain).font(.system(size: 13, design: .monospaced))
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .disabled(checking == provider)
                    Button("Paste") {
                        guard let key = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !key.isEmpty else { keyIssue[provider] = "Copy a key first, then paste it here."; return }
                        keys[provider] = key
                        keyIssue[provider] = nil
                    }.buttonStyle(.plain).foregroundStyle(Color.pear).disabled(checking == provider)
                        .accessibilityLabel("Paste \(provider.title) key")
                    Button(checking == provider ? "Checking…" : "Connect") {
                        checking = provider
                        keyIssue[provider] = nil
                        Task {
                            do { try await brain.connect(provider, key: keys[provider] ?? ""); keys[provider] = nil }
                            catch { keyIssue[provider] = error.localizedDescription }
                            checking = nil
                        }
                    }.buttonStyle(Pill())
                        .disabled(checking != nil || (keys[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity((keys[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                }
                if let issue = keyIssue[provider] {
                    Text(issue).font(.system(size: 11)).foregroundStyle(Color.coral)
                }
            }
        }
        .padding(12)
        .background(connected ? Color.pear.opacity(0.07) : Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(connected ? Color.pear.opacity(0.32) : Color.cream.opacity(0.08), lineWidth: 1))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(companion.active ? "Try saying “Hey Tiko, what time is it?”" : "You can also type to Tiko anytime.")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                HStack(spacing: 10) {
                    Link("Setup guide ↗", destination: projectURL)
                }.font(.system(size: 11, weight: .medium)).tint(.pear)
            }
            Spacer()
            Button("Start using Tiko", action: done).buttonStyle(Pill(primary: true))
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(Color.white.opacity(0.035))
        .overlay(alignment: .top) { Rectangle().fill(Color.cream.opacity(0.08)).frame(height: 1) }
    }

    private func badge(_ number: Int = 0, icon: String, ready: Bool, optional: Bool = false) -> some View {
        ZStack {
            Circle().fill(ready ? Color.pear : Color.pear.opacity(0.12))
            Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ready ? Color.ink : Color.pear)
        }.frame(width: 38, height: 38)
    }

    private func done(_ ready: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy))
            Text("Ready").font(.system(size: 13, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(Color.pear).frame(minWidth: 104).frame(height: 32)
        .accessibilityLabel("Ready")
    }

    private func step(_ number: Int, _ icon: String, _ title: String, _ subtitle: String, ready: Bool,
                      button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 13) {
            badge(number, icon: icon, ready: ready)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold, design: .rounded))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Color.mist).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if ready { done(true) } else { Button(button, action: action).buttonStyle(Pill()) }
        }
        .padding(12)
        .background(ready ? Color.pear.opacity(0.07) : Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(ready ? Color.pear.opacity(0.32) : Color.cream.opacity(0.08), lineWidth: 1))
        .animation(.easeOut(duration: 0.2), value: ready)
    }
}

struct Menu: View {
    @ObservedObject var companion: Companion
    @ObservedObject var brain: Brain
    var setup: () -> Void
    var settings: () -> Void = {}
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.ink)
                    Tiko(mood: companion.mood, level: companion.level).frame(width: 42, height: 42).offset(x: 2, y: 2)
                }.frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 2) {
                    Text("tiko").font(.system(size: 26, weight: .heavy, design: .rounded)).tracking(-1)
                    HStack(spacing: 5) {
                        Circle().fill(Color.ink).frame(width: 6, height: 6)
                            .opacity([Mood.sleep].contains(companion.mood) ? 0.35 : 1)
                        Text(companion.mood.rawValue).font(.system(size: 12, weight: .semibold, design: .rounded))
                    }.opacity(0.75)
                }
                Spacer()
                if ![Mood.sleep, .ready].contains(companion.mood) {
                    Button("Stop") { companion.cancel() }.buttonStyle(Ink())
                }
            }
            .foregroundStyle(Color.ink).padding(.horizontal, 14).padding(.vertical, 12)
            .background(Color.pear, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: Color.pear.opacity(0.25), radius: 10, y: 3)
            .padding(.horizontal, 12).padding(.top, 14)
            VStack(alignment: .leading, spacing: 12) {
                Text(companion.mood == .speak || companion.caption == companion.lastReply ? (companion.active ? "Say “Hey Tiko” or type below." : "Type a request below.") : companion.caption).font(.system(size: 13)).foregroundStyle(Color.mist).lineLimit(2)
                    .padding(.top, 2)
                HStack(spacing: 8) {
                    TextField("Ask or tell Tiko…", text: $companion.input).textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .onSubmit { companion.submit(companion.input) }
                    Button { companion.submit(companion.input) } label: {
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .heavy)).foregroundStyle(Color.ink)
                            .frame(width: 26, height: 26).background(Color.pear, in: Circle())
                    }.buttonStyle(.plain).accessibilityLabel("Send")
                        .opacity(companion.input.isEmpty ? 0.45 : 1)
                }
                .padding(.leading, 12).padding(.trailing, 6).frame(height: 40)
                .background(Color.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.pear.opacity(0.3), lineWidth: 1))
                if !companion.reminders.isEmpty { reminderCard }
                VStack(spacing: 10) {
                    setting("Listen for “Hey Tiko”", Binding(get: { companion.active }, set: { enabled in
                        if enabled { companion.start() } else { companion.disable() }
                    }))
                    setting("Speak replies", $companion.talking)
                    setting("Keep listening for follow-ups", $companion.followUp)
                    setting("Open at login", Binding(get: { companion.atLogin }, set: companion.login))
                }
                .font(.system(size: 13)).padding(12)
                .background(Color.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                HStack(spacing: 8) {
                    Button(action: settings) { Label("Settings", systemImage: "slider.horizontal.3") }
                        .buttonStyle(Pill(fill: true))
                    Button(action: setup) { Label("Setup", systemImage: "checklist") }
                        .buttonStyle(Pill(fill: true))
                    Button { NSApp.terminate(nil) } label: {
                        Image(systemName: "power").font(.system(size: 13, weight: .bold))
                            .frame(width: 32, height: 32)
                            .foregroundStyle(Color.pear).background(Color.pear.opacity(0.12), in: Circle())
                            .overlay(Circle().strokeBorder(Color.pear.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain).help("Quit Tiko").accessibilityLabel("Quit Tiko")
                }
                .labelStyle(.titleAndIcon)
            }.padding(16)
        }
        .padding(.bottom, 2)
        .frame(width: 330).background(Color.ink).foregroundStyle(Color.cream).preferredColorScheme(.dark)
        .toggleStyle(.switch).controlSize(.small).tint(.pear)
    }
}

extension Menu {
    /// Upcoming reminders and timers with a live countdown.
    var reminderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("REMINDERS  ·  \(companion.reminders.count)").font(.system(size: 10.5, weight: .bold, design: .rounded)).tracking(1.3).foregroundStyle(Color.pear)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(companion.reminders) { reminder in
                            HStack(spacing: 10) {
                                Image(systemName: reminder.text.isEmpty ? "timer" : "bell.fill").font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(Color.pear).frame(width: 28, height: 28).background(Color.pear.opacity(0.14), in: Circle())
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(reminder.text.isEmpty ? "Timer" : reminder.text).font(.system(size: 13, weight: .semibold, design: .rounded)).lineLimit(1)
                                    Text(Menu.countdown(reminder.when, now: context.date)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.mist)
                                }
                                Spacer(minLength: 4)
                                Button { companion.cancelReminder(reminder) } label: {
                                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.mist)
                                        .frame(width: 24, height: 24).background(Color.white.opacity(0.06), in: Circle())
                                }.buttonStyle(.plain).accessibilityLabel("Cancel reminder")
                            }.frame(height: 34)
                        }
                    }
                }.frame(height: CGFloat(max(0, min(3, companion.reminders.count) * 40 - 6)))
            }
        }
        .padding(12).background(Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    static func remaining(_ when: Date, now: Date) -> String {
        let seconds = Int(ceil(when.timeIntervalSince(now)))
        guard seconds > 0 else { return "now" }
        if seconds >= 86400 { return String(format: "%dd %02dh", seconds / 86400, (seconds / 3600) % 24) }
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func countdown(_ when: Date, now: Date) -> String {
        when <= now ? "now" : "in " + remaining(when, now: now)
    }

    func setting(_ title: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: value).labelsHidden()
        }
    }
}

struct Ink: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold, design: .rounded))
            .padding(.horizontal, 14).frame(height: 30)
            .foregroundStyle(Color.pear).background(Color.ink, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Tiko's quick settings card: opened by voice ("change your voice", "open your settings") or from the panel.
struct QuickSettings: View {
    @ObservedObject var companion: Companion
    var close: () -> Void
    @LocalState private var chosen = Persona.current.id
    @LocalState private var playing: String?
    @LocalState private var speed = UserDefaults.standard.object(forKey: "voiceSpeed") as? Double ?? 1

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.ink)
                    Tiko(mood: playing == nil ? .ready : .speak, level: 0.6).frame(width: 36, height: 36).offset(x: 2, y: 2)
                }.frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Make Tiko yours").font(.system(size: 18, weight: .heavy, design: .rounded))
                    Text("Tap a voice to hear it. Changes apply right away.").font(.system(size: 11, weight: .medium)).opacity(0.7)
                }
                Spacer()
            }
            .foregroundStyle(Color.ink).padding(12)
            .background(Color.pear, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            label("VOICE")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(Persona.all) { persona in
                    let selected = persona.id == chosen
                    Button {
                        chosen = persona.id
                        companion.applySetting("voice:\(persona.id)")
                        playing = persona.id
                        Voice.shared.speak(persona.intro, as: persona) { if playing == persona.id { playing = nil } }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: playing == persona.id ? "waveform" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .symbolEffect(.variableColor.iterative, isActive: playing == persona.id)
                                .frame(height: 16)
                            Text(persona.name).font(.system(size: 13, weight: .bold, design: .rounded))
                            Text(persona.vibe).font(.system(size: 9.5, weight: .medium)).opacity(0.7).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity).frame(height: 68)
                        .foregroundStyle(selected ? Color.ink : Color.cream)
                        .background(selected ? Color.pear : Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(selected ? Color.clear : Color.cream.opacity(0.08), lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(persona.name), \(persona.vibe)")
                }
            }

            label("SPEAKING SPEED")
            HStack(spacing: 6) {
                ForEach([("Slower", 0.88, "slower"), ("Normal", 1.0, "normal"), ("Faster", 1.14, "faster")], id: \.0) { option in
                    let selected = abs(speed - option.1) < 0.01
                    Button(option.0) {
                        speed = option.1
                        companion.applySetting("speed:\(option.2)")
                        Voice.shared.speak("This is how fast I’ll talk.") {}
                    }
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .frame(maxWidth: .infinity).frame(height: 32)
                    .foregroundStyle(selected ? Color.ink : Color.cream)
                    .background(selected ? Color.pear : Color.clear, in: Capsule())
                    .contentShape(Capsule())
                    .buttonStyle(.plain)
                }
            }
            .padding(4).background(Color.card, in: Capsule())

            label("BEHAVIOUR")
            VStack(spacing: 10) {
                setting("Speak replies out loud", $companion.talking)
                setting("Listen for “Hey Tiko”", Binding(get: { companion.active }, set: { $0 ? companion.start() : companion.disable() }))
                setting("Keep listening for follow-ups", $companion.followUp)
            }
            .font(.system(size: 13)).padding(12)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack {
                Text("Tip: say “Hey Tiko, use Leo” or “talk slower” anytime.").font(.system(size: 11)).foregroundStyle(Color.mist)
                Spacer()
                Button("Done", action: close).buttonStyle(Pill(primary: true))
            }
        }
        .padding(14).frame(width: 360)
        .background(Color.ink).foregroundStyle(Color.cream).preferredColorScheme(.dark)
        .toggleStyle(.switch).controlSize(.small).tint(.pear)
        .onChange(of: companion.personaChanged) {
            chosen = Persona.current.id
            speed = UserDefaults.standard.object(forKey: "voiceSpeed") as? Double ?? 1
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5, weight: .bold, design: .rounded)).tracking(1.3).foregroundStyle(Color.pear)
    }

    private func setting(_ title: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: value).labelsHidden()
        }
    }
}
