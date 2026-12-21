import SwiftUI

@main
@MainActor
enum Icon {
    static func main() throws {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: ".build/Tiko.iconset")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let art = ZStack {
            RoundedRectangle(cornerRadius: 98, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.25), .ink], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 98, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 3))
                .frame(width: 420, height: 420).shadow(color: .black.opacity(0.3), radius: 8, y: 6)
            Tiko(mood: .ready).frame(width: 335, height: 335).offset(x: 9)
        }.frame(width: 512, height: 512)
        for size in [16, 32, 128, 256, 512] {
            for factor in [1, 2] {
                let render = ImageRenderer(content: art)
                render.scale = CGFloat(size * factor) / 512
                let name = "icon_\(size)x\(size)" + (factor == 2 ? "@2x" : "") + ".png"
                let bitmap = NSBitmapImageRep(cgImage: render.cgImage!)
                try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
            }
        }
    }
}
