import AppKit
import MacVolumeCore

// A single drawing surface keeps repeated media keys off the layout path.
private final class Indicator: NSView {
    var level = OutputVolume()
    var message: String?
    private var lastSymbol = ""
    private var image: NSImage?

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 22, yRadius: 22)
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        NSColor(white: 0.085, alpha: opaque ? 1 : 0.94).setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        pill.stroke()
        let symbol = message == nil ? speaker(level.gain, muted: level.muted) : "exclamationmark.triangle.fill"
        if symbol != lastSymbol {
            lastSymbol = symbol
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))?
                .withSymbolConfiguration(.init(paletteColors: [message == nil ? .white : .systemYellow]))
        }
        if let image {
            image.draw(at: NSPoint(x: 27 - image.size.width / 2, y: 22 - image.size.height / 2),
                       from: .zero, operation: .sourceOver, fraction: 1)
        }
        let text = message ?? (level.muted ? "Muted" : "\(Int((level.gain * 100).rounded()))%")
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: message == nil ? bounds.width - 17 - size.width : 47,
                              y: 22 - size.height / 2), withAttributes: attributes)
        guard message == nil else { return }
        // Keep the saved gain visible in a subdued tint when muted.
        let rail = NSRect(x: 48, y: 19, width: 160, height: 6)
        let track = NSBezierPath(roundedRect: rail, xRadius: 3, yRadius: 3)
        NSColor.white.withAlphaComponent(0.2).setFill()
        track.fill()
        track.addClip()
        NSColor.white.withAlphaComponent(level.muted ? 0.35 : 1).setFill()
        NSRect(x: rail.minX, y: rail.minY, width: rail.width * CGFloat(level.gain), height: rail.height).fill()
    }
}

@MainActor
final class VolumeHUD {
    private lazy var indicator = Indicator(frame: NSRect(x: 0, y: 0, width: 272, height: 44))
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: indicator.frame, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = indicator
        panel.isReleasedWhenClosed = false
        return panel
    }()
    private var hideTimer: Timer?
    private var generation = 0

    func show(volume: OutputVolume) {
        indicator.level = volume
        present(message: nil)
    }

    func show(message: String) { present(message: message) }

    private func present(message: String?) {
        generation += 1
        hideTimer?.invalidate()
        indicator.message = message
        indicator.needsDisplay = true
        let width: CGFloat = message == nil ? 272 : 310
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        let target = NSRect(x: floor(frame.midX - width / 2), y: frame.maxY - 62, width: width, height: 44)
        if panel.frame != target { panel.setFrame(target, display: false) }
        if !panel.isVisible {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            indicator.arrive(from: 0.92)
        } else if panel.alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = 1
            }
        }
        let current = generation
        let timer = Timer(timeInterval: message == nil ? 1 : 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss(current) }
        }
        hideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func dismiss(_ current: Int) {
        guard current == self.generation else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, current == self.generation else { return }
                self.panel.orderOut(nil)
            }
        })
    }
}
