import AppKit
import SwiftUI

typealias LocalState<Value> = State<Value>

enum Mood: String, CaseIterable {
    case sleep = "Resting", ready = "Ready", awake = "Hello!", listen = "Listening"
    case think = "Thinking", speak = "Speaking", act = "Working", happy = "Done", puzzled = "Needs help"
}

extension Color {
    static let pear = Color(red: 0.81, green: 0.94, blue: 0.3)
    static let coral = Color(red: 1, green: 0.55, blue: 0.42)
    static let cream = Color(red: 1, green: 0.974, blue: 0.91)
    static let ink = Color(red: 0.105, green: 0.105, blue: 0.12)
}

// Tiko's cursor silhouette in a 100×100 box. Shared by the character and the menu-bar icon.
func tikoBody() -> Path {
    var body = Path()
    body.move(to: CGPoint(x: 10, y: 9))
    body.addQuadCurve(to: CGPoint(x: 65, y: 29), control: CGPoint(x: 11, y: 7))
    body.addQuadCurve(to: CGPoint(x: 57, y: 40), control: CGPoint(x: 72, y: 32))
    body.addCurve(to: CGPoint(x: 61, y: 92), control1: CGPoint(x: 95, y: 47), control2: CGPoint(x: 96, y: 87))
    body.addCurve(to: CGPoint(x: 31, y: 53), control1: CGPoint(x: 31, y: 96), control2: CGPoint(x: 28, y: 79))
    body.addQuadCurve(to: CGPoint(x: 20, y: 55), control: CGPoint(x: 21, y: 68))
    body.closeSubpath()
    return body
}

// A transparent template outline of Tiko, so it follows light, dark and tinted menu bars.
func menuIcon(_ mood: Mood) -> NSImage {
    let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.translateBy(x: 0.6, y: 0.3)
        context.scaleBy(x: 0.205, y: 0.205)
        context.setStrokeColor(NSColor.black.cgColor)
        context.setFillColor(NSColor.black.cgColor)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.addPath(tikoBody().cgPath)
        context.setLineWidth(7.5)
        context.strokePath()
        for (x, y) in [(48.0, 62.0), (65.0, 56.0)] {
            if mood == .sleep {
                context.move(to: CGPoint(x: x - 5, y: y))
                context.addQuadCurve(to: CGPoint(x: x + 5, y: y - 1), control: CGPoint(x: x, y: y + 5))
                context.setLineWidth(5.5)
                context.strokePath()
            } else {
                context.fillEllipse(in: CGRect(x: x - 4.5, y: y - 7, width: 9, height: 14))
            }
        }
        if mood == .listen || mood == .speak {
            context.fillEllipse(in: CGRect(x: 52, y: 70, width: 10, height: 9))
        } else {
            context.move(to: CGPoint(x: 66, y: 79))
            context.addQuadCurve(to: CGPoint(x: 76, y: 68), control: CGPoint(x: 74, y: 78))
            context.setLineWidth(6)
            context.strokePath()
        }
        return true
    }
    image.isTemplate = true
    return image
}

struct Tiko: View {
    let mood: Mood
    var level: Float = 0
    @Environment(\.accessibilityReduceMotion) private var reduce
    @LocalState private var blink = false
    @LocalState private var bounce = false

    var body: some View {
        let running = !reduce && [.think, .speak, .listen, .act].contains(mood)
        TimelineView(.animation(minimumInterval: 1/24, paused: !running)) { time in
            Canvas { context, size in
                let t = running ? time.date.timeIntervalSinceReferenceDate : 0
                let pulse = CGFloat((sin(t * 8) + 1) / 2)
                context.scaleBy(x: size.width / 100, y: size.height / 100)
                let ink = GraphicsContext.Shading.color(.ink)
                let pear = GraphicsContext.Shading.color(.pear)
                let body = tikoBody()
                context.stroke(body, with: .color(.cream), style: StrokeStyle(lineWidth: 8, lineJoin: .round))
                context.fill(body, with: .color(.cream))
                context.stroke(body, with: ink, style: StrokeStyle(lineWidth: 4.7, lineJoin: .round))
                func line(_ a: CGPoint, _ b: CGPoint, _ color: GraphicsContext.Shading, _ width: CGFloat = 4, bend: CGFloat = 0) {
                    var path = Path()
                    path.move(to: a)
                    path.addQuadCurve(to: b, control: CGPoint(x: (a.x+b.x)/2, y: (a.y+b.y)/2 + bend))
                    context.stroke(path, with: color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
                for index in 0...1 {
                    let x: CGFloat = index == 0 ? 48 : 65
                    let y: CGFloat = index == 0 ? 62 : 56
                    if mood == .happy || blink || mood == .sleep {
                        line(CGPoint(x: x-4,y: y+1), CGPoint(x: x+4,y: y-1), ink, 3.2, bend: mood == .happy ? -7 : 4)
                    } else {
                        let dx = mood == .think ? 2 * pulse : (mood == .act ? -2 : 0)
                        let height: CGFloat = mood == .awake ? 14 : 11
                        context.fill(Path(ellipseIn: CGRect(x: x-4+dx, y: y-height/2, width: 8, height: height)), with: ink)
                        context.fill(Path(ellipseIn: CGRect(x: x-2+dx, y: y-3.5, width: 2.5, height: 2.5)), with: .color(.white))
                    }
                }
                line(CGPoint(x: 68,y: 79), CGPoint(x: 77,y: 68), pear, 5, bend: 4)
                if mood == .speak {
                    context.fill(Path(ellipseIn: CGRect(x: 54, y: 69, width: 9, height: 3 + 7 * pulse)), with: ink)
                }
                switch mood {
                case .listen, .speak:
                    for index in 0...2 {
                        let x = CGFloat(74 + 8 * index)
                        let volume = mood == .listen ? CGFloat(level) : pulse
                        let height = 5 + (index == 1 ? 18 : 10) * (0.2 + volume)
                        line(CGPoint(x: x,y: 19-height/2), CGPoint(x: x,y: 19+height/2), pear, 5)
                    }
                case .act:
                    for i in 0...2 {
                        let y = CGFloat(i*7 + 15)
                        line(CGPoint(x: 74+pulse*5, y: y), CGPoint(x: 95, y: y+4), pear, 3)
                    }
                case .think:
                    for i in 0...2 {
                        let y = 16 + 4 * sin(t*6 - Double(i))
                        context.fill(Path(ellipseIn: CGRect(x: Double(66+i*11), y: y, width: 7, height: 7)), with: pear)
                    }
                case .awake, .happy:
                    for angle in [-1.3, -0.9, -0.48] {
                        line(CGPoint(x: 62+14*cos(angle), y: 34+14*sin(angle)),
                             CGPoint(x: 62+27*cos(angle), y: 34+27*sin(angle)), .color(mood == .happy ? .pear : .coral))
                    }
                case .puzzled:
                    context.draw(Text("?").font(.system(size: 32, weight: .heavy, design: .rounded)).foregroundColor(.coral), at: CGPoint(x: 80,y: 16))
                default: break
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .rotationEffect(.degrees(reduce ? 0 : mood == .puzzled ? 9 : mood == .listen ? -4 : 0), anchor: .topLeading)
        .scaleEffect(bounce && !reduce ? 1.09 : 1, anchor: .topLeading)
        .animation(.spring(duration: 0.23), value: bounce)
        .animation(.easeInOut(duration: 0.18), value: mood)
        .task(id: mood) {
            bounce = mood == .awake || mood == .happy
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled else { return }
            bounce = false
            blink = false
            while !reduce && !Task.isCancelled && mood != .sleep {
                try? await Task.sleep(for: .seconds(6))
                if Task.isCancelled { return }
                blink = true
                try? await Task.sleep(for: .milliseconds(115))
                blink = false
            }
        }
        .accessibilityLabel("Tiko, \(mood.rawValue)")
    }
}
