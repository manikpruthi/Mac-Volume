import Foundation

/// Media keys as macOS reports them in NSSystemDefined (subtype 8) events.
public enum MediaKey: Int, Sendable, CaseIterable {
    case soundUp = 0
    case soundDown = 1
    case mute = 7
}

public enum OutputMode: String, Sendable, Equatable {
    /// The device exposes a writable volume control; macOS can do the attenuation.
    case native
    /// Fixed-volume output (HDMI through a hub, most virtual devices): Mac-Volume attenuates in software.
    case software
}

/// Everything the key router needs to decide, captured as one value so the decision
/// can be unit tested without Core Audio.
public struct KeyRouteContext: Sendable, Equatable {
    public var mode: OutputMode

    public init(mode: OutputMode) {
        self.mode = mode
    }
}

public enum KeyDecision: Sendable, Equatable {
    /// Let macOS handle the key exactly once.
    case passThrough
    /// Swallow the key; Mac-Volume applies its own step.
    case consume
}

public enum KeyRouting {
    /// Decides whether a media key event is consumed. Volume keys are consumed on a
    /// fixed-volume output, where macOS can do nothing with them except show a
    /// greyed-out HUD; Mac-Volume then applies its own step, or says why it cannot.
    /// Every other key (play/pause, brightness, ...) always passes through.
    public static func decide(key: MediaKey?, context: KeyRouteContext) -> KeyDecision {
        guard let key, key == .soundUp || key == .soundDown || key == .mute else { return .passThrough }
        return context.mode == .software ? .consume : .passThrough
    }

    /// Events closer together than this for the same key are treated as one physical
    /// detent. Fast knob turns stay well above 3 ms apart, so this only removes
    /// duplicate HID reports.
    public static let duplicateWindow: TimeInterval = 0.003

    public static func isDuplicate(previous: TimeInterval?, now: TimeInterval, window: TimeInterval = duplicateWindow) -> Bool {
        guard let previous else { return false }
        return now - previous < window
    }
}

/// Applies one volume key event to a volume state. Pure: one call is one step, so a
/// consumed event can never step twice.
public enum VolumeKeyApplier {
    public static func apply(_ key: MediaKey, to state: OutputVolume) -> OutputVolume {
        var next = state
        switch key {
        case .mute:
            next.muted.toggle()
        case .soundUp:
            // Unmuting on the way up matches the system volume keys.
            next.muted = false
            next.gain = Gain.stepped(next.gain, up: true)
        case .soundDown:
            // Stay muted, but remember the lower level for when mute is released.
            next.gain = Gain.stepped(next.gain, up: false)
        }
        return next
    }
}
