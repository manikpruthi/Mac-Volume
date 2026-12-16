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

// Drawing and pointer tracking share the same endpoints. Keep NSSlider's AX role and actions.
final class Fader: NSSlider {
    var master = false
    var muted = false
    private var inset: CGFloat { master ? 12 : 6 }
    private var travel: CGFloat { max(1, bounds.width - 2 * inset) }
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
        while isEnabled {
            let x = convert(current.locationInWindow, from: nil).x
            let next = min(1, max(0, (x - inset) / travel))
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
        guard isEnabled else { return }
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
        let height: CGFloat = master ? 9 : active ? 7 : 5
        let rail = NSRect(x: inset / 2, y: bounds.midY - height / 2, width: bounds.width - inset, height: height)
        let x = inset + doubleValue * travel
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
        let w: CGFloat = master ? (active ? 22 : 20) : active ? 12 : 9
        let h: CGFloat = master ? w : active ? 16 : 13
        let knob = NSBezierPath(roundedRect: NSRect(x: x - w / 2, y: bounds.midY - h / 2, width: w, height: h),
                                xRadius: w / 2, yRadius: w / 2)
        if master {
            NSColor.black.withAlphaComponent(0.12).setFill()
            NSBezierPath(ovalIn: knob.bounds.offsetBy(dx: 0, dy: isFlipped ? 1 : -1)).fill()
        }
        NSColor.white.setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.28).setStroke()
        knob.lineWidth = 0.75
        knob.stroke()
    }
}
