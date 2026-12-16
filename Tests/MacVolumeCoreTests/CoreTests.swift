import Foundation
import Testing
@testable import MacVolumeCore

private let epsilon: Float = 0.0001

@Suite("Gain composition")
struct GainTests {
    @Test("master and per-app gains compose exactly once")
    func composesOnce() {
        #expect(abs(Gain.effective(master: 0.5, masterMuted: false, app: 0.5, appMuted: false) - 0.25) < epsilon)
        #expect(abs(Gain.effective(master: 1.0, masterMuted: false, app: 0.25, appMuted: false) - 0.25) < epsilon)
        #expect(abs(Gain.effective(master: 0.25, masterMuted: false, app: 1.0, appMuted: false) - 0.25) < epsilon)
    }

    @Test("unmodified apps stay at unity")
    func unityByDefault() {
        #expect(abs(Gain.effective(master: 0.5, masterMuted: false, app: 1.0, appMuted: false) - 0.5) < epsilon)
        #expect(AppVolume().isUnity)
        #expect(OutputVolume().isUnity)
    }

    @Test("mute zeroes regardless of the other factor")
    func muteZeroes() {
        #expect(Gain.effective(master: 0.8, masterMuted: true, app: 0.8, appMuted: false) == 0)
        #expect(Gain.effective(master: 0.8, masterMuted: false, app: 0.8, appMuted: true) == 0)
        #expect(Gain.effective(master: 0.8, masterMuted: true, app: 0.8, appMuted: true) == 0)
    }

    @Test("no gain boost above unity")
    func neverBoosts() {
        #expect(Gain.clamp(1.7) == 1)
        #expect(Gain.clamp(-0.3) == 0)
        #expect(Gain.clamp(.nan) == 0)
        #expect(Gain.effective(master: 2, masterMuted: false, app: 2, appMuted: false) == 1)
    }

    @Test("volume steps follow the 1/16 grid")
    func stepping() {
        #expect(abs(Gain.stepped(0.5, up: true) - 0.5625) < epsilon)
        #expect(abs(Gain.stepped(0.5, up: false) - 0.4375) < epsilon)
        #expect(abs(Gain.stepped(0.43, up: true) - 0.5) < epsilon)   // snaps onto the grid
        #expect(Gain.stepped(1.0, up: true) == 1.0)                   // clamped at the top
        #expect(Gain.stepped(0.0, up: false) == 0.0)                  // clamped at the bottom
        #expect(abs(Gain.stepped(0.0625, up: false) - 0.0) < epsilon)
    }

    @Test("ramp reaches the target without overshoot and without a jump")
    func rampIsSmoothAndBounded() {
        let rate = 48_000.0
        let increment = Gain.rampIncrement(from: 1, to: 0, sampleRate: rate, rampSeconds: 0.02)
        var current: Float = 1
        var samples = 0
        while current > 0, samples < 10_000 {
            let next = Gain.rampAdvance(current, target: 0, increment: increment)
            #expect(next <= current)                 // monotonic
            #expect(abs(current - next) < 0.002)    // no click-sized jump per sample
            current = next
            samples += 1
        }
        #expect(current == 0)
        #expect(samples > 900 && samples < 1000)     // ~20 ms at 48 kHz
    }

    @Test("ramp holds when already at target")
    func rampHolds() {
        #expect(Gain.rampAdvance(0.5, target: 0.5, increment: 0.1) == 0.5)
        #expect(Gain.rampIncrement(from: 0.5, to: 0.5, sampleRate: 48_000, rampSeconds: 0.02) == 0)
    }
}

@Suite("Event routing")
struct EventRoutingTests {
    @Test("native outputs never consume volume keys")
    func nativePassesThrough() {
        let native = KeyRouteContext(mode: .native)
        for key in MediaKey.allCases {
            #expect(KeyRouting.decide(key: key, context: native) == .passThrough)
        }
    }

    @Test("fixed-volume outputs consume volume keys")
    func softwareConsumes() {
        let software = KeyRouteContext(mode: .software)
        #expect(KeyRouting.decide(key: .soundUp, context: software) == .consume)
        #expect(KeyRouting.decide(key: .soundDown, context: software) == .consume)
        #expect(KeyRouting.decide(key: .mute, context: software) == .consume)
    }

    @Test("non-volume keys are never consumed")
    func otherKeysPassThrough() {
        let software = KeyRouteContext(mode: .software)
        #expect(KeyRouting.decide(key: nil, context: software) == .passThrough)
    }

    @Test("a mute press toggles mute and leaves the level alone")
    func muteToggles() {
        let start = OutputVolume(gain: 0.5, muted: false)
        let muted = VolumeKeyApplier.apply(.mute, to: start)
        #expect(muted.muted)
        #expect(muted.gain == 0.5)
        #expect(VolumeKeyApplier.apply(.mute, to: muted) == start)
    }

    @Test("volume up unmutes and steps, volume down steps without unmuting")
    func stepsAndMute() {
        let muted = OutputVolume(gain: 0.5, muted: true)
        let up = VolumeKeyApplier.apply(.soundUp, to: muted)
        #expect(!up.muted)
        #expect(up.gain > muted.gain)

        let down = VolumeKeyApplier.apply(.soundDown, to: muted)
        #expect(down.muted)
        #expect(down.gain < muted.gain)
    }

    @Test("steps snap to the 16-step grid and never exceed unity")
    func stepsStayOnGrid() {
        var state = OutputVolume(gain: 1, muted: false)
        for _ in 0..<40 { state = VolumeKeyApplier.apply(.soundUp, to: state) }
        #expect(state.gain == 1)
        for _ in 0..<40 { state = VolumeKeyApplier.apply(.soundDown, to: state) }
        #expect(state.gain == 0)
    }

    @Test("events closer than the duplicate window are one detent")
    func duplicatesCollapse() {
        #expect(!KeyRouting.isDuplicate(previous: nil, now: 100))
        #expect(KeyRouting.isDuplicate(previous: 100.000, now: 100.001))
        #expect(!KeyRouting.isDuplicate(previous: 100.000, now: 100.020))
    }
}

@Suite("Output classification and switching")
struct OutputTests {
    private let fixed = OutputCapabilities(volumeSettableOnMainElement: false,
                                           volumeSettableChannels: [],
                                           muteSettable: false,
                                           outputChannels: 2)
    private let nativeMain = OutputCapabilities(volumeSettableOnMainElement: true,
                                                volumeSettableChannels: [],
                                                muteSettable: true,
                                                outputChannels: 2)
    private let nativePerChannel = OutputCapabilities(volumeSettableOnMainElement: false,
                                                      volumeSettableChannels: [1, 2],
                                                      muteSettable: true,
                                                      outputChannels: 4)

    @Test("devices without a writable volume need software gain")
    func classifiesFixedVolume() {
        #expect(OutputClassifier.mode(for: fixed) == .software)
        #expect(OutputClassifier.mode(for: nativeMain) == .native)
        #expect(OutputClassifier.mode(for: nativePerChannel) == .native)
    }

    @Test("switching keeps per-output state and never double-attenuates")
    func switchingRestoresState() {
        let store = MemoryVolumeStore()
        let lg = OutputDescriptor(uid: "lg-uid", name: "LG FHD", capabilities: fixed)
        let mini = OutputDescriptor(uid: "BuiltInSpeakerDevice", name: "Mac mini Speakers", capabilities: nativeMain)
        store.setOutputVolume(OutputVolume(gain: 0.3), forDeviceUID: lg.uid)
        store.setOutputVolume(OutputVolume(gain: 0.8), forDeviceUID: mini.uid)

        let onLG = OutputSwitching.session(for: lg, store: store)
        #expect(onLG.mode == .software)
        #expect(abs(onLG.engineMasterGain - 0.3) < epsilon)
        #expect(onLG.plan(apps: []).needsMasterTap)

        let onMini = OutputSwitching.session(for: mini, store: store)
        #expect(onMini.mode == .native)
        // Native master: the engine must not attenuate on top of the device volume.
        #expect(onMini.engineMasterGain == 1)
        #expect(onMini.plan(apps: []).isEmpty)

        let backOnLG = OutputSwitching.session(for: lg, store: store)
        #expect(abs(backOnLG.engineMasterGain - 0.3) < epsilon)
    }

    @Test("per-app gain composes with master once on each output type")
    func perAppComposition() {
        let lg = OutputSession(device: OutputDescriptor(uid: "lg", name: "LG", capabilities: fixed),
                               master: OutputVolume(gain: 0.5))
        #expect(abs(lg.effectiveGain(forApp: AppVolume(gain: 0.5)) - 0.25) < epsilon)

        let mini = OutputSession(device: OutputDescriptor(uid: "mini", name: "Mini", capabilities: nativeMain),
                                 master: OutputVolume(gain: 0.5))
        // Native output: the stored software master is irrelevant, the device applies its own.
        #expect(abs(mini.effectiveGain(forApp: AppVolume(gain: 0.5)) - 0.5) < epsilon)
    }

    @Test("an unknown device starts at unity")
    func unknownDeviceDefaultsToUnity() {
        let store = MemoryVolumeStore()
        let session = OutputSwitching.session(for: OutputDescriptor(uid: "new", name: "New", capabilities: fixed), store: store)
        #expect(session.master.isUnity)
        #expect(session.plan(apps: []).isEmpty)
    }
}

@Suite("Mixer planning")
struct PlannerTests {
    private func spec(_ key: String, _ gain: Float, muted: Bool = false) -> AppTapSpec {
        AppTapSpec(key: key, processObjectIDs: [42], gain: gain, muted: muted)
    }

    @Test("no taps when nothing needs attenuation")
    func idleGraphIsEmpty() {
        let plan = MixerPlanner.plan(mode: .software, master: OutputVolume(), apps: [])
        #expect(plan.isEmpty)
        let native = MixerPlanner.plan(mode: .native, master: OutputVolume(gain: 0.2), apps: [])
        #expect(native.isEmpty)   // native master never needs a tap
    }

    @Test("only non-unity apps get their own tap")
    func tapsOnlyForAdjustedApps() {
        let plan = MixerPlanner.plan(mode: .software, master: OutputVolume(gain: 0.5),
                                     apps: [spec("a", 1.0), spec("b", 0.5), spec("c", 1.0, muted: true)])
        #expect(plan.needsMasterTap)
        #expect(plan.appTaps.map(\.key) == ["b", "c"])
    }

    @Test("a fixed-volume output at unity master needs no master tap")
    func unityMasterSkipsMasterTap() {
        let plan = MixerPlanner.plan(mode: .software, master: OutputVolume(), apps: [spec("b", 0.5)])
        #expect(!plan.needsMasterTap)
        #expect(plan.appTaps.count == 1)
    }

    @Test("muted master needs the master tap")
    func mutedMasterNeedsTap() {
        let plan = MixerPlanner.plan(mode: .software, master: OutputVolume(gain: 1, muted: true), apps: [])
        #expect(plan.needsMasterTap)
    }
}

@Suite("App identity")
struct IdentityTests {
    private func resolve(_ facts: ProcessFacts) -> AppIdentity {
        AppIdentityResolver.resolve(facts, bundleIDForAppAt: { path in
            path.contains("Google Chrome.app") ? "com.google.Chrome"
                : path.contains("Safari.app") ? "com.apple.Safari"
                : path.contains("WhatsApp.app") ? "net.whatsapp.WhatsApp"
                : nil
        }, displayNameForAppAt: { path in
            path.contains("Google Chrome.app") ? "Google Chrome"
                : path.contains("Safari.app") ? "Safari"
                : path.contains("WhatsApp.app") ? "WhatsApp"
                : nil
        })
    }

    @Test("Chromium helper audio is grouped under the browser")
    func chromiumHelper() {
        let facts = ProcessFacts(
            pid: 501,
            bundleID: "com.google.Chrome.helper.GPU",
            executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        )
        let identity = resolve(facts)
        #expect(identity.key == "app:com.google.Chrome")
        #expect(identity.displayName == "Google Chrome")
        #expect(identity.isApplication)
    }

    @Test("the same app keeps its key across restarts")
    func stableAcrossRestarts() {
        let first = resolve(ProcessFacts(pid: 501, bundleID: "com.google.Chrome.helper.GPU",
                                         executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"))
        let second = resolve(ProcessFacts(pid: 999, bundleID: "com.google.Chrome.helper.GPU",
                                          executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"))
        #expect(first.key == second.key)
    }

    @Test("WebKit GPU audio inside Safari is grouped under Safari")
    func webkitInsideSafari() {
        let facts = ProcessFacts(pid: 77, bundleID: "com.apple.WebKit.GPU",
                                 executablePath: "/Applications/Safari.app/Contents/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU")
        #expect(resolve(facts).key == "app:com.apple.Safari")
    }

    @Test("plain executables fall back to their path")
    func plainExecutable() {
        let identity = resolve(ProcessFacts(pid: 12, bundleID: "", executablePath: "/usr/bin/afplay"))
        #expect(identity.key == "path:/usr/bin/afplay")
        #expect(identity.displayName == "afplay")
        #expect(!identity.isApplication)
    }

    @Test("system sounds get their own identity")
    func systemSounds() {
        let identity = resolve(ProcessFacts(pid: 478, bundleID: "systemsoundserverd",
                                            executablePath: "/usr/libexec/systemsoundserverd"))
        #expect(identity.isSystemSounds)
        #expect(identity.key == "system.sounds")
    }

    @Test("a helper without a bundle path follows its app ancestor")
    func helperFollowsAncestor() {
        let facts = ProcessFacts(pid: 30, bundleID: "com.example.helper",
                                 executablePath: "/Library/Application Support/Example/helper",
                                 ancestors: [ProcessFacts.Ancestor(pid: 20, bundleID: "com.example.app", executablePath: nil)])
        let identity = resolve(facts)
        #expect(identity.key == "app:com.example.app")
    }

    @Test("outermost bundle wins for nested helpers")
    func outermostBundle() {
        #expect(AppIdentityResolver.owningAppBundlePath(
            executablePath: "/Applications/WhatsApp.app/Contents/Frameworks/WhatsApp Helper.app/Contents/MacOS/WhatsApp Helper")
            == "/Applications/WhatsApp.app")
        #expect(AppIdentityResolver.owningAppBundlePath(executablePath: "/usr/bin/afplay") == nil)
        #expect(AppIdentityResolver.owningAppBundlePath(
            executablePath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari")
            == "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")
    }
}

@Suite("Volume store")
struct StoreTests {
    @Test("per-output and per-app state round-trips")
    func roundTrip() {
        let store = MemoryVolumeStore()
        store.setOutputVolume(OutputVolume(gain: 0.25, muted: true), forDeviceUID: "lg")
        store.setAppVolume(AppVolume(gain: 0.5, muted: false), forKey: "app:com.google.Chrome")
        #expect(store.outputVolume(forDeviceUID: "lg") == OutputVolume(gain: 0.25, muted: true))
        #expect(store.appVolume(forKey: "app:com.google.Chrome") == AppVolume(gain: 0.5))
        #expect(store.outputVolume(forDeviceUID: "other") == nil)
        #expect(store.allAppVolumes().count == 1)
        store.removeAppVolume(forKey: "app:com.google.Chrome")
        #expect(store.appVolume(forKey: "app:com.google.Chrome") == nil)
    }

    @Test("defaults store persists by identity, not PID")
    func defaultsStore() {
        let suite = "macvolume.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DefaultsVolumeStore(defaults: defaults)
        store.setAppVolume(AppVolume(gain: 0.375, muted: true), forKey: "app:com.google.Chrome")
        store.setOutputVolume(OutputVolume(gain: 0.125), forDeviceUID: "lg-uid")
        #expect(store.appVolume(forKey: "app:com.google.Chrome") == AppVolume(gain: 0.375, muted: true))
        #expect(store.outputVolume(forDeviceUID: "lg-uid") == OutputVolume(gain: 0.125))
        #expect(store.allAppVolumes()["app:com.google.Chrome"] != nil)
    }
}
