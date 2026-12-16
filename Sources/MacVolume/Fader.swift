import AppKit
import MacVolumeCore

@MainActor
func speaker(_ gain: Float, muted: Bool) -> String {
    if muted { return "speaker.slash.fill" }
    if gain == 0 { return "speaker.fill" }
    return "speaker.wave.\(gain < 0.34 ? 1 : gain < 0.67 ? 2 : 3).fill"
}

extension NSView {
    func arrive(from scale: CGFloat) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        let motion = CAKeyframeAnimation(keyPath: "transform.scale")
        motion.values = [scale, 1.012, 1]
        motion.keyTimes = [0, 0.72, 1]
        motion.duration = 0.17
        motion.calculationMode = .cubic
        layer?.add(motion, forKey: "arrival")
    }
}

// Retain NSSlider's keyboard and accessibility semantics. The broad master track
// shows the sixteen real key intervals, including when the knob is between steps.
final class Fader: NSSlider {
    var master = false
    var muted = false
    private var hovering = false
    private var dragging = false
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        dragging = true
        defer { dragging = false; needsDisplay = true }
        var current = event
        while true {
            let x = convert(current.locationInWindow, from: nil).x
            let next = min(1, max(0, (x - 6) / (bounds.width - 12)))
            if next != doubleValue {
                doubleValue = next
                sendAction(action, to: target)
            }
            guard current.type != .leftMouseUp,
                  let nextEvent = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { break }
            current = nextEvent
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125, 124, 126:
            let step = event.modifierFlags.contains(.option) ? 0.01 : 1.0 / Double(Gain.steps)
            doubleValue = min(1, max(0, doubleValue + ([123, 125].contains(event.keyCode) ? -step : step)))
            sendAction(action, to: target)
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = (hovering || dragging) && isEnabled
        if master {
            let scale = window?.backingScaleFactor ?? 1
            let step = (bounds.width - 8) / 48
            let ink = muted || !isEnabled ? NSColor.tertiaryLabelColor : NSColor.controlAccentColor
            let level = doubleValue * 48
            // Three fins per key step. Taller marks are quarter-volume landmarks.
            for i in 0..<48 {
                let x = ((4 + CGFloat(i) * step) * scale).rounded() / scale
                let height: CGFloat = (i + 1) % 12 == 0 ? 26 : (i + 1) % 3 == 0 ? 21 : 16
                let h = active && abs(level - CGFloat(i) - 0.5) < 1.5 ? 28 : height
                let rect = NSRect(x: x, y: (bounds.height - h) / 2, width: 3, height: h)
                let fraction = min(1, max(0, level - CGFloat(i)))
                let base = NSColor.labelColor.withAlphaComponent(0.17)
                (fraction == 1 ? ink : fraction == 0 ? base : base.blended(withFraction: fraction, of: ink) ?? ink).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
            }
            return
        }
        let height: CGFloat = active ? 7 : 5
        let rail = NSRect(x: 3, y: bounds.midY - height / 2, width: bounds.width - 6, height: height)
        let x = 6 + doubleValue * (bounds.width - 12)
        let track = NSBezierPath(roundedRect: rail, xRadius: height / 2, yRadius: height / 2)
        NSColor.labelColor.withAlphaComponent(0.13).setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        let ink: NSColor = muted || !isEnabled ? .tertiaryLabelColor : .controlAccentColor
        ink.setFill()
        if doubleValue > 0 {
            NSRect(x: 0, y: 0, width: doubleValue == 1 ? bounds.width : x, height: bounds.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let w: CGFloat = active ? 12 : 9
        let h: CGFloat = active ? 16 : 13
        let knob = NSBezierPath(roundedRect: NSRect(x: x - w / 2, y: bounds.midY - h / 2, width: w, height: h),
                                xRadius: w / 2, yRadius: w / 2)
        NSColor.white.setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.28).setStroke()
        knob.lineWidth = 0.75
        knob.stroke()
    }
}
