// Draw the same stepped level scale used by the master fader.
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let factor = CGFloat(pixels) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
        let base = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                                xRadius: 190, yRadius: 190)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowOffset = NSSize(width: 0, height: -14)
        shadow.shadowBlurRadius = 22
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.black.setFill()
        base.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.05, green: 0.08, blue: 0.17, alpha: 1),
                   ending: NSColor(srgbRed: 0.19, green: 0.25, blue: 0.34, alpha: 1))!.draw(in: base, angle: 90)
        NSColor.white.withAlphaComponent(0.2).setStroke()
        base.lineWidth = 6
        base.stroke()
        for (i, height) in [156, 284, 444, 284, 544, 284, 156].enumerated() {
            let bar = NSBezierPath(roundedRect: NSRect(x: 210 + i * 90, y: 512 - height / 2, width: 64, height: height),
                                   xRadius: 32, yRadius: 32)
            if i < 5 {
                NSGradient(starting: NSColor(srgbRed: 0.12, green: 0.52, blue: 1, alpha: 1),
                           ending: NSColor(srgbRed: 0.5, green: 0.94, blue: 1, alpha: 1))!.draw(in: bar, angle: 90)
            } else {
                NSColor.white.withAlphaComponent(0.35).setFill()
                bar.fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(points)x\(points)\(suffix).png"
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
