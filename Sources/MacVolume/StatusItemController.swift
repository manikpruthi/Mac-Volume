import AppKit
import MacVolumeControl
import MacVolumeCore

private final class MixerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func cancelOperation(_ sender: Any?) { close() }
}

/// Menu bar item and its popover. The popover content is created on click and
/// released on close so the idle app stays small.
@MainActor
final class StatusItemController: NSObject, NSWindowDelegate {
    private let controller: VolumeController
    private var statusItem: NSStatusItem?
    private var panel: MixerPanel?
    private var content: PopoverContentController?
    private var lastSymbol: String?

    init(controller: VolumeController) {
        self.controller = controller
        super.init()
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle(_:))
        item.button?.setAccessibilityLabel("mac-volume")
        statusItem = item
        refresh()
    }

    func refresh() {
        updateIcon()
        content?.refresh()
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let volume = controller.masterVolume
        let blocked = controller.outputMode == .software && controller.audioFailure != nil
        let symbol = blocked ? "speaker.badge.exclamationmark.fill" : speaker(volume.gain, muted: volume.muted)
        guard symbol != lastSymbol else { return }
        lastSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "mac-volume")
            ?? NSImage(systemSymbolName: "speaker.fill", accessibilityDescription: "mac-volume")
        image?.isTemplate = true
        button.image = image
    }

    @objc private func toggle(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if let panel {
            panel.close()
            return
        }
        guard let host = button.window, let screen = host.screen else { return }
        controller.refreshPermissions()
        let content = PopoverContentController(controller: controller)
        let panel = MixerPanel(contentRect: content.view.frame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let anchor = host.convertToScreen(button.convert(button.bounds, to: nil))
        let frame = screen.visibleFrame
        content.resize = { [weak panel] size in
            let x = min(frame.maxX - size.width - 8, max(frame.minX + 8, anchor.midX - size.width / 2))
            let y = min(frame.maxY, anchor.minY) - size.height - 5
            panel?.setFrame(NSRect(origin: NSPoint(x: floor(x), y: y), size: size), display: true)
        }
        panel.contentViewController = content
        panel.initialFirstResponder = content.view
        content.resize?(content.preferredContentSize)
        self.panel = panel
        self.content = content
        button.highlight(true)
        panel.makeKeyAndOrderFront(nil)
        content.view.arrive(from: 0.965)
    }

    func windowDidResignKey(_ notification: Notification) {
        // A second status click is handled by toggle itself.
        if let button = statusItem?.button, let host = button.window,
           host.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation),
           NSEvent.pressedMouseButtons != 0 { return }
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        statusItem?.button?.highlight(false)
        panel?.delegate = nil
        panel = nil
        content = nil
    }
}
