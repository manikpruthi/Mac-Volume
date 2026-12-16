import AppKit
import CoreAudio
import Darwin
import Foundation
import MacVolumeCore

/// One Core Audio process object, resolved to a stable app identity.
public struct AudioProcess: Equatable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let identity: AppIdentity
    public let isRunningOutput: Bool
    /// Devices this process is sending audio to, so "is audio reaching our device"
    /// can be answered without listening.
    public let devices: [AudioObjectID]

    public init(objectID: AudioObjectID, pid: pid_t, bundleID: String?, identity: AppIdentity,
                isRunningOutput: Bool, devices: [AudioObjectID]) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.identity = identity
        self.isRunningOutput = isRunningOutput
        self.devices = devices
    }
}

/// Gathers the facts the pure identity resolver needs. Kept separate so the resolver
/// itself stays unit testable.
public enum ProcessFactsProvider {
    public static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }

    public static func facts(pid: pid_t, bundleID processBundleID: String?) -> ProcessFacts {
        var ancestors: [ProcessFacts.Ancestor] = []
        var current = parentPID(pid)
        var depth = 0
        while let ancestor = current, depth < 4 {
            let path = executablePath(ancestor)
            let identifier = path.flatMap { bundleID(forExecutableAt: $0) }
            ancestors.append(ProcessFacts.Ancestor(pid: ancestor, bundleID: identifier, executablePath: path))
            current = parentPID(ancestor)
            depth += 1
        }
        return ProcessFacts(pid: pid, bundleID: processBundleID, executablePath: executablePath(pid), ancestors: ancestors)
    }

    public static func bundleID(forAppAt path: String) -> String? {
        Bundle(path: path)?.bundleIdentifier
    }

    public static func displayName(forAppAt path: String) -> String? {
        guard let bundle = Bundle(path: path) else { return nil }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !name.isEmpty { return name }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty { return name }
        return bundle.bundleURL.deletingPathExtension().lastPathComponent
    }

    /// Bundle ID of the app bundle that contains this executable, if any.
    private static func bundleID(forExecutableAt path: String) -> String? {
        guard let appPath = AppIdentityResolver.owningAppBundlePath(executablePath: path) else { return nil }
        return bundleID(forAppAt: appPath)
    }

    public static func resolveIdentity(pid: pid_t, bundleID processBundleID: String?) -> AppIdentity {
        AppIdentityResolver.resolve(facts(pid: pid, bundleID: processBundleID),
                                    bundleIDForAppAt: bundleID(forAppAt:),
                                    displayNameForAppAt: displayName(forAppAt:))
    }
}

/// Event-driven view of the processes that can produce audio.
public final class ProcessMonitor {
    public var onChange: (([AudioProcess]) -> Void)?

    private var listListener: PropertyListener?
    private var processListeners: [AudioObjectID: PropertyListener] = [:]
    private var identityCache: [pid_t: AppIdentity] = [:]
    public init() {}

    public private(set) var processes: [AudioProcess] = []

    public func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        listListener = PropertyListener(object: system, address: CA.address(kAudioHardwarePropertyProcessObjectList)) { [weak self] _, _ in
            self?.refresh()
        }
        refresh()
    }

    public func stop() {
        listListener?.invalidate()
        listListener = nil
        for (_, listener) in processListeners { listener.invalidate() }
        processListeners.removeAll()
        identityCache.removeAll()
        processes = []
    }

    public func refresh() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let objects = CA.objectArray(system, kAudioHardwarePropertyProcessObjectList)
        var seen = Set<AudioObjectID>()
        var result: [AudioProcess] = []
        var livePIDs = Set<pid_t>()

        for object in objects {
            seen.insert(object)
            guard let pid = CA.scalar(object, kAudioProcessPropertyPID, as: pid_t.self) else { continue }
            livePIDs.insert(pid)
            let bundleID = CA.string(object, kAudioProcessPropertyBundleID)
            let identity: AppIdentity
            if let cached = identityCache[pid] {
                identity = cached
            } else {
                identity = ProcessFactsProvider.resolveIdentity(pid: pid, bundleID: bundleID)
                identityCache[pid] = identity
            }
            let running = CA.scalar(object, kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 0
            let devices = CA.objectArray(object, kAudioProcessPropertyDevices)
            result.append(AudioProcess(objectID: object, pid: pid, bundleID: bundleID,
                                       identity: identity, isRunningOutput: running != 0, devices: devices))
        }

        identityCache = identityCache.filter { livePIDs.contains($0.key) }

        for (object, listener) in processListeners where !seen.contains(object) {
            listener.invalidate()
            processListeners.removeValue(forKey: object)
        }
        for object in objects where processListeners[object] == nil {
            if let listener = PropertyListener(object: object, address: CA.address(kAudioProcessPropertyIsRunningOutput),
                                               block: { [weak self] _, _ in self?.refresh() }) {
                processListeners[object] = listener
            }
        }

        guard result != processes else { return }
        processes = result
        onChange?(result)
    }
}
