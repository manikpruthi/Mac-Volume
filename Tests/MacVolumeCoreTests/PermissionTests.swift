import Testing
@testable import MacVolumeAudio
import MacVolumeCore
@testable import MacVolumeControl

@Suite("System audio access")
@MainActor
struct PermissionTests {
    private func device(native: Bool) -> OutputDeviceInfo {
        OutputDeviceInfo(id: 123, uid: "fixture", name: "Fixture",
                         capabilities: OutputCapabilities(volumeSettableOnMainElement: native,
                                                          volumeSettableChannels: [], muteSettable: native,
                                                          outputChannels: 2), sampleRate: 48_000)
    }

    @Test("Fixed output starts blocked even at unity and rejects writes", arguments: [Float(1), 0.37])
    func blocked(initial: Float) {
        let saved = OutputVolume(gain: initial)
        let store = MemoryVolumeStore(outputs: ["fixture": saved])
        let controller = VolumeController(store: store)
        controller.promptsForPermissions = false
        controller.captureAllowed = { false }
        var successes = 0
        var refusals = 0
        controller.onSoftwareVolumeEvent = { _ in successes += 1 }
        controller.onVolumeMessage = { _ in refusals += 1 }
        controller.handleOutputChange(device(native: false))
        #expect(controller.audioPermissionMissing)
        controller.setMasterGain(0.25)
        controller.setMasterMuted(true)
        controller.applyKey(.soundDown)
        controller.setAppVolume(key: "fixture-app", gain: 0.5, muted: false)
        #expect(successes == 0)
        #expect(refusals == 4)
        #expect(controller.masterVolume == saved)
        #expect(store.outputVolume(forDeviceUID: "fixture") == saved)
        #expect(store.appVolume(forKey: "fixture-app") == nil)
        #expect(!controller.isEngineRunning)
        controller.stop()
    }

    @Test("Missing capture never reroutes native volume keys")
    func passthrough() {
        let controller = VolumeController(store: MemoryVolumeStore())
        controller.promptsForPermissions = false
        controller.captureAllowed = { false }
        controller.handleOutputChange(device(native: true))
        #expect(controller.outputMode == .native)
        #expect(controller.keyTapStatus == .idle)
        #expect(!controller.keyTapNeedsPermission)
        controller.captureAllowed = { true }
        controller.refreshPermissions()
        #expect(!controller.audioPermissionMissing)
        #expect(controller.audioFailure == nil)
        controller.stop()
    }
}

@Suite("Media key Accessibility")
@MainActor
struct TapAccessTests {
    @Test("Revocation prevents re-enable and tears down only once")
    func revoked() {
        var trusted = true
        var losses = 0
        let monitor = TapAccessMonitor(trusted: { trusted })
        monitor.start { losses += 1 }
        #expect(monitor.check())
        trusted = false
        #expect(!monitor.check())
        #expect(losses == 1)
        monitor.stop()
        trusted = true
        monitor.start { losses += 1 }
        #expect(monitor.check())
        monitor.stop()
        trusted = false
        _ = monitor.check()
        #expect(losses == 1)
    }

    @Test("Idle revocation requires no key events or real Accessibility changes")
    func idleRevocation() async throws {
        var losses = 0
        let monitor = TapAccessMonitor(trusted: { false })
        monitor.start { losses += 1 }
        for _ in 0..<40 where losses == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(losses == 1)
    }
}
