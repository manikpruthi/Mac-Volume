import CoreAudio
import Darwin
import Foundation
import MacVolumeAudio
import MacVolumeCore

// Mac-Volume-diag: hardware-facing diagnostics and the objective audio tests.
//
//   Mac-Volume-diag devices
//   Mac-Volume-diag processes
//   Mac-Volume-diag engine-test [--device <uid>] [--apps <path>] [--verbose]
//   Mac-Volume-diag loopback-check [--device <uid>]
//
// The engine test needs a *loopback* output device (a virtual device whose input
// carries what was sent to its output) so the test can measure what actually reaches
// the device. On this machine "Jump Desktop Audio" is one. Nothing in the test touches
// the real speakers: the signal sources play to the loopback device only.

// MARK: - helpers

func argument(_ flag: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func has(_ flag: String) -> Bool { CommandLine.arguments.contains(flag) }

func stamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter.string(from: Date())
}

func log(_ message: String) {
    print("[\(stamp())] \(message)")
    fflush(stdout)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Mac-Volume-diag: \(message)\n".utf8))
    exit(2)
}

/// Measures what reaches a device by reading the device's own input streams.
/// For a loopback device the input carries the final output mix.
final class OutputMeter {
    private let device: AudioObjectID
    private var procID: AudioDeviceIOProcID?
    private let state = MeterState()

    final class MeterState {
        var sumSquares: Double = 0
        var samples = 0
        var peak: Float = 0
        var callbacks = 0
    }

    init(device: AudioObjectID) {
        self.device = device
    }

    func start() throws {
        let context = Unmanaged.passUnretained(state).toOpaque()
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, meterProc, context, &proc)
        guard status == noErr, let proc else { throw NSError(domain: "meter", code: Int(status)) }
        procID = proc
        let startStatus = AudioDeviceStart(device, proc)
        guard startStatus == noErr else { throw NSError(domain: "meter", code: Int(startStatus)) }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// Reads and resets the accumulated level.
    func read() -> (rms: Double, peak: Float, seconds: Double) {
        let sum = state.sumSquares
        let count = state.samples
        let peak = state.peak
        state.sumSquares = 0
        state.samples = 0
        state.peak = 0
        state.callbacks = 0
        let rate = CA.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 48_000
        let channels = max(CA.streamBuffers(device, kAudioDevicePropertyScopeInput).reduce(0) { $0 + $1.channels }, 1)
        let rms = count > 0 ? (sum / Double(count)).squareRoot() : 0
        return (rms, peak, Double(count) / Double(channels) / rate)
    }
}

nonisolated(unsafe) private let meterProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, _, clientData in
    guard let clientData else { return noErr }
    let state = Unmanaged<OutputMeter.MeterState>.fromOpaque(clientData).takeUnretainedValue()
    state.callbacks += 1
    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
    // Only the first two logical channels carry the stereo mix; wider devices keep the
    // remaining channels silent, and counting them would halve the measured level.
    var channelBase = 0
    for buffer in input {
        guard let data = buffer.mData else { continue }
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        let channels = max(Int(buffer.mNumberChannels), 1)
        let pointer = data.assumingMemoryBound(to: Float.self)
        let frames = count / channels
        for channel in 0..<channels where channelBase + channel < 2 {
            for frame in 0..<frames {
                let value = pointer[frame * channels + channel]
                state.sumSquares += Double(value * value)
                if abs(value) > state.peak { state.peak = abs(value) }
            }
            state.samples += frames
        }
        channelBase += channels
    }
    // Never contribute audio of our own.
    let output = UnsafeMutableAudioBufferListPointer(outOutput)
    for buffer in output {
        guard let data = buffer.mData else { continue }
        memset(data, 0, Int(buffer.mDataByteSize))
    }
    return noErr
}

// MARK: - device and process reports

func reportDevices() {
    let monitor = OutputMonitor()
    let current = CA.defaultOutputDevice()
    print("output devices (default marked with *):")
    for device in monitor.allOutputDevices() {
        let capabilities = device.capabilities
        let mode = OutputClassifier.mode(for: capabilities)
        print("  \(device.id == current ? "*" : " ") \(device.name)  uid=\(device.uid)")
        print("      mode=\(mode.rawValue) channels=\(capabilities.outputChannels) rate=\(Int(device.sampleRate))"
              + " mainVolumeSettable=\(capabilities.volumeSettableOnMainElement)"
              + " channelVolumeSettable=\(capabilities.volumeSettableChannels)"
              + " muteSettable=\(capabilities.muteSettable)")
    }
}

func reportProcesses() {
    let monitor = ProcessMonitor()
    monitor.refresh()
    print("audio processes (\(monitor.processes.count)):")
    for process in monitor.processes.sorted(by: { $0.pid < $1.pid }) {
        let running = process.isRunningOutput ? "OUT" : "   "
        print("  [\(process.objectID)] pid=\(process.pid) \(running) identity=\(process.identity.key)"
              + " name='\(process.identity.displayName)' app=\(process.identity.isApplication)"
              + " devices=\(process.devices.count)")
    }
}

// MARK: - loopback detection

func findDevice(uid: String?) -> OutputDeviceInfo? {
    let monitor = OutputMonitor()
    let devices = monitor.allOutputDevices()
    if let uid { return devices.first { $0.uid == uid } }
    // A loopback looks like a virtual device that has both output and input streams.
    // The default *input* device is skipped: that is a microphone, not an output loop.
    let defaultInput = CA.scalar(AudioObjectID(kAudioObjectSystemObject),
                                 kAudioHardwarePropertyDefaultInputDevice, as: AudioObjectID.self)
    return devices.first { device in
        device.id != defaultInput
            && device.capabilities.outputChannels > 0
            && CA.streamBuffers(device.id, kAudioDevicePropertyScopeInput).reduce(0) { $0 + $1.channels } > 0
            && CA.scalar(device.id, kAudioDevicePropertyTransportType, as: UInt32.self) == kAudioDeviceTransportTypeVirtual
    }
}

func checkLoopback(device: OutputDeviceInfo) -> Bool {
    let meter = OutputMeter(device: device.id)
    do { try meter.start() } catch { return false }
    defer { meter.stop() }
    // Inject a short tone through a private tap-free path: write to the device output
    // from this process and see whether the device's input carries it.
    let writer = ToneWriter(device: device.id)
    do { try writer.start(amplitude: 0.1, frequency: 1000) } catch { return false }
    Thread.sleep(forTimeInterval: 0.4)
    writer.stop()
    let level = meter.read()
    return level.rms > 0.02
}

/// Writes a sine straight to a device, for the loopback probe.
final class ToneWriter {
    private let device: AudioObjectID
    private var procID: AudioDeviceIOProcID?
    private let state = WriterState()

    final class WriterState {
        var amplitude: Double = 0.1
        var frequency: Double = 1000
        var sampleRate: Double = 48_000
        var phase: Double = 0
    }

    init(device: AudioObjectID) { self.device = device }

    func start(amplitude: Double, frequency: Double) throws {
        state.amplitude = amplitude
        state.frequency = frequency
        state.sampleRate = CA.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 48_000
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, writerProc, Unmanaged.passUnretained(state).toOpaque(), &proc)
        guard status == noErr, let proc else { throw NSError(domain: "writer", code: Int(status)) }
        procID = proc
        guard AudioDeviceStart(device, proc) == noErr else { throw NSError(domain: "writer", code: -1) }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }
}

nonisolated(unsafe) private let writerProc: AudioDeviceIOProc = { _, _, _, _, outOutput, _, clientData in
    guard let clientData else { return noErr }
    let state = Unmanaged<ToneWriter.WriterState>.fromOpaque(clientData).takeUnretainedValue()
    let increment = 2 * Double.pi * state.frequency / state.sampleRate
    let output = UnsafeMutableAudioBufferListPointer(outOutput)
    let startPhase = state.phase
    var framesWritten = 0
    for buffer in output {
        guard let data = buffer.mData else { continue }
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        let channels = max(Int(buffer.mNumberChannels), 1)
        let pointer = data.assumingMemoryBound(to: Float.self)
        var phase = startPhase
        let frames = count / channels
        for frame in 0..<frames {
            let value = Float(state.amplitude * sin(phase))
            phase += increment
            for channel in 0..<channels { pointer[frame * channels + channel] = value }
        }
        framesWritten = max(framesWritten, frames)
    }
    state.phase = startPhase + increment * Double(framesWritten)
    return noErr
}


// MARK: - tap layout probe

/// Shows which input buffers of the aggregate device carry the tap, and how loud each
/// one is while a test source plays. Used to confirm the stream mapping the engine uses.
final class LayoutProbe {
    private let device: OutputDeviceInfo
    private var aggregate: AudioObjectID = kAudioObjectUnknown
    private var tap: AudioObjectID = kAudioObjectUnknown
    private var procID: AudioDeviceIOProcID?
    private let state = ProbeState()

    final class ProbeState {
        var layout: [(channels: Int, bytes: Int)] = []
        var sums: [Double] = []
        var counts: [Int] = []
        var logged = false
    }

    init(device: OutputDeviceInfo) { self.device = device }

    func run(seconds: TimeInterval, sourcePID: pid_t) {
        log("  probe: resolving own process")
        let selfProcess = CA.processObject(for: getpid())
        log("  probe: own process object = \(selfProcess)")
        let description = CATapDescription(__excludingProcesses: [NSNumber(value: selfProcess)],
                                           andDeviceUID: device.uid, withStream: 0)
        description.name = "vd-layout"
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        var tapID = AudioObjectID(kAudioObjectUnknown)
        log("  probe: creating tap")
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { fail("tap creation failed: \(CA.describe(status))") }
        tap = tapID
        log("  probe: tap = \(tapID)")

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "vd-layout",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        log("  probe: creating aggregate")
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        guard status == noErr else { fail("aggregate creation failed: \(CA.describe(status))") }
        log("  probe: aggregate = \(aggregate)")

        let deviceInputs = CA.streamBuffers(device.id, kAudioDevicePropertyScopeInput)
        let aggregateInputs = CA.streamBuffers(aggregate, kAudioDevicePropertyScopeInput)
        let aggregateOutputs = CA.streamBuffers(aggregate, kAudioDevicePropertyScopeOutput)
        log("  device input streams:  \(deviceInputs.map { "ch=\($0.channels) bytes=\($0.bytes)" })")
        for stream in CA.objectArray(aggregate, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput) {
            let name = CA.string(stream, kAudioObjectPropertyName) ?? "-"
            let terminal = CA.scalar(stream, kAudioStreamPropertyTerminalType, as: UInt32.self) ?? 0
            let starting = CA.scalar(stream, kAudioStreamPropertyStartingChannel, as: UInt32.self) ?? 0
            let direction = CA.scalar(stream, kAudioStreamPropertyDirection, as: UInt32.self) ?? 0
            log("    input stream object \(stream): name='\(name)' terminal=0x\(String(terminal, radix: 16)) startingChannel=\(starting) direction=\(direction)")
        }
        log("  aggregate input streams: \(aggregateInputs.map { "ch=\($0.channels) bytes=\($0.bytes)" })")
        log("  aggregate output streams: \(aggregateOutputs.map { "ch=\($0.channels) bytes=\($0.bytes)" })")
        log("  active sub-taps: \(CA.objectArray(aggregate, kAudioAggregateDevicePropertySubTapList))")

        log("  probe: installing io proc")
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcID(aggregate, layoutProc, Unmanaged.passUnretained(state).toOpaque(), &proc)
        guard status == noErr, let proc else { fail("io proc failed: \(CA.describe(status))") }
        procID = proc
        log("  probe: starting")
        guard AudioDeviceStart(aggregate, proc) == noErr else { fail("start failed") }
        log("  probe: running for \(seconds)s")
        Thread.sleep(forTimeInterval: seconds)
        log("  probe: stopping")
        AudioDeviceStop(aggregate, proc)
        AudioDeviceDestroyIOProcID(aggregate, proc)
        AudioHardwareDestroyAggregateDevice(aggregate)
        AudioHardwareDestroyProcessTap(tap)

        for (index, entry) in state.layout.enumerated() where index < state.counts.count {
            let rms = state.counts[index] > 0 ? (state.sums[index] / Double(state.counts[index])).squareRoot() : 0
            log(String(format: "  input buffer %d (ch=%d): rms=%.5f", index, entry.channels, rms))
        }
    }
}

nonisolated(unsafe) private let layoutProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, _, clientData in
    guard let clientData else { return noErr }
    let state = Unmanaged<LayoutProbe.ProbeState>.fromOpaque(clientData).takeUnretainedValue()
    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
    if !state.logged {
        state.logged = true
        state.layout = input.map { (Int($0.mNumberChannels), Int($0.mDataByteSize)) }
        state.sums = Array(repeating: 0, count: input.count)
        state.counts = Array(repeating: 0, count: input.count)
    }
    for (index, buffer) in input.enumerated() {
        guard let data = buffer.mData else { continue }
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        let pointer = data.assumingMemoryBound(to: Float.self)
        var sum = 0.0
        for sample in 0..<count { sum += Double(pointer[sample] * pointer[sample]) }
        if index < state.sums.count {
            state.sums[index] += sum
            state.counts[index] += count
        }
    }
    let output = UnsafeMutableAudioBufferListPointer(outOutput)
    for buffer in output {
        guard let data = buffer.mData else { continue }
        memset(data, 0, Int(buffer.mDataByteSize))
    }
    return noErr
}

// MARK: - engine test

struct TestSource {
    let name: String
    let process: Process
    let pid: pid_t
    let amplitude: Float
}

func startSource(appPath: String, name: String, amplitude: Float, frequency: Double, deviceUID: String,
                 helper: Bool = false) -> TestSource {
    let executable = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS/vd-tone")
    let process = Process()
    process.executableURL = executable
    var arguments = ["--amplitude", String(amplitude), "--freq", String(frequency), "--device", deviceUID]
    if helper { arguments.append("--spawn-helper") }
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { fail("could not start \(name): \(error)") }
    return TestSource(name: name, process: process, pid: process.processIdentifier, amplitude: amplitude)
}

func waitForOutput(pid: pid_t, timeout: TimeInterval = 3) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let object = CA.processObject(for: pid)
        if object != kAudioObjectUnknown,
           CA.scalar(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) == 1 {
            return true
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return false
}

func waitForAudioObject(pid: pid_t, timeout: TimeInterval = 3) -> AudioObjectID {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let object = CA.processObject(for: pid)
        if object != kAudioObjectUnknown { return object }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return kAudioObjectUnknown
}

final class EngineTest {
    let device: OutputDeviceInfo
    let meter: OutputMeter
    let engine = AudioEngine()
    var failures = 0
    var checks = 0

    init(device: OutputDeviceInfo) {
        self.device = device
        meter = OutputMeter(device: device.id)
    }

    func measure(_ seconds: TimeInterval = 0.5) -> (rms: Double, peak: Float) {
        Thread.sleep(forTimeInterval: 0.12)   // let the gain ramp settle
        _ = meter.read()
        Thread.sleep(forTimeInterval: seconds)
        let level = meter.read()
        return (level.rms, level.peak)
    }

    func check(_ name: String, _ measured: Double, expected: Double, tolerance: Double) {
        checks += 1
        let ok = abs(measured - expected) <= tolerance
        if !ok { failures += 1 }
        let verdict = ok ? "PASS" : "FAIL"
        print(String(format: "  [%@] %@: measured %.5f, expected %.5f ± %.5f", verdict, name, measured, expected, tolerance))
    }

    func check(_ name: String, _ condition: Bool, detail: String) {
        checks += 1
        if !condition { failures += 1 }
        print("  [\(condition ? "PASS" : "FAIL")] \(name): \(detail)")
    }

    func startEngine(masterGain: Float, masterTap: Bool, appTaps: [AppTapSpec]) throws {
        let plan = EnginePlan(needsMasterTap: masterTap, appTaps: appTaps)
        let config = AudioEngine.Configuration(device: device.id, deviceUID: device.uid,
                                               plan: plan, masterGain: masterGain)
        try engine.start(config)
    }

    func checkRatio(_ name: String, _ measured: Double, baseline: Double, expected: Double, tolerance: Double = 0.03) {
        checks += 1
        let ratio = baseline > 0 ? measured / baseline : measured
        let ok = abs(ratio - expected) <= tolerance
        if !ok { failures += 1 }
        print(String(format: "  [%@] %@: %.4f x baseline (expected %.4f ± %.2f)", ok ? "PASS" : "FAIL", name, ratio, expected, tolerance))
        fflush(stdout)
    }

    func killStaleSources(appsDirectory: String) {
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        cleanup.arguments = ["-f", "\(appsDirectory)/.*vd-tone"]
        cleanup.standardOutput = FileHandle.nullDevice
        cleanup.standardError = FileHandle.nullDevice
        try? cleanup.run()
        cleanup.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.5)
    }

    func run(appsDirectory: String) {
        let amplitude: Float = 0.05

        killStaleSources(appsDirectory: appsDirectory)
        print("engine test on '\(device.name)' (uid \(device.uid))")
        fflush(stdout)
        do { try meter.start() } catch { fail("could not start the output meter: \(error)") }
        defer { meter.stop() }

        // 0. Baseline: direct path, no engine. The loopback device's absolute level is
        //    device specific, so every later check is relative to this measurement.
        let sourceA = startSource(appPath: appsDirectory + "/ToneA.app", name: "ToneA",
                                  amplitude: amplitude, frequency: 1000, deviceUID: device.uid)
        guard waitForOutput(pid: sourceA.pid) else { fail("ToneA never started producing audio") }
        let objectA = waitForAudioObject(pid: sourceA.pid)
        let baseline = measure()
        log("ToneA pid=\(sourceA.pid) object=\(objectA) baseline rms=\(String(format: "%.5f", baseline.rms))")
        check("baseline is not silent", baseline.rms > 0.001, detail: "rms=\(String(format: "%.5f", baseline.rms))")

        // 1. Engine with a master tap at unity: the original stream must not double.
        do {
            try startEngine(masterGain: 1.0, masterTap: true, appTaps: [])
            let level = measure()
            checkRatio("unity master, no doubling", level.rms, baseline: baseline.rms, expected: 1.0)
        } catch { fail("engine start failed: \(error)") }

        // 2. Software attenuation.
        for gain: Float in [0.5, 0.25] {
            engine.setMasterGain(gain)
            let level = measure()
            checkRatio("master gain \(gain)", level.rms, baseline: baseline.rms, expected: Double(gain))
        }

        // 3. Mute.
        engine.setMasterGain(0)
        let muted = measure()
        checkRatio("master muted", muted.rms, baseline: baseline.rms, expected: 0.0, tolerance: 0.01)

        // 4. Back to unity, then stop: the direct path must come back unchanged.
        engine.setMasterGain(1)
        _ = measure(0.2)
        engine.stop()
        let restored = measure()
        checkRatio("direct path restored after stop", restored.rms, baseline: baseline.rms, expected: 1.0)

        // 5. Feedback: engine running, no source playing.
        sourceA.process.terminate()
        sourceA.process.waitUntilExit()
        waitUntilSilent(device: device.id)
        do {
            try startEngine(masterGain: 1.0, masterTap: true, appTaps: [])
            let level = measure(0.6)
            let stats = engine.stats
            check("no feedback with no source", level.rms < 0.0005,
                  detail: "output rms=\(String(format: "%.5f", level.rms)) tapNonSilentCallbacks=\(stats.nonSilentCallbacks)/\(stats.callbacks)")
            engine.stop()
        } catch { fail("engine start failed: \(error)") }

        // 6. Two apps, independent per-app gains, composition once.
        let sourceA2 = startSource(appPath: appsDirectory + "/ToneA.app", name: "ToneA",
                                   amplitude: amplitude, frequency: 1000, deviceUID: device.uid)
        let sourceB = startSource(appPath: appsDirectory + "/ToneB.app", name: "ToneB",
                                  amplitude: amplitude, frequency: 1300, deviceUID: device.uid)
        guard waitForOutput(pid: sourceA2.pid), waitForOutput(pid: sourceB.pid) else {
            fail("test sources never started producing audio")
        }
        let objectA2 = waitForAudioObject(pid: sourceA2.pid)
        let objectB = waitForAudioObject(pid: sourceB.pid)
        log("ToneA pid=\(sourceA2.pid) object=\(objectA2); ToneB pid=\(sourceB.pid) object=\(objectB)")

        let bothBaseline = measure()
        let twoSources = bothBaseline.rms / baseline.rms
        log("two sources on the direct path: \(String(format: "%.4f", twoSources)) x single source")

        let keyA = "app:com.macvolume.test.toneA"
        let keyB = "app:com.macvolume.test.toneB"
        let tapA = AppTapSpec(key: keyA, processObjectIDs: [objectA2], gain: 0.5, muted: false)
        let tapBMuted = AppTapSpec(key: keyB, processObjectIDs: [objectB], gain: 1.0, muted: true)

        do {
            // A at 50%, B untouched, master at unity: only A is tapped, so B still plays
            // on the direct path at unity.
            try startEngine(masterGain: 1.0, masterTap: false, appTaps: [tapA])
            let level = measure()
            // A contributes 0.5, B contributes 1.0, uncorrelated: sqrt(0.25 + 1).
            checkRatio("app A at 50%, B untouched", level.rms, baseline: baseline.rms,
                       expected: (0.25 + 1.0).squareRoot(), tolerance: 0.05)

            // Muting B must not change A's contribution.
            try startEngine(masterGain: 1.0, masterTap: false, appTaps: [tapA, tapBMuted])
            let onlyA = measure()
            checkRatio("B muted, A unchanged", onlyA.rms, baseline: baseline.rms, expected: 0.5, tolerance: 0.04)

            // Master and app compose exactly once: 0.5 * 0.5 = 0.25.
            try startEngine(masterGain: 0.5, masterTap: true, appTaps: [tapA, tapBMuted])
            let composed = measure()
            checkRatio("master 50% x app 50% composes once", composed.rms, baseline: baseline.rms, expected: 0.25, tolerance: 0.03)

            // Ramping: a jump to silence must not click.
            engine.setMasterGain(0)
            let afterJump = measure(0.3)
            checkRatio("ramp to silence", afterJump.rms, baseline: baseline.rms, expected: 0.0, tolerance: 0.01)
        } catch { fail("engine start failed: \(error)") }
        engine.stop()

        // 7. A restarted app keeps its setting (identity, not PID).
        sourceA2.process.terminate()
        sourceA2.process.waitUntilExit()
        waitUntilSilent(device: device.id)
        let sourceA3 = startSource(appPath: appsDirectory + "/ToneA.app", name: "ToneA (restarted)",
                                   amplitude: amplitude, frequency: 1000, deviceUID: device.uid)
        guard waitForOutput(pid: sourceA3.pid) else { fail("restarted ToneA never produced audio") }
        let objectA3 = waitForAudioObject(pid: sourceA3.pid)
        check("restarted app has a new process object", objectA3 != objectA2,
              detail: "old \(objectA2), new \(objectA3)")
        do {
            let tapA3 = AppTapSpec(key: keyA, processObjectIDs: [objectA3], gain: 0.5, muted: false)
            try startEngine(masterGain: 1.0, masterTap: false, appTaps: [tapA3, tapBMuted])
            let level = measure()
            checkRatio("restarted app keeps its 50% setting", level.rms, baseline: baseline.rms, expected: 0.5, tolerance: 0.04)
        } catch { fail("engine start failed: \(error)") }
        engine.stop()

        // 8. Helper process grouped under the owning app.
        sourceA3.process.terminate()
        sourceA3.process.waitUntilExit()
        waitUntilSilent(device: device.id)
        let helper = startSource(appPath: appsDirectory + "/ToneA.app", name: "ToneA helper",
                                 amplitude: amplitude, frequency: 1000, deviceUID: device.uid, helper: true)
        Thread.sleep(forTimeInterval: 1.0)
        let monitor = ProcessMonitor()
        monitor.refresh()
        // kAudioProcessPropertyDevices is empty for processes that play to the default
        // output, so identify our own test sources by their executable path.
        let producing = monitor.processes.filter { process in
            guard process.isRunningOutput else { return false }
            guard let path = ProcessFactsProvider.executablePath(process.pid) else { return false }
            return path.contains(appsDirectory)
        }
        // ToneA.app itself is not producing here: only its nested helper is, and the
        // helper has its own bundle identifier. Grouping must come from the path.
        let helperProcess = producing.first { process in
            (ProcessFactsProvider.executablePath(process.pid) ?? "").contains("ToneA Helper.app")
        }
        let identities = Set(producing.map(\.identity.key))
        check("helper audio resolves to the owning app",
              helperProcess?.identity.key == keyA
                  && helperProcess?.identity.bundlePath?.hasSuffix("ToneA.app") == true
                  && !identities.contains("app:com.macvolume.test.toneA.helper"),
              detail: "identities=\(identities.sorted()) helperPid=\(helperProcess?.pid ?? -1) helperName=\(helperProcess?.identity.displayName ?? "none") bundlePath=\(helperProcess?.identity.bundlePath ?? "none")")

        helper.process.terminate()
        sourceB.process.terminate()
        helper.process.waitUntilExit()
        sourceB.process.waitUntilExit()

        print("\n\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }

    /// Waits until no process reports audio output to this device.
    func waitUntilSilent(device: AudioObjectID, timeout: TimeInterval = 3) {
        let monitor = ProcessMonitor()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            monitor.refresh()
            let busy = monitor.processes.contains { $0.isRunningOutput && $0.devices.contains(device) }
            if !busy { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        log("  warning: something is still sending audio to \(device)")
    }
}

// MARK: - main

let command = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "devices"
switch command {
case "devices":
    reportDevices()
case "processes":
    reportProcesses()
case "loopback-check":
    guard let device = findDevice(uid: argument("--device")) else { fail("no candidate device; pass --device <uid>") }
    let ok = checkLoopback(device: device)
    print("\(device.name): \(ok ? "loopback" : "not a loopback")")
    exit(ok ? 0 : 1)
case "tap-layout":
    log("step 1: finding device")
    guard let device = findDevice(uid: argument("--device")) else { fail("no candidate device; pass --device <uid>") }
    let apps = argument("--apps") ?? "build/test-apps"
    log("step 2: starting source from \(apps)/ToneA.app")
    let source = startSource(appPath: apps + "/ToneA.app", name: "ToneA", amplitude: 0.05,
                             frequency: 1000, deviceUID: device.uid)
    log("step 3: waiting for output, pid=\(source.pid)")
    guard waitForOutput(pid: source.pid) else { fail("ToneA never started producing audio") }
    print("tap layout on '\(device.name)' with ToneA pid=\(source.pid):")
    log("step 4: probing")
    LayoutProbe(device: device).run(seconds: 1.0, sourcePID: source.pid)
    source.process.terminate()
    source.process.waitUntilExit()
case "app-test":
    let apps = argument("--apps") ?? "build/test-apps"
    let monitor = OutputMonitor()
    let original = CA.defaultOutputDevice()
    if let uid = argument("--device"), let target = monitor.allOutputDevices().first(where: { $0.uid == uid }),
       target.id != original {
        log("switching the default output to \(target.name) for the duration of the test")
        CA.setDefaultOutputDevice(target.id)
    }
    guard let id = CA.defaultOutputDevice(),
          let device = monitor.allOutputDevices().first(where: { $0.id == id }) else {
        fail("no default output device; pass --device <uid>")
    }
    let ok = AppTest(device: device, appsDirectory: apps, amplitude: Float(argument("--amplitude") ?? "0.05") ?? 0.05)
        .run(allowSwitch: has("--switch"), soakSeconds: Double(argument("--soak") ?? "0") ?? 0)
    exit(ok ? 0 : 1)
case "measure":
    guard CommandLine.arguments.count > 2, let pid = pid_t(CommandLine.arguments[2]) else {
        fail("usage: Mac-Volume-diag measure <pid> [--seconds N] [--label text]")
    }
    ResourceProbe.report(pid: pid,
                         seconds: Double(argument("--seconds") ?? "5") ?? 5,
                         label: argument("--label") ?? "process")
    exit(0)
case "engine-test":
    guard let device = findDevice(uid: argument("--device")) else { fail("no candidate device; pass --device <uid>") }
    let apps = argument("--apps") ?? "build/test-apps"
    guard checkLoopback(device: device) else {
        fail("\(device.name) is not a loopback device, so the final output cannot be measured. Pass --device <uid> of a loopback device.")
    }
    EngineTest(device: device).run(appsDirectory: apps)
default:
    print("""
    usage: Mac-Volume-diag <command> [options]
      devices                                   list output devices and how Mac-Volume classifies them
      processes                                 list processes that are producing audio
      loopback-check [--device <uid>]           can this device's input measure its own output?
      tap-layout [--device <uid>]               show which input stream a tap lands on
      engine-test [--device <uid>] [--apps p]   objective attenuation test on a loopback device
      app-test [--device <uid>] [--switch] [--soak <seconds>] [--amplitude a]
                                                drive the real controller on the default output
      measure <pid> [--seconds N] [--label t]   phys_footprint and CPU of a running process
    """)
    exit(2)
}
