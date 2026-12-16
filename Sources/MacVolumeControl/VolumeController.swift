import AppKit
import CoreAudio
import Foundation
import MacVolumeAudio
import MacVolumeCore

public struct AppRow: Equatable {
    public let key: String
    public let name: String
    public let volume: AppVolume
    public let processCount: Int
    public let isSystemSounds: Bool
    /// Owning `.app` path, used to show the app icon.
    public let iconPath: String?
}

/// Owns all state and decides what the audio graph should look like.
///
/// Threading: everything here runs on the main thread. Core Audio property listeners
/// and the key tap callback are delivered on the main queue, and the only state shared
/// with the render thread is the atomics inside `AudioEngine`.
@MainActor
public final class VolumeController {
    private let store: VolumeStore
    private let outputMonitor = OutputMonitor()
    private let processMonitor = ProcessMonitor()
    private let keyTap = MediaKeyTap()
    private let engine = AudioEngine()
    /// Our own audio process. It must never appear in the mixer and must never be
    /// tapped: the engine's output would be fed back into its own input.
    private let ownProcessObject = CA.processObject(for: getpid())

    private(set) var session: OutputSession?
    private var deviceInfo: OutputDeviceInfo?
    private var appVolumes: [String: AppVolume] = [:]
    private var processes: [AudioProcess] = []

    private var captureVerified = false
    private var captureSuspicions = 0
    /// Set once a silent tap has torn the graph down, so a genuinely silent app or one
    /// playing to another device cannot keep triggering the check.
    private var captureCheckFinished = false
    public private(set) var audioFailure: String?
    /// The failure is a missing capture permission, so the menu can offer that pane.
    public private(set) var audioPermissionMissing = false
    public private(set) var keyTapNeedsPermission = false
    private var didPromptForAccessibility = false
    private var didRequestAudioPermission = false
    private var teardownTimer: Timer?
    private var captureTimer: Timer?

    /// How long a graph with nothing to do is kept alive, so a quick reversal around
    /// 100% does not rebuild the audio graph twice.
    public var idleTeardownDelay: TimeInterval = 8
    /// Diagnostics run without prompting for either permission.
    public var promptsForPermissions = true

    /// UI hooks, always called on the main thread.
    public var onChange: (@MainActor () -> Void)?
    /// Fired when the software master volume changed and the indicator should show.
    public var onSoftwareVolumeEvent: (@MainActor (OutputVolume) -> Void)?
    /// Fired when a volume key arrived but could not be applied, so the indicator can
    /// say why instead of showing a level that did not change.
    public var onVolumeMessage: (@MainActor (String) -> Void)?

    var captureAllowed: () -> Bool = { CapturePermission.isGranted }

    public init(store: VolumeStore = DefaultsVolumeStore()) {
        self.store = store
    }

    // MARK: - lifecycle

    public func start() {
        cachedRows = nil
        appVolumes = store.allAppVolumes()

        outputMonitor.onDefaultOutputChanged = { [weak self] info in self?.handleOutputChange(info) }
        outputMonitor.onDeviceListChanged = { [weak self] in self?.notifyChange() }
        outputMonitor.onNativeVolumeChanged = { [weak self] in self?.notifyChange() }
        outputMonitor.onDeviceFormatChanged = { [weak self] in self?.handleFormatChange() }
        processMonitor.onChange = { [weak self] processes in self?.handleProcessChange(processes) }

        keyTap.onAccessLost = { [weak self] in
            guard let self else { return }
            self.didPromptForAccessibility = true
            self.keyTapNeedsPermission = true
            Diagnostics.log("Accessibility revoked; media key tap removed")
            self.notifyChange()
        }
        keyTap.handler = { [weak self] key, isDuplicate, _ in
            guard let self else { return .passThrough }
            let decision = KeyRouting.decide(key: key, context: KeyRouteContext(mode: self.session?.mode ?? .native))
            if decision == .consume, !isDuplicate {
                DispatchQueue.main.async {
                    guard self.keyTap.status == .active, MediaKeyTap.isTrusted else { return }
                    self.applyKey(key)
                }
            }
            return decision
        }

        Diagnostics.log("start: accessibility=\(MediaKeyTap.isTrusted) capture=\(CapturePermission.isGranted)")
        processMonitor.start()
        outputMonitor.start()
    }

    public func stop() {
        teardownTimer?.invalidate()
        captureTimer?.invalidate()
        teardownTimer = nil
        captureTimer = nil
        engine.stop()
        keyTap.stop()
        outputMonitor.stop()
        processMonitor.stop()
        session = nil
        deviceInfo = nil
    }

    // MARK: - queries for the UI

    public var currentDevice: OutputDeviceInfo? { deviceInfo }

    public var outputDevices: [OutputDeviceInfo] { outputMonitor.allOutputDevices() }

    public var masterVolume: OutputVolume {
        guard let session else { return OutputVolume() }
        if session.mode == .native, let info = deviceInfo, let native = outputMonitor.nativeVolume(for: info.id) {
            return OutputVolume(gain: native.gain, muted: native.muted)
        }
        return session.master
    }

    private var cachedRows: [AppRow]?
    public var apps: [AppRow] {
        if let cachedRows { return cachedRows }
        var rows: [String: AppRow] = [:]
        for process in processes where process.isRunningOutput && process.objectID != ownProcessObject {
            let key = process.identity.key
            if let existing = rows[key] {
                rows[key] = AppRow(key: key, name: existing.name, volume: existing.volume,
                                   processCount: existing.processCount + 1,
                                   isSystemSounds: existing.isSystemSounds, iconPath: existing.iconPath)
            } else {
                rows[key] = AppRow(key: key, name: process.identity.displayName,
                                   volume: appVolumes[key] ?? AppVolume(),
                                   processCount: 1, isSystemSounds: process.identity.isSystemSounds,
                                   iconPath: process.identity.bundlePath)
            }
        }
        let sorted = rows.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        cachedRows = sorted
        return sorted
    }

    public var isEngineRunning: Bool { engine.isRunning }
    public var inputStreamCount: Int { engine.inputStreamCount }
    public var outputMode: OutputMode? { session?.mode }
    public var engineStats: EngineStats { engine.stats }
    public var keyTapStatus: MediaKeyTap.Status { keyTap.status }

    public var statusDescription: String {
        if let audioFailure, !(audioPermissionMissing && session?.mode == .native && apps.isEmpty) { return audioFailure }
        guard let session else { return "No output device" }
        if keyTapNeedsPermission { return "Volume knob needs Accessibility permission" }
        switch session.mode {
        case .native:
            return engine.isRunning ? "Native volume · app mixer active" : "Native volume"
        case .software:
            if engine.isRunning {
                let taps = engine.inputStreamCount
                return "Software gain · \(taps) tap\(taps == 1 ? "" : "s")"
            }
            return session.master.isUnity ? "Software gain · 100%" : "Software gain · starting"
        }
    }

    // MARK: - actions

    public func setMasterGain(_ gain: Float) {
        guard var session else { return }
        let clamped = Gain.clamp(gain)
        if session.mode == .native, let info = deviceInfo {
            outputMonitor.setNativeVolume(clamped, for: info.id)
            notifyChange()
            return
        }
        guard canAdjustSoftware() else { return }
        guard session.master.gain != clamped || (clamped > 0 && session.master.muted) else { return }
        session.master.gain = clamped
        if clamped > 0 { session.master.muted = false }
        applyMaster(session)
    }

    public func setMasterMuted(_ muted: Bool) {
        guard var session else { return }
        if session.mode == .native, let info = deviceInfo {
            outputMonitor.setNativeMuted(muted, for: info.id)
            notifyChange()
            return
        }
        guard canAdjustSoftware() else { return }
        session.master.muted = muted
        applyMaster(session)
    }

    public func setAppVolume(key: String, gain: Float, muted: Bool) {
        guard canAdjustSoftware() else { return }
        let volume = AppVolume(gain: gain, muted: muted)
        guard appVolumes[key] != volume else { return }
        let old = appVolumes[key]
        cachedRows = nil
        appVolumes[key] = volume
        reevaluate(captureChecked: true)
        if audioFailure == nil {
            store.setAppVolume(volume, forKey: key)
        } else {
            appVolumes[key] = old
            cachedRows = nil
        }
        notifyChange()
    }

    public func resetAppVolume(key: String) {
        cachedRows = nil
        appVolumes.removeValue(forKey: key)
        store.removeAppVolume(forKey: key)
        reevaluate()
        notifyChange()
    }

    public func selectOutput(uid: String) {
        guard let target = outputDevices.first(where: { $0.uid == uid }) else { return }
        CA.setDefaultOutputDevice(target.id)
    }

    /// Clears a previous failure and tries to build the graph again.
    public func retryAudio() {
        audioFailure = nil
        audioPermissionMissing = false
        checkPermissions()
        captureSuspicions = 0
        captureCheckFinished = false
        reevaluate(forceRebuild: true)
        notifyChange()
    }

    public func requestAccessibilityPermission() {
        MediaKeyTap.requestTrust()
        didPromptForAccessibility = true
    }

    // MARK: - event handling

    func handleOutputChange(_ info: OutputDeviceInfo) {
        let deviceChanged = session?.device.uid != info.uid
        deviceInfo = info
        session = OutputSwitching.session(for: info.descriptor, store: store)
        Diagnostics.log("output \(info.name) mode=\(session?.mode.rawValue ?? "none") master=\(session?.master.gain ?? 1)")
        if deviceChanged {
            teardownTimer?.invalidate()
            teardownTimer = nil
            engine.stop()
        }
        checkPermissions()
        reevaluate()
        notifyChange()
    }

    private func handleFormatChange() {
        if let id = outputMonitor.currentDevice, let info = OutputMonitor.info(for: id) {
            deviceInfo = info
            if session?.device != info.descriptor {
                session = OutputSwitching.session(for: info.descriptor, store: store)
                checkPermissions()
            }
        }
        reevaluate(forceRebuild: true)
        notifyChange()
    }

    private func handleProcessChange(_ processes: [AudioProcess]) {
        cachedRows = nil
        self.processes = processes
        reevaluate()
        notifyChange()
    }

    func applyKey(_ key: MediaKey) {
        guard var session, session.mode == .software else { return }
        guard canAdjustSoftware() else { return }
        session.master = VolumeKeyApplier.apply(key, to: session.master)
        applyMaster(session)
        if audioFailure == nil { Diagnostics.log("key \(key) -> gain \(session.master.gain) muted=\(session.master.muted)") }
    }

    private func applyMaster(_ next: OutputSession) {
        let previous = session
        session = next
        reevaluate(captureChecked: true)
        if audioFailure == nil {
            persistOutputVolume()
            onSoftwareVolumeEvent?(next.master)
        } else {
            session = previous
            onVolumeMessage?(keyRefusalMessage)
        }
        notifyChange()
    }

    private func canAdjustSoftware() -> Bool {
        if !captureAllowed() { setAudioPermissionMissing() }
        else if audioPermissionMissing { refreshPermissions() }
        guard audioFailure == nil else {
            onVolumeMessage?(keyRefusalMessage)
            return false
        }
        return true
    }

    private var keyRefusalMessage: String {
        audioPermissionMissing ? "Mac-Volume needs audio access" : "Mac-Volume cannot process audio"
    }

    /// Without audio access a tap delivers pure silence, and the taps mute the original
    /// stream, so no graph is built and the app says what is missing instead.
    private func setAudioPermissionMissing() {
        guard !audioPermissionMissing else { return }
        audioPermissionMissing = true
        audioFailure = "Mac-Volume needs access to system audio. In System Settings › Privacy & Security › Screen & System Audio Recording, turn Mac-Volume on."
        Diagnostics.log("capture permission missing; no graph is built")
        engine.stop()
        notifyChange()
    }

    public func requestAudioPermission() {
        guard !didRequestAudioPermission, promptsForPermissions else { return }
        didRequestAudioPermission = true
        CapturePermission.request()
    }

    // Recheck on output changes and when the panel opens, including at unity
    // where no graph is needed. Never poll the privacy database.
    private func checkPermissions() {
        if captureAllowed() {
            if audioPermissionMissing {
                audioPermissionMissing = false
                audioFailure = nil
            }
        } else {
            setAudioPermissionMissing()
        }
        installKeyTapIfNeeded()
    }

    public func refreshPermissions() {
        let wasMissing = audioPermissionMissing
        checkPermissions()
        if wasMissing && !audioPermissionMissing {
            reevaluate()
            notifyChange()
        }
    }

    // MARK: - graph

    private func tapSpecs() -> [AppTapSpec] {
        var grouped: [String: [UInt32]] = [:]
        for process in processes where process.objectID != ownProcessObject {
            grouped[process.identity.key, default: []].append(process.objectID)
        }
        var specs: [AppTapSpec] = []
        for (key, ids) in grouped {
            let volume = appVolumes[key] ?? AppVolume()
            guard !volume.isUnity else { continue }
            specs.append(AppTapSpec(key: key, processObjectIDs: ids, gain: volume.gain, muted: volume.muted))
        }
        return specs.sorted { $0.key < $1.key }
    }

    private func reevaluate(forceRebuild: Bool = false, captureChecked: Bool = false) {
        guard let session, let info = deviceInfo, info.id != kAudioObjectUnknown else {
            engine.stop()
            return
        }
        let plan = session.plan(apps: tapSpecs())
        guard !plan.isEmpty else {
            // The old graph still owns the audio during the teardown grace period.
            // Release every attenuator immediately, including a previously muted app.
            if let oldPlan = engine.configuration?.plan {
                engine.setMasterGain(Gain.unity)
                for spec in oldPlan.appTaps { engine.setStreamGain(key: spec.key, gain: Gain.unity) }
            }
            scheduleTeardown()
            return
        }
        teardownTimer?.invalidate()
        teardownTimer = nil

        guard captureChecked || captureAllowed() else {
            if engine.isRunning { engine.stop() }
            setAudioPermissionMissing()
            return
        }
        var needsRebuild = forceRebuild
        if audioPermissionMissing {
            audioPermissionMissing = false
            audioFailure = nil
            installKeyTapIfNeeded()
            needsRebuild = true
        }

        let config = AudioEngine.Configuration(device: info.id,
                                               deviceUID: session.device.uid,
                                               plan: plan,
                                               masterGain: session.engineMasterGain)

        if engine.isRunning, !needsRebuild,
           engine.configuration?.device == config.device,
           engine.configuration?.plan.topology == plan.topology {
            engine.setMasterGain(config.masterGain)
            for spec in plan.appTaps { engine.setStreamGain(key: spec.key, gain: spec.effectiveGain) }
            return
        }
        rebuild(config)
    }

    private func rebuild(_ config: AudioEngine.Configuration) {
        do {
            // Mute the new device's tapped audio before the old graph goes away, so an
            // output switch cannot leak full-volume audio in between.
            let prepared = try engine.prepare(config)
            engine.stop()
            try engine.start(prepared, config: config)
            audioFailure = nil
            let taps = config.plan.appTaps.count + (config.plan.needsMasterTap ? 1 : 0)
            Diagnostics.log("graph started: master=\(config.masterGain) taps=\(taps)")
            scheduleCaptureCheck()
        } catch {
            engine.stop()
            audioPermissionMissing = false
            audioFailure = error.localizedDescription
            Diagnostics.log("graph failed: \(error.localizedDescription)")
            notifyChange()
        }
    }

    private func scheduleTeardown() {
        guard engine.isRunning, teardownTimer == nil else { return }
        if idleTeardownDelay <= 0 {
            engine.stop()
            return
        }
        teardownTimer = Timer.scheduledTimer(withTimeInterval: idleTeardownDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.teardownTimer = nil
                guard let session = self.session, session.plan(apps: self.tapSpecs()).isEmpty else { return }
                self.engine.stop()
                self.notifyChange()
            }
        }
    }

    private func scheduleCaptureCheck() {
        captureTimer?.invalidate()
        captureTimer = nil
        guard !captureVerified, !captureCheckFinished else { return }
        let delay = captureSuspicions > 0 ? 3.0 : 0.5
        captureTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.performCaptureCheck() }
        }
    }

    /// The first time a graph runs we confirm that the taps really carry audio. A tap
    /// created without System Audio Recording permission delivers digital silence, and
    /// because the taps mute the original stream that would mean silence for the user.
    private func performCaptureCheck() {
        captureTimer = nil
        guard engine.isRunning, !captureVerified, !captureCheckFinished else { return }
        let stats = engine.stats
        if stats.nonSilentCallbacks > 0 {
            captureVerified = true
            captureSuspicions = 0
            audioFailure = nil
            Diagnostics.log("capture verified after \(stats.callbacks) callbacks")
            return
        }
        // No callbacks at all means the graph never ran its IO cycle, which says
        // nothing about capture. Only a running, silent tap is a reason to stop.
        guard stats.callbacks > 0 else { return }
        guard processes.contains(where: { $0.isRunningOutput && $0.objectID != ownProcessObject }) else { return }
        captureSuspicions += 1
        captureCheckFinished = true
        engine.stop()
        audioPermissionMissing = false
        audioFailure = "Mac-Volume could not capture the audio that is playing, so it stopped and left your audio alone. This can happen with protected streams; if it keeps happening, check Screen & System Audio Recording."
        Diagnostics.log("capture check: silent tap over \(stats.callbacks) callbacks; graph stopped")
        notifyChange()
    }

    private func installKeyTapIfNeeded() {
        let needed = session?.mode == .software && deviceInfo?.id != kAudioObjectUnknown
            && (!audioPermissionMissing || (promptsForPermissions && MediaKeyTap.isTrusted))
        if needed {
            if keyTap.status != .active { _ = keyTap.start() }
            if keyTap.status == .disabled, !didPromptForAccessibility, promptsForPermissions {
                didPromptForAccessibility = true
                MediaKeyTap.requestTrust()
            }
        } else if keyTap.status != .idle {
            keyTap.stop()
        }
        let wasMissing = keyTapNeedsPermission
        keyTapNeedsPermission = keyTap.status == .disabled
        if wasMissing != keyTapNeedsPermission { notifyChange() }
    }

    private func persistOutputVolume() {
        guard let session else { return }
        store.setOutputVolume(session.master, forDeviceUID: session.device.uid)
    }

    private func notifyChange() {
        onChange?()
    }
}
