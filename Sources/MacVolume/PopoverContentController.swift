import AppKit
import ServiceManagement
import MacVolumeControl
import MacVolumeCore

private final class PanelBackground: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

private final class Canvas: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private func label(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.lineBreakMode = .byTruncatingTail
    return field
}

private final class Strip: NSView {
    override var isFlipped: Bool { true }
    let slider = Fader()
    let mute = NSButton()
    private let value = label("", 12)
    private var last: AppVolume?
    var change: ((Float, Bool) -> Void)?
    var muteChange: ((Bool) -> Void)?

    init(row: AppRow? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: 316, height: row == nil ? 36 : 54))
        let name = row?.name ?? "Output"
        if let row {
            let icon = NSImageView(frame: NSRect(x: 0, y: 10, width: 32, height: 32))
            icon.image = row.iconPath.map { NSWorkspace.shared.icon(forFile: $0) }
                ?? NSImage(systemSymbolName: row.isSystemSounds ? "bell.fill" : "waveform", accessibilityDescription: nil)
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
            let title = label(name, 13, .medium)
            title.frame = NSRect(x: 43, y: 5, width: 182, height: 18)
            title.toolTip = name
            addSubview(title)
        }
        mute.isBordered = false
        mute.imagePosition = .imageOnly
        mute.bezelStyle = .accessoryBarAction
        mute.showsBorderOnlyWhileMouseInside = true
        mute.target = self
        mute.action = #selector(toggle)
        mute.frame = row == nil ? NSRect(x: -3, y: 2, width: 32, height: 32)
            : NSRect(x: 284, y: 11, width: 32, height: 32)
        addSubview(mute)
        slider.master = row == nil
        slider.frame = row == nil ? NSRect(x: 34, y: 2, width: 225, height: 32)
            : NSRect(x: 40, y: 23, width: 238, height: 24)
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.cell?.setAccessibilityLabel("\(name) volume")
        slider.target = self
        slider.action = #selector(adjust)
        addSubview(slider)
        value.font = .monospacedDigitSystemFont(ofSize: row == nil ? 15 : 11, weight: .medium)
        value.alignment = .right
        value.frame = row == nil ? NSRect(x: 259, y: 8, width: 57, height: 20)
            : NSRect(x: 230, y: 6, width: 46, height: 17)
        addSubview(value)
        mute.setAccessibilityLabel("Mute \(name)")
    }

    required init?(coder: NSCoder) { fatalError() }

    func setAvailable(_ available: Bool) {
        slider.isHidden = !available
        slider.isEnabled = available
        mute.isHidden = !available
        value.isHidden = !available
    }

    func update(_ volume: AppVolume) {
        guard last != volume || slider.floatValue != volume.gain else { return }
        let symbol = speaker(volume.gain, muted: volume.muted)
        if last.map({ speaker($0.gain, muted: $0.muted) }) != symbol {
            mute.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: slider.master ? 16 : 13, weight: .medium))
        }
        mute.contentTintColor = volume.muted ? .systemRed : .labelColor
        mute.toolTip = volume.muted ? "Unmute" : "Mute"
        mute.setAccessibilityValue(volume.muted ? "Muted" : "On")
        slider.muted = volume.muted
        slider.floatValue = volume.gain
        slider.needsDisplay = true
        value.stringValue = volume.muted ? "Muted" : "\(Int((volume.gain * 100).rounded()))%"
        value.textColor = slider.master ? .labelColor : .secondaryLabelColor
        last = volume
    }

    @objc private func toggle() {
        mute.arrive(from: 0.78)
        let muted = !(last?.muted ?? false)
        if let muteChange { muteChange(muted) }
        else { change?(slider.floatValue, muted) }
    }

    @objc private func adjust() { change?(slider.floatValue, last?.muted ?? false) }
}

final class PopoverContentController: NSViewController {
    var resize: ((NSSize) -> Void)?
    private let controller: VolumeController
    private let output = NSButton()
    private let mode = label("", 11)
    private let master = Strip()
    private let divider = NSBox()
    private let heading = label("Applications", 13, .semibold)
    private let empty = label("Play audio in an app to adjust its volume here.", 12)
    private let scroll = NSScrollView()
    private let list = Canvas()
    private let access = NSButton()
    private let audio = NSButton()
    private var strips: [String: Strip] = [:]
    private var previousRows: [AppRow]?
    private var deviceID: String?
    private struct Notices: Equatable {
        let needsKeys: Bool
        let needsCapture: Bool
        let failure: String?
        let software: Bool
    }
    private var previousWarnings: Notices?

    init(controller: VolumeController) {
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { view.window?.close() }
        else { super.keyDown(with: event) }
    }

    override func loadView() {
        let canvas = PanelBackground(frame: NSRect(x: 0, y: 0, width: 356, height: 190))
        func add(_ child: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            child.frame = NSRect(x: x, y: y, width: w, height: h)
            canvas.addSubview(child)
        }
        canvas.wantsLayer = true
        canvas.layer?.cornerRadius = 21
        canvas.layer?.cornerCurve = .continuous
        canvas.layer?.masksToBounds = true
        canvas.layer?.borderWidth = 0.7
        canvas.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        output.target = self
        output.action = #selector(outputs)
        output.isBordered = false
        output.alignment = .left
        output.contentTintColor = .labelColor
        output.font = .systemFont(ofSize: 16, weight: .semibold)
        output.imagePosition = .imageTrailing
        output.bezelStyle = .inline
        output.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        output.cell?.lineBreakMode = .byTruncatingTail
        output.toolTip = "Switch output device"
        add(output, 19, 13, 275, 26)
        mode.textColor = .secondaryLabelColor
        add(mode, 19, 39, 285, 16)
        let more = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Options")!.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))!,
                            target: self, action: #selector(options))
        more.isBordered = false
        more.toolTip = "Options"
        add(more, 304, 18, 32, 32)
        add(master, 20, 62, 316, 36)
        master.change = { [weak controller] gain, _ in controller?.setMasterGain(gain) }
        master.muteChange = { [weak controller] muted in controller?.setMasterMuted(muted) }
        for button in [access, audio] {
            button.target = self
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.isHidden = true
            canvas.addSubview(button)
        }
        access.title = "Enable volume keys…"
        access.toolTip = "Allow Mac-Volume in System Settings → Accessibility"
        access.action = #selector(requestPermission)
        audio.action = #selector(audioAction)
        divider.boxType = .separator
        canvas.addSubview(divider)
        canvas.addSubview(heading)
        empty.textColor = .secondaryLabelColor
        canvas.addSubview(empty)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        canvas.addSubview(scroll)
        view = canvas
        refresh()
    }

    func refresh() {
        guard isViewLoaded else { return }
        let device = controller.currentDevice
        let changedDevice = deviceID != device?.uid || output.title.isEmpty || mode.stringValue.isEmpty
        if changedDevice {
            deviceID = device?.uid
            output.title = (device?.name ?? "No output device") + "  "
            output.setFrameSize(NSSize(width: min(275, output.intrinsicContentSize.width + 4), height: 26))
        }
        let activeApps = controller.apps
        let valid = device?.id != nil && device?.id != 0
        let software = valid && controller.outputMode == .software
        let needsCapture = controller.audioPermissionMissing && (software || !activeApps.isEmpty)
        let failure = controller.audioPermissionMissing ? nil : controller.audioFailure
        let apps = needsCapture || failure != nil ? [] : activeApps
        let warnings = Notices(needsKeys: controller.keyTapNeedsPermission && !needsCapture,
                               needsCapture: needsCapture, failure: failure, software: software)
        let blocked = software && (needsCapture || failure != nil)
        if changedDevice || warnings != previousWarnings {
            master.setAvailable(valid && !blocked)
            master.mute.isEnabled = valid && !blocked && (software || device?.capabilities.muteSettable == true)
            if !valid { mode.stringValue = "Choose an output" }
            else if blocked { mode.stringValue = needsCapture ? "Volume unavailable until you allow system audio" : "Volume unavailable" }
            else { mode.stringValue = software ? "Software volume" : "Device volume" }
        }
        let level = controller.masterVolume
        master.update(AppVolume(gain: level.gain, muted: level.muted))
        guard apps != previousRows || warnings != previousWarnings else { return }
        let layoutChanged = previousRows?.map(\.key) != apps.map(\.key) || warnings != previousWarnings
        previousWarnings = warnings
        previousRows = apps
        for (index, row) in apps.enumerated() {
            let key = row.key
            let strip: Strip
            if let existing = strips[key] { strip = existing }
            else {
                strip = Strip(row: row)
                strip.change = { [weak controller] gain, muted in
                    controller?.setAppVolume(key: key, gain: gain, muted: muted)
                }
                strips[key] = strip
                list.addSubview(strip)
                if view.window != nil { strip.arrive(from: 0.97) }
            }
            strip.update(row.volume)
            if layoutChanged { strip.setFrameOrigin(NSPoint(x: 0, y: index * 54)) }
        }
        guard layoutChanged else { return }
        let keys = Set(apps.map(\.key))
        for (key, strip) in strips where !keys.contains(key) {
            strip.removeFromSuperview()
            strips.removeValue(forKey: key)
        }
        var y: CGFloat = blocked ? 62 : 108
        access.isHidden = !warnings.needsKeys
        audio.isHidden = !needsCapture && failure == nil
        audio.title = needsCapture
            ? (software ? "Open Screen & System Audio Recording…" : "Allow system audio for app volume…")
            : "Audio unavailable · Try again"
        audio.toolTip = controller.audioFailure
        for button in [audio, access] where !button.isHidden {
            button.frame = NSRect(x: 18, y: y, width: 320, height: 28)
            y += 34
        }
        // Without capture there are no interactive app rows. Keep one clear next step.
        let hideMixer = needsCapture || failure != nil
        divider.isHidden = hideMixer
        heading.isHidden = hideMixer
        divider.frame = NSRect(x: 20, y: y, width: 316, height: 1)
        heading.frame = NSRect(x: 20, y: y + 13, width: 316, height: 18)
        empty.frame = NSRect(x: 20, y: y + 37, width: 316, height: 18)
        empty.isHidden = hideMixer || !apps.isEmpty
        scroll.isHidden = hideMixer || apps.isEmpty
        let height = CGFloat(apps.count) * 54
        scroll.frame = NSRect(x: 20, y: y + 36, width: 332, height: min(height, 324))
        list.frame = NSRect(x: 0, y: 0, width: 316, height: height)
        let size = NSSize(width: 356, height: y + (hideMixer ? 12 : apps.isEmpty ? 74 : 48 + min(height, 324)))
        view.setFrameSize(size)
        preferredContentSize = size
        resize?(size)
    }

    @objc private func outputs() {
        let menu = NSMenu()
        for device in controller.outputDevices {
            let item = menu.addItem(withTitle: device.name, action: #selector(selectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = device.uid == deviceID ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: output)
    }

    @objc private func selectDevice(_ item: NSMenuItem) {
        if let uid = item.representedObject as? String { controller.selectOutput(uid: uid) }
    }

    @objc private func options(_ sender: NSButton) {
        let menu = NSMenu()
        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(loginToggled), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mac-Volume", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        menu.popUp(positioning: nil, at: .zero, in: sender)
    }

    @objc private func loginToggled() { LoginItem.setEnabled(!LoginItem.isEnabled) }

    @objc private func requestPermission() {
        controller.requestAccessibilityPermission()
        openPrivacy("Accessibility")
    }

    @objc private func audioAction() {
        if controller.audioPermissionMissing {
            controller.requestAudioPermission()
            openPrivacy("ScreenCapture")
        }
        else { controller.retryAudio() }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Login item, off by default.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Mac-Volume: could not change the login item: \(error.localizedDescription)")
        }
    }
}
