import Foundation

/// What Core Audio reports about an output device's volume controls.
public struct OutputCapabilities: Sendable, Equatable {
    public var volumeSettableOnMainElement: Bool
    /// 1-based channel numbers with a writable volume control.
    public var volumeSettableChannels: [Int]
    public var muteSettable: Bool
    public var outputChannels: Int

    public init(volumeSettableOnMainElement: Bool,
                volumeSettableChannels: [Int],
                muteSettable: Bool,
                outputChannels: Int) {
        self.volumeSettableOnMainElement = volumeSettableOnMainElement
        self.volumeSettableChannels = volumeSettableChannels
        self.muteSettable = muteSettable
        self.outputChannels = outputChannels
    }

    public var hasWritableVolume: Bool {
        volumeSettableOnMainElement || !volumeSettableChannels.isEmpty
    }
}

public enum OutputClassifier {
    /// A device is "native" only when its volume can actually be written. Read-only
    /// volume properties (some HDMI sinks report them) do not count: the system
    /// slider is greyed out for those, so mac-volume must attenuate in software.
    public static func mode(for capabilities: OutputCapabilities) -> OutputMode {
        capabilities.hasWritableVolume ? .native : .software
    }
}
