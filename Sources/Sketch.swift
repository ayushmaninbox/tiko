import AppKit
import SwiftUI

// A see-through layer over each screen where Tiko draws boxes, notes and an arrow from
// itself to what it's showing you. Clicks pass straight through to your apps.
@MainActor
final class Sketch: ObservableObject {
    struct Mark: Identifiable {
        let id = UUID()
        let rect: CGRect      // screen coordinates, bottom-left origin
        let note: String
    }

    @Published private(set) var marks: [Mark] = []
    @Published private(set) var origin: CGPoint?
    private var windows: [NSWindow] = []
    private var fade: Task<Void, Never>?

    func add(_ rect: CGRect, note: String, from tip: CGPoint?) {
        fade?.cancel()
        origin = tip
        marks.append(Mark(rect: rect.insetBy(dx: -8, dy: -6), note: note))
        if marks.count > 6 { marks.removeFirst() }
        present()
        fade = Task {
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { clear() }
        }
    }

    func clear() {
        fade?.cancel()
        withAnimation(.easeOut(duration: 0.25)) { marks = [] }
        origin = nil
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if marks.isEmpty { for window in windows { window.orderOut(nil) } }
        }
    }

    private func present() {
        if windows.count != NSScreen.screens.count {
            windows.forEach { $0.orderOut(nil) }
            windows = NSScreen.screens.map { screen in
                let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                window.backgroundColor = .clear
                window.isOpaque = false
                window.hasShadow = false
                window.ignoresMouseEvents = true
                window.level = .floating
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                window.contentView = NSHostingView(rootView: Drawing(canvas: self, screen: screen.frame))
                return window
            }
        }
        for (window, screen) in zip(windows, NSScreen.screens) {
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
        }
    }
}

private struct Drawing: View {
    @ObservedObject var canvas: Sketch
    let screen: CGRect

    /// Screen coordinates (bottom-left origin) to this window's SwiftUI space (top-left origin).
    private func local(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX - screen.minX, y: screen.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(canvas.marks) { mark in
                let box = local(mark.rect)
                if let origin = canvas.origin, mark.id == canvas.marks.last?.id {
                    Arrow(from: CGPoint(x: origin.x - screen.minX, y: screen.maxY - origin.y), to: box)
                }
                Box(note: mark.note).frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
            }
        }
        .frame(width: screen.width, height: screen.height)
        .allowsHitTesting(false)
    }
}

private struct Box: View {
    let note: String
    @LocalState private var shown = false

    var body: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.pear.opacity(0.1))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.pear, lineWidth: 3))
            .shadow(color: Color.pear.opacity(0.55), radius: 8)
            .overlay(alignment: .topLeading) {
                if !note.isEmpty {
                    Text(note)
                        .font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(Color.ink)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.pear, in: Capsule())
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .fixedSize()
                        .offset(x: -2, y: -32)
                }
            }
            .scaleEffect(shown ? 1 : 1.25)
            .opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.spring(duration: 0.35, bounce: 0.35)) { shown = true } }
    }
}

private struct Arrow: View {
    let from: CGPoint
    let to: CGRect
    @LocalState private var drawn: CGFloat = 0

    private var end: CGPoint {
        CGPoint(x: min(max(from.x, to.minX), to.maxX), y: min(max(from.y, to.minY), to.maxY))
    }

    private var control: CGPoint {
        let midX: CGFloat = (from.x + end.x) / 2
        let midY: CGFloat = (from.y + end.y) / 2
        return CGPoint(x: midX + (end.y - from.y) * 0.25, y: midY - (end.x - from.x) * 0.25)
    }

    private func wing(_ turn: CGFloat) -> CGPoint {
        let angle: CGFloat = atan2(end.y - control.y, end.x - control.x)
        return CGPoint(x: end.x - 14 * cos(angle + turn), y: end.y - 14 * sin(angle + turn))
    }

    var body: some View {
        ZStack {
            Path { path in
                path.move(to: from)
                path.addQuadCurve(to: end, control: control)
            }
            .trim(from: 0, to: drawn)
            .stroke(Color.pear, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [1, 9]))
            .shadow(color: .black.opacity(0.4), radius: 2)
            Path { path in
                path.move(to: wing(-0.5))
                path.addLine(to: end)
                path.addLine(to: wing(0.5))
            }
            .stroke(Color.pear, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            .opacity(drawn > 0.95 ? 1 : 0)
        }
        .onAppear { withAnimation(.easeOut(duration: 0.45)) { drawn = 1 } }
    }
}

// Tiko as the cursor: while Tiko works, the one Tiko (with its speech bubble) rides on the real
// pointer, tip on the exact click point. The moment you move the mouse yourself, Tiko slips away.
@MainActor
final class Pointer: ObservableObject {
    static let shared = Pointer()
    @Published var taps = 0
    /// True near the right edge: Tiko faces the other way and its bubble sits on the left.
    @Published var flipped = false
    weak var overlay: Overlay?
    /// Called when you grab the mouse while Tiko is using it: the task stops.
    var onTakeover: () -> Void = {}
    private(set) var riding = false
    var gliding = false { didSet { if gliding { path = nil } else { settled = Date() } } }
    private var expected: CGPoint?
    /// The glide's start and end, so lag along the path isn't mistaken for you grabbing the mouse.
    var path: (from: CGPoint, to: CGPoint)?
    private var settled = Date.distantPast
    private var timer: Timer?

    /// Screen point (top-left origin, as mouse events use) to Cocoa's bottom-left origin.
    static func cocoa(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
    }

    func show() {
        guard let overlay else { return }
        expected = NSEvent.mouseLocation
        overlay.ride(at: NSEvent.mouseLocation)
        guard !riding else { return }
        riding = true
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { Pointer.shared.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    /// Called by every glide step, so Tiko and its bubble travel with the pointer.
    func moved(to point: CGPoint) {
        let spot = Pointer.cocoa(point)
        expected = spot
        overlay?.ride(at: spot)
    }

    func tap() { taps += 1 }

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }

    func stop() {
        riding = false
        gliding = false
        expected = nil
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let mouse = NSEvent.mouseLocation
        guard let expected else { return }
        // Right after a glide the reported position is still catching up.
        if !gliding && Date().timeIntervalSince(settled) < 0.45 { return }
        let away: CGFloat
        if gliding, let path {
            // Mid-glide, only leaving the path counts (the pointer lags a few steps behind Tiko).
            away = Pointer.distance(from: mouse, toSegment: path.from, path.to)
        } else {
            away = hypot(mouse.x - expected.x, mouse.y - expected.y)
        }
        if away > (gliding ? 60 : 8) {
            // You moved the mouse: Tiko stops what it was doing and your cursor is yours again.
            Debug.log("you moved the mouse, so Tiko stopped")
            stop()
            overlay?.vanish()
            onTakeover()
        }
    }
}
