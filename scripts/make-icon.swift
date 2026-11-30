import AppKit
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let sizes = [16, 32, 128, 256, 512]
for size in sizes {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 512)
        transform.concat()
        let background = NSBezierPath(roundedRect: NSRect(x: 28, y: 28, width: 456, height: 456), xRadius: 104, yRadius: 104)
        NSGradient(starting: NSColor(srgbRed: 0.12, green: 0.25, blue: 0.48, alpha: 1), ending: NSColor(srgbRed: 0.11, green: 0.55, blue: 0.65, alpha: 1))?.draw(in: background, angle: -55)
        // Two keycaps and a small arrow suggest input mapping.
        for x in [CGFloat(77), CGFloat(283)] {
            let key = NSBezierPath(roundedRect: NSRect(x: x, y: 164, width: 152, height: 160), xRadius: 32, yRadius: 32)
            NSColor.white.withAlphaComponent(0.18).setFill(); key.fill()
            NSColor.white.withAlphaComponent(0.8).setStroke(); key.lineWidth = 6; key.stroke()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 82, weight: .semibold), .foregroundColor: NSColor.white]
        for (glyph, x) in [("⌃", CGFloat(153)), ("⌘", CGFloat(359))] {
            let text = glyph as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: x - size.width / 2, y: 244 - size.height / 2), withAttributes: attributes)
        }
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 235, y: 244)); arrow.line(to: NSPoint(x: 275, y: 244))
        arrow.move(to: NSPoint(x: 263, y: 257)); arrow.line(to: NSPoint(x: 276, y: 244)); arrow.line(to: NSPoint(x: 263, y: 231))
        NSColor.white.setStroke(); arrow.lineWidth = 6; arrow.lineCapStyle = .round; arrow.stroke()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("Icon rendering failed") }
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try png.write(to: folder.appendingPathComponent(name))
    }
}
