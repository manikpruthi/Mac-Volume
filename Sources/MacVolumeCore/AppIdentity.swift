import Foundation

/// Facts about one audio-producing process, gathered by the app (Core Audio + libproc)
/// and handed to the pure resolver so identity rules can be unit tested.
public struct ProcessFacts: Sendable, Equatable {
    public struct Ancestor: Sendable, Equatable {
        public var pid: Int32
        public var bundleID: String?
        public var executablePath: String?

        public init(pid: Int32, bundleID: String?, executablePath: String?) {
            self.pid = pid
            self.bundleID = bundleID
            self.executablePath = executablePath
        }
    }

    public var pid: Int32
    /// Bundle ID as reported by the Core Audio process object (empty for plain executables).
    public var bundleID: String?
    public var executablePath: String?
    /// Nearest parent first.
    public var ancestors: [Ancestor]

    public init(pid: Int32, bundleID: String?, executablePath: String?, ancestors: [Ancestor] = []) {
        self.pid = pid
        self.bundleID = bundleID
        self.executablePath = executablePath
        self.ancestors = ancestors
    }
}

/// Stable identity for an app. `key` survives restarts and is what settings persist under.
public struct AppIdentity: Sendable, Equatable, Hashable {
    public let key: String
    public let displayName: String
    /// True when the audio comes from a real application bundle.
    public let isApplication: Bool
    public let isSystemSounds: Bool
    /// Path of the owning `.app`, used for the icon in the mixer.
    public let bundlePath: String?

    public init(key: String, displayName: String, isApplication: Bool,
                isSystemSounds: Bool = false, bundlePath: String? = nil) {
        self.key = key
        self.displayName = displayName
        self.isApplication = isApplication
        self.isSystemSounds = isSystemSounds
        self.bundlePath = bundlePath
    }
}

public enum AppIdentityResolver {
    /// Bundle path of the outermost `.app` in an executable path, e.g.
    /// `/Applications/Google Chrome.app` for
    /// `/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/…`.
    /// Chromium and Electron helpers therefore resolve to the browser that owns them.
    public static func owningAppBundlePath(executablePath: String) -> String? {
        // The first ".app/" from the left is the outermost bundle; the bundle path
        // ends just before that separator.
        guard let range = executablePath.range(of: ".app/", options: [.caseInsensitive]) else { return nil }
        let end = executablePath.index(before: range.upperBound)
        let path = String(executablePath[executablePath.startIndex..<end])
        return path.count > 1 ? path : nil
    }

    /// `bundleIDForAppAt` and `displayNameForAppAt` are injected so the resolver stays pure.
    public static func resolve(_ facts: ProcessFacts,
                               bundleIDForAppAt: (String) -> String?,
                               displayNameForAppAt: (String) -> String?) -> AppIdentity {
        let path = facts.executablePath ?? ""

        if facts.bundleID == "systemsoundserverd" || path.hasSuffix("/systemsoundserverd") {
            return AppIdentity(key: "system.sounds", displayName: "System Sounds",
                               isApplication: false, isSystemSounds: true)
        }

        if let appPath = owningAppBundlePath(executablePath: path),
           let bundleID = bundleIDForAppAt(appPath) {
            let name = displayNameForAppAt(appPath) ?? appPath.split(separator: "/").last.map(String.init) ?? bundleID
            return AppIdentity(key: "app:" + bundleID, displayName: name, isApplication: true, bundlePath: appPath)
        }

        // No enclosing bundle: a helper or XPC service may still belong to an app.
        for ancestor in facts.ancestors {
            if let ancestorPath = ancestor.executablePath,
               let appPath = owningAppBundlePath(executablePath: ancestorPath),
               let bundleID = bundleIDForAppAt(appPath) {
                let name = displayNameForAppAt(appPath) ?? bundleID
                return AppIdentity(key: "app:" + bundleID, displayName: name, isApplication: true, bundlePath: appPath)
            }
            if let bundleID = ancestor.bundleID, !bundleID.isEmpty, !isHelperBundleID(bundleID) {
                return AppIdentity(key: "app:" + bundleID, displayName: bundleID, isApplication: false)
            }
        }

        if let bundleID = facts.bundleID, !bundleID.isEmpty, !isHelperBundleID(bundleID) {
            return AppIdentity(key: "app:" + bundleID,
                               displayName: friendlyName(forBundleID: bundleID) ?? bundleID,
                               isApplication: false)
        }

        if !path.isEmpty {
            let name = path.split(separator: "/").last.map(String.init) ?? path
            return AppIdentity(key: "path:" + path, displayName: name, isApplication: false)
        }

        return AppIdentity(key: "pid:\(facts.pid)", displayName: "Process \(facts.pid)", isApplication: false)
    }

    /// Display names for system audio services that have no app bundle of their own.
    /// Safari's audio, for example, comes from a WebKit service that lives in the system
    /// framework, so there is no public way to link it back to the app that hosts it.
    public static func friendlyName(forBundleID bundleID: String) -> String? {
        switch bundleID {
        case "com.apple.WebKit.GPU": return "WebKit audio (browser or app)"
        case "com.apple.WebKit.Networking": return "WebKit networking"
        case "com.apple.audiomxd": return "System audio mixer"
        default: return nil
        }
    }

    static func isHelperBundleID(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return lower.contains(".helper") || lower.hasSuffix(".xpc") || lower.contains(".service")
    }
}
