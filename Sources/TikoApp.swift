import SwiftUI

@main
@MainActor
final class TikoApp: NSObject, NSApplicationDelegate {
    private let companion = Companion()
    private var item: NSStatusItem!
    private let popover = FloatingPanel()
    private let settingsCard = FloatingPanel()
    private var setupWindow: NSWindow?
    private var previousApp: NSRunningApplication?

    static func main() {
        let app = NSApplication.shared
        // A local readiness check for support and testing. No microphone or desktop actions.
        if CommandLine.arguments.contains("--test-apple") {
            Task { @MainActor in
                let brain = Brain()
                print("Online providers configured: \(brain.connected.count)")
                print(await brain.testApple())
                app.terminate(nil)
            }
            app.setActivationPolicy(.prohibited)
            app.run()
            return
        }
        let delegate = TikoApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = menuIcon(.sleep)
        item.button?.toolTip = "Tiko"
        item.button?.setAccessibilityLabel("Tiko")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        companion.countdownChanged = { [weak self] title, count in
            guard let button = self?.item.button else { return }
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.title = title
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            button.setAccessibilityLabel(count == 0 ? "Tiko" : "Tiko, \(count) scheduled, next in \(title)")
        }
        companion.iconChanged = { [weak self] mood in
            self?.item.button?.image = menuIcon(mood)
            self?.item.button?.toolTip = "Tiko · \(mood.rawValue)"
        }
        companion.dismissPanel = { [weak self] in
            guard let self else { return }
            if popover.isShown {
                popover.performClose(nil)
                if NSApp.isActive { previousApp?.activate() }
            }
        }
        popover.host(Menu(companion: companion, brain: companion.brain, setup: { [weak self] in self?.setup() },
                          settings: { [weak self] in self?.showSettings() }))
        settingsCard.host(QuickSettings(companion: companion, close: { [weak self] in self?.settingsCard.performClose(nil) }))
        companion.showSettings = { [weak self] in self?.showSettings() }
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.showSettings() }
        } else if CommandLine.arguments.contains("--panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.toggle() }
        } else if !UserDefaults.standard.bool(forKey: "welcomed") { setup() }
        companion.resume()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { setup() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        companion.suspend()
        Voice.shared.stop()
    }

    @objc private func toggle() {
        if NSApp.currentEvent?.type == .leftMouseUp || NSApp.currentEvent?.type == .leftMouseDown {
            FloatingPanel.iconX = NSEvent.mouseLocation.x
        }
        if popover.isShown { popover.performClose(nil); return }
        if setupWindow?.isVisible == true { setupWindow?.orderOut(nil) }
        if let app = NSWorkspace.shared.frontmostApplication, app != .current { previousApp = app }
        companion.refresh()
        guard let button = item.button else { return }
        NSApp.activate()
        popover.show(below: button)
    }

    private func showSettings() {
        popover.performClose(nil)
        guard let button = item.button else { return }
        companion.refresh()
        settingsCard.show(below: button)
    }

    private func setup() {
        popover.performClose(nil)
        if setupWindow == nil {
            let root = Setup(companion: companion, brain: companion.brain, trainer: companion.trainer) { [weak self] in
                UserDefaults.standard.set(true, forKey: "welcomed")
                self?.setupWindow?.close()
                self?.toggle()
            }
            let host = NSHostingController(rootView: root)
            let window = SetupWindow(contentViewController: host)
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = "Set up Tiko"
            window.isReleasedWhenClosed = false
            window.setContentSize(host.view.fittingSize)
            window.center()
            setupWindow = window
        }
        companion.refresh()
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
    }
}


/// Tiko's menu-bar panel: a rounded card floating a little below the menu bar, under Tiko's icon.
/// It closes when you click anywhere else, like a menu.
@MainActor
final class FloatingPanel {
    private final class Window: NSPanel {
        override var canBecomeKey: Bool { true }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            TextEditing.handle(event, in: self) || super.performKeyEquivalent(with: event)
        }
    }

    private let window = Window(contentRect: CGRect(x: 0, y: 0, width: 330, height: 400),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var watcher: Any?
    var isShown: Bool { window.isVisible }

    init() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.isMovable = false
    }

    private var top: CGFloat?
    /// Where you last clicked Tiko's menu-bar icon.
    static var iconX: CGFloat? {
        get { UserDefaults.standard.object(forKey: "iconX") as? CGFloat }
        set { UserDefaults.standard.set(newValue, forKey: "iconX") }
    }

    func host<Content: View>(_ content: Content) {
        let controller = NSHostingController(rootView: content
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .focusEffectDisabled())
        controller.sizingOptions = [.preferredContentSize]
        window.contentViewController = controller
        window.styleMask = [.borderless, .nonactivatingPanel]
        // When reminders make the panel taller, grow downward and keep the top just under the menu bar.
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let top = self.top, abs(self.window.frame.maxY - top) > 0.5 else { return }
                self.window.setFrameTopLeftPoint(CGPoint(x: self.window.frame.minX, y: top))
            }
        }
    }

    func show(below button: NSStatusBarButton) {
        guard let view = window.contentView, let buttonWindow = button.window, let screen = buttonWindow.screen ?? NSScreen.main else { return }
        let size = view.fittingSize
        top = screen.visibleFrame.maxY - 8
        // macOS can report the status icon at the far left, so use where you last clicked Tiko's icon,
        // or the right side of the menu bar where status icons live.
        var anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        if anchor.midX < 60 {
            let x = FloatingPanel.iconX ?? (screen.visibleFrame.maxX - 260)
            anchor = CGRect(x: x - 10, y: anchor.minY, width: 20, height: anchor.height)
        }
        let gap: CGFloat = 8
        let x = min(max(screen.visibleFrame.minX + 8, anchor.midX - size.width / 2), screen.visibleFrame.maxX - size.width - 8)
        let frame = CGRect(x: x, y: screen.visibleFrame.maxY - gap - size.height, width: size.width, height: size.height)
        window.setFrame(frame.offsetBy(dx: 0, dy: 6), display: true)
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
            window.animator().setFrame(frame, display: true)
        }
        watcher = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.performClose(nil) }
        }
    }

    func performClose(_ sender: Any?) {
        if let watcher { NSEvent.removeMonitor(watcher) }
        watcher = nil
        guard window.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; window.animator().alphaValue = 0 }, completionHandler: { [window] in
            MainActor.assumeIsolated { window.orderOut(nil); window.alphaValue = 1 }
        })
    }
}
