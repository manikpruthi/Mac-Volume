import Foundation

/// One output device as mac-volume sees it.
public struct OutputDescriptor: Sendable, Equatable {
    public let uid: String
    public let name: String
    public let capabilities: OutputCapabilities

    public init(uid: String, name: String, capabilities: OutputCapabilities) {
        self.uid = uid
        self.name = name
        self.capabilities = capabilities
    }

    public var mode: OutputMode { OutputClassifier.mode(for: capabilities) }
}

/// Everything mac-volume needs to know about the currently selected output.
/// Pure, so output switching can be unit tested without touching Core Audio.
public struct OutputSession: Sendable, Equatable {
    public let device: OutputDescriptor
    /// Software master state. Only used in `.software` mode; native outputs keep
    /// their volume in the device and macOS persists it.
    public var master: OutputVolume

    public init(device: OutputDescriptor, master: OutputVolume) {
        self.device = device
        self.master = master
    }

    public var mode: OutputMode { device.mode }

    public func plan(apps: [AppTapSpec]) -> EnginePlan {
        MixerPlanner.plan(mode: mode, master: master, apps: apps)
    }

    /// Gain the engine applies to the summed streams: software master on fixed-volume
    /// outputs, unity on native outputs (the device applies its own volume).
    public var engineMasterGain: Float {
        MixerPlanner.engineMasterGain(mode: mode, master: master)
    }

    /// Per-app gain that reaches the speakers, i.e. master and app composed once.
    public func effectiveGain(forApp app: AppVolume) -> Float {
        Gain.effective(master: engineMasterGain, masterMuted: false, app: app.gain, appMuted: app.muted)
    }
}

public enum OutputSwitching {
    /// Builds the session for a newly selected device, restoring that device's own
    /// remembered software volume. Native outputs start at unity because their real
    /// volume lives in the device.
    public static func session(for device: OutputDescriptor, store: VolumeStore) -> OutputSession {
        let remembered = store.outputVolume(forDeviceUID: device.uid) ?? OutputVolume()
        return OutputSession(device: device, master: remembered)
    }
}
