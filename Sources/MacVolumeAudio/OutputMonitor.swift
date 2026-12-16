import AppKit
import CoreAudio
import Foundation
import MacVolumeCore

public struct OutputDeviceInfo: Equatable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let capabilities: OutputCapabilities
    public let sampleRate: Double

    public init(id: AudioObjectID, uid: String, name: String,
                capabilities: OutputCapabilities, sampleRate: Double) {
        self.id = id
        self.uid = uid
        self.name = name
        self.capabilities = capabilities
        self.sampleRate = sampleRate
    }

    public var descriptor: OutputDescriptor {
        OutputDescriptor(uid: uid, name: name, capabilities: capabilities)
    }
}

/// Watches the default output device, the device list, and the native volume of the
/// selected device. Everything is event driven: Core Audio property listeners plus the
/// system wake notification. There is no polling.
public final class OutputMonitor: NSObject {
    public var onDefaultOutputChanged: ((OutputDeviceInfo) -> Void)?
    public var onDeviceListChanged: (() -> Void)?
    public var onNativeVolumeChanged: (() -> Void)?
    public var onDeviceFormatChanged: (() -> Void)?

    private var defaultListener: PropertyListener?
    private var deviceListListener: PropertyListener?
    private var deviceListeners: [PropertyListener] = []


    public private(set) var currentDevice: AudioObjectID?

    public func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        defaultListener = PropertyListener(object: system,
                                           address: CA.address(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] _, _ in
            self?.refreshDefaultOutput()
        }
        deviceListListener = PropertyListener(object: system,
                                              address: CA.address(kAudioHardwarePropertyDevices)) { [weak self] _, _ in
            guard let self else { return }
            self.onDeviceListChanged?()
            self.refreshDefaultOutput()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        refreshDefaultOutput()
    }

    @objc private func didWake(_ notification: Notification) {
        refreshDefaultOutput()
        onDeviceFormatChanged?()
    }

    public func stop() {
        defaultListener?.invalidate()
        deviceListListener?.invalidate()
        defaultListener = nil
        deviceListListener = nil
        clearDeviceListeners()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        currentDevice = nil
    }

    public func refreshDefaultOutput() {
        let device = CA.defaultOutputDevice()
        guard device != currentDevice else { return }
        currentDevice = device
        registerDeviceListeners(for: device)
        if let device, let info = OutputMonitor.info(for: device) {
            onDefaultOutputChanged?(info)
        } else {
            onDefaultOutputChanged?(OutputDeviceInfo(id: kAudioObjectUnknown, uid: "", name: "No output device",
                                                     capabilities: OutputCapabilities(volumeSettableOnMainElement: false,
                                                                                       volumeSettableChannels: [],
                                                                                       muteSettable: false,
                                                                                       outputChannels: 0),
                                                     sampleRate: 48_000))
        }
    }

    public static func info(for device: AudioObjectID) -> OutputDeviceInfo? {
        guard let uid = CA.string(device, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = CA.string(device, kAudioObjectPropertyName) ?? uid
        let channels = CA.outputChannelCount(device)
        var settableChannels: [Int] = []
        for channel in 1...max(channels, 2) {
            if CA.isSettable(device, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, UInt32(channel)) {
                settableChannels.append(channel)
            }
        }
        let capabilities = OutputCapabilities(
            volumeSettableOnMainElement: CA.isSettable(device, kAudioDevicePropertyVolumeScalar,
                                                       kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain),
            volumeSettableChannels: settableChannels,
            muteSettable: CA.isSettable(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput,
                                        kAudioObjectPropertyElementMain),
            outputChannels: channels
        )
        let rate = CA.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 48_000
        return OutputDeviceInfo(id: device, uid: uid, name: name, capabilities: capabilities, sampleRate: rate)
    }

    public func allOutputDevices() -> [OutputDeviceInfo] {
        CA.devices().compactMap { device in
            guard CA.outputChannelCount(device) > 0 else { return nil }
            return OutputMonitor.info(for: device)
        }
    }

    // MARK: native volume

    public func nativeVolume(for device: AudioObjectID) -> (gain: Float, muted: Bool)? {
        let scope = kAudioDevicePropertyScopeOutput
        var gain: Float?
        if let main = CA.scalar(device, kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain, as: Float32.self) {
            gain = main
        } else {
            var values: [Float] = []
            for channel in 1...8 {
                if let value = CA.scalar(device, kAudioDevicePropertyVolumeScalar, scope, UInt32(channel), as: Float32.self) {
                    values.append(value)
                }
            }
            if !values.isEmpty { gain = values.reduce(0, +) / Float(values.count) }
        }
        guard let gain else { return nil }
        let muted = CA.scalar(device, kAudioDevicePropertyMute, scope, kAudioObjectPropertyElementMain, as: UInt32.self) ?? 0
        return (Gain.clamp(gain), muted != 0)
    }

    @discardableResult
    public func setNativeVolume(_ gain: Float, for device: AudioObjectID) -> Bool {
        let scope = kAudioDevicePropertyScopeOutput
        let clamped = Gain.clamp(gain)
        if CA.isSettable(device, kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain) {
            return CA.setScalar(device, kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain, value: clamped) == noErr
        }
        var wrote = false
        for channel in 1...8 where CA.isSettable(device, kAudioDevicePropertyVolumeScalar, scope, UInt32(channel)) {
            if CA.setScalar(device, kAudioDevicePropertyVolumeScalar, scope, UInt32(channel), value: clamped) == noErr {
                wrote = true
            }
        }
        return wrote
    }

    @discardableResult
    public func setNativeMuted(_ muted: Bool, for device: AudioObjectID) -> Bool {
        guard CA.isSettable(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain) else {
            return false
        }
        return CA.setScalar(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput,
                            kAudioObjectPropertyElementMain, value: UInt32(muted ? 1 : 0)) == noErr
    }

    // MARK: listeners

    private func clearDeviceListeners() {
        for listener in deviceListeners { listener.invalidate() }
        deviceListeners.removeAll()
    }

    private func registerDeviceListeners(for device: AudioObjectID?) {
        clearDeviceListeners()
        guard let device, device != kAudioObjectUnknown else { return }
        let scope = kAudioDevicePropertyScopeOutput
        var elements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain]
        elements.append(contentsOf: (1...8).map { UInt32($0) })

        for element in elements {
            if CA.has(device, kAudioDevicePropertyVolumeScalar, scope, element) {
                if let listener = PropertyListener(object: device,
                                                   address: CA.address(kAudioDevicePropertyVolumeScalar, scope, element),
                                                   block: { [weak self] _, _ in self?.onNativeVolumeChanged?() }) {
                    deviceListeners.append(listener)
                }
            }
            if CA.has(device, kAudioDevicePropertyMute, scope, element) {
                if let listener = PropertyListener(object: device,
                                                   address: CA.address(kAudioDevicePropertyMute, scope, element),
                                                   block: { [weak self] _, _ in self?.onNativeVolumeChanged?() }) {
                    deviceListeners.append(listener)
                }
            }
        }

        if let listener = PropertyListener(object: device,
                                           address: CA.address(kAudioDevicePropertyNominalSampleRate),
                                           block: { [weak self] _, _ in self?.onDeviceFormatChanged?() }) {
            deviceListeners.append(listener)
        }
        if let listener = PropertyListener(object: device,
                                           address: CA.address(kAudioDevicePropertyDeviceIsAlive),
                                           block: { [weak self] _, _ in self?.onDeviceFormatChanged?() }) {
            deviceListeners.append(listener)
        }
    }
}
