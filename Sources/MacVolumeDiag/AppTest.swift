import CoreAudio
import Darwin
import Foundation
import MacVolumeAudio
import MacVolumeControl
import MacVolumeCore

/// Drives the real `VolumeController` — the same code the app runs — against the real
/// output device.
///
/// The volume store is in memory, so the test never touches the volumes the user has
/// saved, and the graph is torn down at the end so the device is left on its direct
/// path. What the engine applied is read from its own per-stream level counters, which
/// is what makes this possible on a real device whose output cannot be metered.
@MainActor
final class AppTest {
    private let controller: VolumeController
    private let appsDirectory: String
    private let device: OutputDeviceInfo
    private let originalDefault: AudioObjectID
    private let amplitude: Float
    private var sources: [TestSource] = []
    private var checks = 0
    private var failures = 0

    init(device: OutputDeviceInfo, appsDirectory: String, amplitude: Float) {
        self.device = device
        self.appsDirectory = appsDirectory
        self.amplitude = amplitude
        originalDefault = CA.defaultOutputDevice() ?? device.id
        controller = VolumeController(store: MemoryVolumeStore())
        controller.idleTeardownDelay = 1.0
        controller.promptsForPermissions = false
    }

    // MARK: - helpers

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    private func check(_ name: String, _ condition: Bool, detail: String) {
        checks += 1
        if !condition { failures += 1 }
        print("  [\(condition ? "PASS" : "FAIL")] \(name): \(detail)")
        fflush(stdout)
    }

    private func checkClose(_ name: String, _ measured: Double, _ expected: Double, tolerance: Double = 0.03) {
        check(name, abs(measured - expected) <= tolerance,
              detail: String(format: "applied %.4f, expected %.4f ± %.2f", measured, expected, tolerance))
    }

    /// Averages, over a window, the gain the engine actually applied and the gain its
    /// own inputs say it should have applied.
    private func measure(seconds: TimeInterval, master: Float, appGains: [String: Float])
        -> (applied: Double, expected: Double, input: Double) {
        var applied = 0.0
        var expected = 0.0
        var input = 0.0
        var samples = 0
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let stats = controller.engineStats
            let carried = Double(stats.inputLevel)
            if carried > 0 {
                var weighted = 0.0
                for (index, key) in stats.streamKeys.enumerated() where index < stats.streamLevels.count {
                    let level = Double(stats.streamLevels[index])
                    weighted += level * (key.isEmpty ? 1.0 : Double(appGains[key] ?? 1))
                }
                applied += Double(stats.outputLevel) / carried
                expected += weighted / carried * Double(master)
                input += carried
                samples += 1
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard samples > 0 else { return (0, 0, 0) }
        return (applied / Double(samples), expected / Double(samples), input / Double(samples))
    }

    private func tapCount() -> Int {
        CA.objectArray(AudioObjectID(kAudioObjectSystemObject),
                       kAudioHardwarePropertyTapList,
                       kAudioObjectPropertyScopeGlobal).count
    }

    // MARK: - run

    func run(allowSwitch: Bool, soakSeconds: Double) -> Bool {
        let tapsBefore = tapCount()
        let devicesBefore = CA.devices().count
        defer {
            controller.stop()
            for source in sources { source.process.terminate() }
            for source in sources { source.process.waitUntilExit() }
            if CA.defaultOutputDevice() != originalDefault { CA.setDefaultOutputDevice(originalDefault) }
        }

        print("app test on '\(device.name)' (uid \(device.uid))")
        controller.start()
        pump(1.0)

        guard let current = controller.currentDevice else { fail("the controller found no output device") }
        check("controller follows the default output", current.uid == device.uid,
              detail: "\(current.name) (uid \(current.uid))")

        if controller.outputMode == .native {
            check("native output needs no audio graph", !controller.isEngineRunning,
                  detail: controller.statusDescription)
            let before = controller.masterVolume
            if before.gain > 0 {
                controller.setMasterGain(Gain.stepped(before.gain, up: false))
                pump(0.4)
                let after = controller.masterVolume
                check("a master step is written to the device", after.gain < before.gain,
                      detail: String(format: "%.4f -> %.4f", before.gain, after.gain))
                controller.setMasterGain(before.gain)
                pump(0.4)
                check("the device volume is restored", abs(controller.masterVolume.gain - before.gain) < 0.001,
                      detail: String(format: "%.4f", controller.masterVolume.gain))
            }
            return finish()
        }

        let amplitude = self.amplitude
        let keyA = "app:com.macvolume.test.toneA"
        let keyB = "app:com.macvolume.test.toneB"

        check("no audio graph while nothing needs one", !controller.isEngineRunning,
              detail: controller.statusDescription)

        let sourceA = startSource(appPath: appsDirectory + "/ToneA.app", name: "ToneA",
                                  amplitude: amplitude, frequency: 1000, deviceUID: device.uid)
        sources.append(sourceA)
        guard waitForOutput(pid: sourceA.pid) else { fail("ToneA never produced audio") }
        pump(0.5)

        // 1. Software master volume.
        controller.setMasterGain(0.5)
        pump(0.6)
        let stats = controller.engineStats
        check("software master starts one tap",
              controller.isEngineRunning && controller.inputStreamCount == 1,
              detail: "running=\(controller.isEngineRunning) taps=\(controller.inputStreamCount)")
        check("the tap carries audio", stats.nonSilentCallbacks > 0,
              detail: "nonSilent=\(stats.nonSilentCallbacks)/\(stats.callbacks) failure=\(controller.audioFailure ?? "none")")
        var measured = measure(seconds: 0.6, master: 0.5, appGains: [:])
        checkClose("software master 50% applies 0.5x", measured.applied, measured.expected)

        controller.setMasterGain(0.25)
        pump(0.3)
        measured = measure(seconds: 0.6, master: 0.25, appGains: [:])
        checkClose("software master 25% applies 0.25x", measured.applied, measured.expected)

        controller.setMasterMuted(true)
        pump(0.3)
        measured = measure(seconds: 0.4, master: 0, appGains: [:])
        check("mute silences the output", measured.input > 0 && measured.applied < 0.01,
              detail: String(format: "applied %.4f with input %.4f", measured.applied, measured.input))

        controller.setMasterMuted(false)
        controller.setMasterGain(1.0)
        pump(2.5)
        check("the graph is torn down when nothing needs it", !controller.isEngineRunning,
              detail: controller.statusDescription)

        // 2. Per-app volume, on its own and composed with the master.
        controller.setAppVolume(key: keyA, gain: 0.5, muted: false)
        pump(0.6)
        check("per-app volume starts one tap",
              controller.isEngineRunning && controller.inputStreamCount == 1,
              detail: "taps=\(controller.inputStreamCount) failure=\(controller.audioFailure ?? "none")")
        measured = measure(seconds: 0.6, master: 1.0, appGains: [keyA: 0.5])
        checkClose("app at 50% applies 0.5x", measured.applied, measured.expected)

        controller.setMasterGain(0.5)
        pump(0.4)
        measured = measure(seconds: 0.6, master: 0.5, appGains: [keyA: 0.5])
        checkClose("master 50% x app 50% composes once", measured.applied, measured.expected)

        let rows = controller.apps
        check("the mixer lists the playing app", rows.contains { $0.key == keyA },
              detail: "rows=\(rows.map { "\($0.name)×\($0.processCount)" })")

        // 3. A second app keeps its own volume.
        let sourceB = startSource(appPath: appsDirectory + "/ToneB.app", name: "ToneB",
                                  amplitude: amplitude, frequency: 1300, deviceUID: device.uid)
        sources.append(sourceB)
        guard waitForOutput(pid: sourceB.pid) else { fail("ToneB never produced audio") }
        pump(0.6)
        check("a second app does not change the graph", controller.inputStreamCount == 2,
              detail: "taps=\(controller.inputStreamCount) rows=\(controller.apps.map(\.name))")

        controller.setAppVolume(key: keyB, gain: 1.0, muted: true)
        pump(0.6)
        check("muting the second app adds its own tap", controller.inputStreamCount == 3,
              detail: "taps=\(controller.inputStreamCount)")
        measured = measure(seconds: 0.6, master: 0.5, appGains: [keyA: 0.5, keyB: 0])
        checkClose("muting one app leaves the other at its own gain", measured.applied, measured.expected)

        // 4. Everything back to unity: the graph must disappear again.
        controller.setMasterGain(1.0)
        controller.resetAppVolume(key: keyA)
        controller.resetAppVolume(key: keyB)
        pump(2.5)
        check("the graph is torn down again when nothing needs it", !controller.isEngineRunning,
              detail: controller.statusDescription)

        if soakSeconds > 0 { soak(seconds: soakSeconds, keyA: keyA, keyB: keyB) }

        // 5. Output switching, opt-in because it moves the user's audio.
        if allowSwitch {
            controller.setMasterGain(0.5)
            pump(0.6)
            let others = controller.outputDevices.filter { $0.uid != device.uid && $0.capabilities.hasWritableVolume }
            if let other = others.first {
                controller.selectOutput(uid: other.uid)
                pump(2.0)
                check("switching output follows the system", controller.currentDevice?.uid == other.uid,
                      detail: "\(controller.currentDevice?.name ?? "none")")
                check("a native output needs no audio graph", !controller.isEngineRunning,
                      detail: controller.statusDescription)
                controller.selectOutput(uid: device.uid)
                pump(2.0)
                check("switching back restores the software session",
                      controller.currentDevice?.uid == device.uid
                          && controller.outputMode == .software
                          && abs(controller.masterVolume.gain - 0.5) < 0.001,
                      detail: "\(controller.currentDevice?.name ?? "none") mode=\(controller.outputMode.map(String.init(describing:)) ?? "nil") volume=\(controller.masterVolume.gain)")
            } else {
                print("  no second output with a native volume; skipping the switch check")
            }
            controller.setMasterGain(1.0)
            pump(2.5)
        }

        controller.stop()
        pump(0.5)
        check("stopping leaves no taps or devices behind",
              tapCount() == tapsBefore && CA.devices().count == devicesBefore,
              detail: "taps \(tapsBefore) -> \(tapCount()), devices \(devicesBefore) -> \(CA.devices().count)")
        return finish()
    }

    private func finish() -> Bool {
        print("\n\(checks - failures)/\(checks) checks passed")
        fflush(stdout)
        return failures == 0
    }

    /// Keeps a two-app graph running and watches memory, callbacks and late callbacks.
    private func soak(seconds: Double, keyA: String, keyB: String) {
        controller.setMasterGain(0.98)
        controller.setAppVolume(key: keyA, gain: 0.5, muted: false)
        controller.setAppVolume(key: keyB, gain: 1.0, muted: true)
        pump(1.0)
        guard controller.isEngineRunning else {
            check("soak graph is running", false, detail: controller.statusDescription)
            return
        }
        guard let start = ResourceProbe.sample(pid: getpid()),
              let startStats = Optional(controller.engineStats) else { return }
        var peak = start.footprint
        var lastStats = startStats
        let deadline = Date().addingTimeInterval(seconds)
        var nextReport = Date().addingTimeInterval(30)
        while Date() < deadline {
            pump(1.0)
            if let sample = ResourceProbe.sample(pid: getpid()) { peak = max(peak, sample.footprint) }
            lastStats = controller.engineStats
            if Date() >= nextReport {
                nextReport = Date().addingTimeInterval(30)
                log(String(format: "  soak: %.0f s left, footprint %.2f MB, callbacks %llu, late %llu, nonSilent %llu",
                           deadline.timeIntervalSinceNow,
                           Double(peak) / 1_048_576,
                           lastStats.callbacks, lastStats.lateCallbacks, lastStats.nonSilentCallbacks))
            }
        }
        guard let end = ResourceProbe.sample(pid: getpid()) else { return }
        let growth = Double(end.footprint) - Double(start.footprint)
        check("soak: memory does not grow", abs(growth) < 1_048_576,
              detail: String(format: "%.2f MB -> %.2f MB (peak %.2f MB)",
                             Double(start.footprint) / 1_048_576,
                             Double(end.footprint) / 1_048_576,
                             Double(peak) / 1_048_576))
        check("soak: no late callbacks", lastStats.lateCallbacks == startStats.lateCallbacks,
              detail: "late \(startStats.lateCallbacks) -> \(lastStats.lateCallbacks) of \(lastStats.callbacks) callbacks")
        check("soak: audio kept flowing", lastStats.nonSilentCallbacks > startStats.nonSilentCallbacks,
              detail: "nonSilent \(startStats.nonSilentCallbacks) -> \(lastStats.nonSilentCallbacks)")
        controller.setMasterGain(1.0)
        controller.resetAppVolume(key: keyA)
        controller.resetAppVolume(key: keyB)
        pump(2.5)
    }
}
