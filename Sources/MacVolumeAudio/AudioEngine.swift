import CoreAudio
import Foundation
import MacVolumeCore

public enum EngineError: LocalizedError {
    case ownProcessUnavailable
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case startFailed(OSStatus)
    case unsupportedLayout(String)

    public var errorDescription: String? {
        switch self {
        case .ownProcessUnavailable:
            return "Could not resolve this app's own audio process object."
        case .tapCreationFailed(let status):
            return "Could not create an audio tap (\(CA.describe(status)))."
        case .aggregateCreationFailed(let status):
            return "Could not create the private aggregate device (\(CA.describe(status)))."
        case .ioProcFailed(let status):
            return "Could not install the render callback (\(CA.describe(status)))."
        case .startFailed(let status):
            return "Could not start audio processing (\(CA.describe(status)))."
        case .unsupportedLayout(let detail):
            return "Unsupported audio layout: \(detail)"
        }
    }
}

public struct EngineStats: Equatable {
    public var callbacks: UInt64 = 0
    public var frames: UInt64 = 0
    public var nonSilentCallbacks: UInt64 = 0
    public var lateCallbacks: UInt64 = 0
    /// Sum of |sample| in the most recent callback, before and after the gains. Their
    /// ratio is the gain the engine actually applied.
    public var inputLevel: Float = 0
    public var outputLevel: Float = 0
    /// One entry per tap stream, in plan order. The master tap's key is "".
    public var streamKeys: [String] = []
    /// What each of those streams carried in the most recent callback, before gains.
    public var streamLevels: [Float] = []

    public init(callbacks: UInt64 = 0, frames: UInt64 = 0,
                nonSilentCallbacks: UInt64 = 0, lateCallbacks: UInt64 = 0,
                inputLevel: Float = 0, outputLevel: Float = 0,
                streamKeys: [String] = [], streamLevels: [Float] = []) {
        self.callbacks = callbacks
        self.frames = frames
        self.nonSilentCallbacks = nonSilentCallbacks
        self.lateCallbacks = lateCallbacks
        self.inputLevel = inputLevel
        self.outputLevel = outputLevel
        self.streamKeys = streamKeys
        self.streamLevels = streamLevels
    }
}

/// Taps created ahead of the graph, so the new device can be muted before the old
/// graph is torn down.
public struct PreparedTaps {
    fileprivate let taps: [AudioObjectID]
    fileprivate let descriptions: [CATapDescription]
    fileprivate let keys: [String]
}

/// Taps + one private aggregate device + one IO proc.
///
/// The graph is the smallest one that satisfies the plan: at most one master tap
/// (everything destined for the output except our own process and the individually
/// tapped apps) plus one tap per app whose per-app volume is not unity.
///
/// Taps are created with `CATapMuted`, so the original stream stops reaching the
/// hardware the moment the tap exists. That is what keeps an output switch from
/// leaking full-volume audio while the aggregate device is still being built.
public final class AudioEngine {
    public struct Configuration {
        public let device: AudioObjectID
        public let deviceUID: String
        public let plan: EnginePlan
        public let masterGain: Float
        public var rampSeconds: Double

        public init(device: AudioObjectID, deviceUID: String, plan: EnginePlan,
                    masterGain: Float, rampSeconds: Double = 0.03) {
            self.device = device
            self.deviceUID = deviceUID
            self.plan = plan
            self.masterGain = masterGain
            self.rampSeconds = rampSeconds
        }
    }

    public init() {}

    public private(set) var isRunning = false
    public private(set) var configuration: Configuration?

    private var taps: [AudioObjectID] = []
    private var aggregate: AudioObjectID = kAudioObjectUnknown
    private var ioProc: AudioDeviceIOProcID?
    private var context: RenderContext?
    /// Key for each input stream: "" is the master tap, otherwise the app identity key.
    private var streamKeys: [String] = []

    /// Creates the taps (and therefore mutes the tapped audio) without building the graph.
    public func prepare(_ config: Configuration) throws -> PreparedTaps {
        guard let selfProcess = Optional(CA.processObject(for: getpid())), selfProcess != kAudioObjectUnknown else {
            throw EngineError.ownProcessUnavailable
        }

        var descriptions: [CATapDescription] = []
        var keys: [String] = []

        if config.plan.needsMasterTap {
            var excluded = [NSNumber(value: selfProcess)]
            for spec in config.plan.appTaps {
                excluded.append(contentsOf: spec.processObjectIDs.map { NSNumber(value: $0) })
            }
            let master = CATapDescription(__excludingProcesses: excluded, andDeviceUID: config.deviceUID, withStream: 0)
            master.name = "mac-volume master"
            master.muteBehavior = .muted
            master.isPrivate = true
            descriptions.append(master)
            keys.append("")
        }

        for spec in config.plan.appTaps {
            guard !spec.processObjectIDs.isEmpty else { continue }
            let tap = CATapDescription(__processes: spec.processObjectIDs.map { NSNumber(value: $0) },
                                       andDeviceUID: config.deviceUID, withStream: 0)
            tap.name = "mac-volume \(spec.key)"
            tap.muteBehavior = .muted
            tap.isPrivate = true
            descriptions.append(tap)
            keys.append(spec.key)
        }

        var created: [AudioObjectID] = []
        for description in descriptions {
            var tapID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateProcessTap(description, &tapID)
            guard status == noErr, tapID != kAudioObjectUnknown else {
                for tap in created { AudioHardwareDestroyProcessTap(tap) }
                throw EngineError.tapCreationFailed(status)
            }
            created.append(tapID)
        }
        return PreparedTaps(taps: created, descriptions: descriptions, keys: keys)
    }

    public func discard(_ prepared: PreparedTaps) {
        for tap in prepared.taps { AudioHardwareDestroyProcessTap(tap) }
    }

    public func start(_ config: Configuration) throws {
        let prepared = try prepare(config)
        try start(prepared, config: config)
    }

    /// Takes ownership of the prepared taps and builds the graph around them.
    /// Any previous graph is torn down first: its render context must not be released
    /// while an IO proc is still using it.
    public func start(_ prepared: PreparedTaps, config: Configuration) throws {
        guard !prepared.taps.isEmpty else { return }
        stop()
        taps = prepared.taps
        streamKeys = prepared.keys

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "mac-volume",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: config.deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: config.deviceUID]],
            kAudioAggregateDeviceTapListKey: prepared.descriptions.map { [kAudioSubTapUIDKey: $0.uuid.uuidString] },
        ]
        var status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        guard status == noErr, aggregate != kAudioObjectUnknown else {
            aggregate = kAudioObjectUnknown
            stop()
            throw EngineError.aggregateCreationFailed(status)
        }

        do {
            let context = try makeContext(config: config, keys: prepared.keys)
            self.context = context
            let client = Unmanaged.passUnretained(context).toOpaque()
            var proc: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcID(aggregate, engineIOProc, client, &proc)
            guard status == noErr, let proc else { throw EngineError.ioProcFailed(status) }
            ioProc = proc
            status = AudioDeviceStart(aggregate, proc)
            guard status == noErr else { throw EngineError.startFailed(status) }
            isRunning = true
            configuration = config
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        if let proc = ioProc, aggregate != kAudioObjectUnknown {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        ioProc = nil
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = kAudioObjectUnknown
        }
        for tap in taps { AudioHardwareDestroyProcessTap(tap) }
        taps.removeAll()
        context = nil
        streamKeys = []
        isRunning = false
        configuration = nil
    }

    public func setMasterGain(_ gain: Float) {
        context?.masterSlot.value = Gain.clamp(gain)
    }

    public func setStreamGain(key: String, gain: Float) {
        guard let context, let index = streamKeys.firstIndex(of: key), index < context.streamSlots.count else { return }
        context.streamSlots[index].value = Gain.clamp(gain)
    }

    public var stats: EngineStats {
        guard let context else { return EngineStats() }
        return EngineStats(callbacks: context.callbacks.load(ordering: .relaxed),
                           frames: context.framesRendered.load(ordering: .relaxed),
                           nonSilentCallbacks: context.nonSilentCallbacks.load(ordering: .relaxed),
                           lateCallbacks: context.lateCallbacks.load(ordering: .relaxed),
                           inputLevel: context.inputLevel.load(ordering: .relaxed),
                           outputLevel: context.outputLevel.load(ordering: .relaxed),
                           streamKeys: streamKeys,
                           streamLevels: context.streamLevels.map { $0.value })
    }

    public var inputStreamCount: Int { context?.inputShapes.count ?? 0 }

    private func makeContext(config: Configuration, keys: [String]) throws -> RenderContext {
        let inputBuffers = CA.streamBuffers(aggregate, kAudioDevicePropertyScopeInput)
        let outputBuffers = CA.streamBuffers(aggregate, kAudioDevicePropertyScopeOutput)
        let deviceInputChannels = CA.streamBuffers(config.device, kAudioDevicePropertyScopeInput)
            .reduce(0) { $0 + $1.channels }

        guard !outputBuffers.isEmpty else { throw EngineError.unsupportedLayout("the aggregate device has no output streams") }

        // A sub-device that has its own inputs (a headset, a loopback device) contributes
        // input streams to the aggregate too, and those must never be mixed into the
        // output. The sub-device's streams start at channel 1; each tap's stream starts
        // after the device's channels, which identifies the tap streams exactly.
        let streamObjects = CA.objectArray(aggregate, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        var inputShapes: [StreamShape] = []
        var bufferIndex = 0
        for stream in streamObjects {
            let channels = CA.streamChannelCount(stream)
            let startingChannel = Int(CA.scalar(stream, kAudioStreamPropertyStartingChannel, as: UInt32.self) ?? 0)
            let isTap = startingChannel > deviceInputChannels
            guard channels > 0, bufferIndex < inputBuffers.count else {
                throw EngineError.unsupportedLayout("input stream \(stream) has no channels or no buffer")
            }
            if inputBuffers[bufferIndex].channels == channels {
                if isTap { inputShapes.append(.interleaved(buffer: bufferIndex, channels: channels)) }
                bufferIndex += 1
            } else if channels == 2, bufferIndex + 1 < inputBuffers.count,
                      inputBuffers[bufferIndex].channels == 1, inputBuffers[bufferIndex + 1].channels == 1 {
                if isTap { inputShapes.append(.splitPair(left: bufferIndex, right: bufferIndex + 1)) }
                bufferIndex += 2
            } else {
                throw EngineError.unsupportedLayout("input stream with \(channels) channels in an unexpected buffer layout")
            }
        }

        guard inputShapes.count == keys.count else {
            throw EngineError.unsupportedLayout("expected \(keys.count) tap streams, found \(inputShapes.count)")
        }

        let outputShape: OutputShape
        let outputChannels: Int
        if outputBuffers.count == 1, outputBuffers[0].channels >= 1 {
            outputShape = .interleaved(buffer: 0, channels: outputBuffers[0].channels)
            outputChannels = outputBuffers[0].channels
        } else if outputBuffers.count >= 2, outputBuffers[0].channels == 1, outputBuffers[1].channels == 1 {
            outputShape = .splitPair(left: 0, right: 1, extraBuffers: Array(2..<outputBuffers.count))
            outputChannels = 2
        } else {
            throw EngineError.unsupportedLayout("output streams \(outputBuffers.map(\.channels))")
        }

        let sampleRate = CA.scalar(aggregate, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 48_000
        var range = AudioValueRange()
        var rangeAddress = CA.address(kAudioDevicePropertyBufferFrameSizeRange)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        var maxFrames = 4096
        if AudioObjectGetPropertyData(aggregate, &rangeAddress, 0, nil, &rangeSize, &range) == noErr {
            maxFrames = min(max(Int(range.mMaximum), 512), 16_384)
        }

        var gains: [Float] = []
        for key in keys {
            if key.isEmpty {
                gains.append(1)   // the master tap carries no per-stream gain
            } else if let spec = config.plan.appTaps.first(where: { $0.key == key }) {
                gains.append(spec.effectiveGain)
            } else {
                gains.append(1)
            }
        }

        return RenderContext(inputShapes: inputShapes,
                             outputShape: outputShape,
                             outputChannels: outputChannels,
                             maxFrames: maxFrames,
                             sampleRate: sampleRate,
                             rampSeconds: config.rampSeconds,
                             initialMaster: Gain.clamp(config.masterGain),
                             initialStreamGains: gains)
    }
}

private let engineIOProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, inOutputTime, clientData in
    guard let clientData else { return noErr }
    let context = Unmanaged<RenderContext>.fromOpaque(clientData).takeUnretainedValue()
    context.render(input: inInput, output: outOutput, outputTime: inOutputTime)
    return noErr
}
