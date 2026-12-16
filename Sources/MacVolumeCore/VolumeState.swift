import Foundation

/// Master volume state for one output device.
public struct OutputVolume: Equatable, Sendable {
    public var gain: Float
    public var muted: Bool

    public init(gain: Float = 1, muted: Bool = false) {
        self.gain = Gain.clamp(gain)
        self.muted = muted
    }

    /// Gain after mute, i.e. what the engine applies.
    public var effectiveGain: Float { muted ? Gain.silence : gain }

    public var isUnity: Bool { !muted && gain >= 0.999 }
}

/// Per-app volume state, keyed by a stable app identity (never a PID).
public struct AppVolume: Equatable, Sendable {
    public var gain: Float
    public var muted: Bool

    public init(gain: Float = 1, muted: Bool = false) {
        self.gain = Gain.clamp(gain)
        self.muted = muted
    }

    public var effectiveGain: Float { muted ? Gain.silence : gain }

    /// True when this app needs no tap of its own and can stay on the direct path.
    public var isUnity: Bool { !muted && gain >= 0.999 }
}

public protocol VolumeStore: AnyObject {
    func outputVolume(forDeviceUID uid: String) -> OutputVolume?
    func setOutputVolume(_ volume: OutputVolume, forDeviceUID uid: String)
    func appVolume(forKey key: String) -> AppVolume?
    func setAppVolume(_ volume: AppVolume, forKey key: String)
    func allAppVolumes() -> [String: AppVolume]
    func removeAppVolume(forKey key: String)
}

/// In-memory store used by tests and by the diagnostic tool.
public final class MemoryVolumeStore: VolumeStore {
    private var outputs: [String: OutputVolume] = [:]
    private var apps: [String: AppVolume] = [:]

    public init(outputs: [String: OutputVolume] = [:], apps: [String: AppVolume] = [:]) {
        self.outputs = outputs
        self.apps = apps
    }

    public func outputVolume(forDeviceUID uid: String) -> OutputVolume? { outputs[uid] }
    public func setOutputVolume(_ volume: OutputVolume, forDeviceUID uid: String) { outputs[uid] = volume }
    public func appVolume(forKey key: String) -> AppVolume? { apps[key] }
    public func setAppVolume(_ volume: AppVolume, forKey key: String) { apps[key] = volume }
    public func allAppVolumes() -> [String: AppVolume] { apps }
    public func removeAppVolume(forKey key: String) { apps.removeValue(forKey: key) }
}

/// UserDefaults-backed store. Software master volume is remembered per output device UID;
/// native outputs are left to macOS, which already persists their volume.
public final class DefaultsVolumeStore: VolumeStore {
    private let defaults: UserDefaults
    private let outputPrefix = "macvolume.output."
    private let appPrefix = "macvolume.app."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func outputVolume(forDeviceUID uid: String) -> OutputVolume? {
        guard let raw = defaults.array(forKey: outputPrefix + uid) as? [NSNumber], raw.count == 2 else { return nil }
        return OutputVolume(gain: raw[0].floatValue, muted: raw[1].boolValue)
    }

    public func setOutputVolume(_ volume: OutputVolume, forDeviceUID uid: String) {
        defaults.set([NSNumber(value: volume.gain), NSNumber(value: volume.muted)], forKey: outputPrefix + uid)
    }

    public func appVolume(forKey key: String) -> AppVolume? {
        guard let raw = defaults.array(forKey: appPrefix + key) as? [NSNumber], raw.count == 2 else { return nil }
        return AppVolume(gain: raw[0].floatValue, muted: raw[1].boolValue)
    }

    public func setAppVolume(_ volume: AppVolume, forKey key: String) {
        defaults.set([NSNumber(value: volume.gain), NSNumber(value: volume.muted)], forKey: appPrefix + key)
    }

    public func allAppVolumes() -> [String: AppVolume] {
        var result: [String: AppVolume] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(appPrefix) {
            guard let raw = value as? [NSNumber], raw.count == 2 else { continue }
            result[String(key.dropFirst(appPrefix.count))] = AppVolume(gain: raw[0].floatValue, muted: raw[1].boolValue)
        }
        return result
    }

    public func removeAppVolume(forKey key: String) {
        defaults.removeObject(forKey: appPrefix + key)
    }
}
