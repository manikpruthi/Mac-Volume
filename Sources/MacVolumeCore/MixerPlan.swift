import Foundation

/// One app that needs its own tap because its per-app volume is not unity.
public struct AppTapSpec: Sendable, Equatable {
    public let key: String
    /// Every audio process that belongs to this app identity (Chromium helpers, XPC
    /// audio services, ...). They all go into one tap so the app is attenuated once.
    public let processObjectIDs: [UInt32]
    public let gain: Float
    public let muted: Bool

    public init(key: String, processObjectIDs: [UInt32], gain: Float, muted: Bool) {
        self.key = key
        self.processObjectIDs = processObjectIDs
        self.gain = gain
        self.muted = muted
    }

    public var effectiveGain: Float { muted ? Gain.silence : Gain.clamp(gain) }
}

/// The smallest tap/routing graph that satisfies the current volume state.
public struct EnginePlan: Sendable, Equatable {
    /// Tap on everything destined for the output device except our own process and
    /// the individually tapped apps. Only needed when software master attenuation
    /// is actually in effect.
    public var needsMasterTap: Bool
    public var appTaps: [AppTapSpec]

    public init(needsMasterTap: Bool, appTaps: [AppTapSpec]) {
        self.needsMasterTap = needsMasterTap
        self.appTaps = appTaps
    }

    /// No taps at all means no audio graph should exist.
    public var isEmpty: Bool { !needsMasterTap && appTaps.isEmpty }
}

/// Structural identity of a plan: which taps exist and which processes they cover.
/// Gains can change freely inside the same topology, without rebuilding the graph.
public struct PlanTopology: Equatable, Sendable {
    public let needsMasterTap: Bool
    public let appKeys: [String]
    public let processObjectIDs: [[UInt32]]

    public init(needsMasterTap: Bool, appKeys: [String], processObjectIDs: [[UInt32]]) {
        self.needsMasterTap = needsMasterTap
        self.appKeys = appKeys
        self.processObjectIDs = processObjectIDs
    }
}

extension EnginePlan {
    public var topology: PlanTopology {
        PlanTopology(needsMasterTap: needsMasterTap,
                     appKeys: appTaps.map(\.key),
                     processObjectIDs: appTaps.map(\.processObjectIDs))
    }
}

public enum MixerPlanner {
    /// - Parameters:
    ///   - mode: native outputs never need a master tap; macOS applies the device volume.
    ///   - master: software master state (ignored for native outputs).
    ///   - apps: one entry per app that currently has a live audio process. Apps left at
    ///     unity are not tapped, so they keep playing on the direct path at unity gain.
    public static func plan(mode: OutputMode, master: OutputVolume, apps: [AppTapSpec]) -> EnginePlan {
        let appTaps = apps
            .filter { $0.muted || $0.gain < 0.999 }
            .sorted { $0.key < $1.key }
        let needsMaster = mode == .software && !master.isUnity
        return EnginePlan(needsMasterTap: needsMaster, appTaps: appTaps)
    }

    /// Gain the engine applies to the summed streams.
    public static func engineMasterGain(mode: OutputMode, master: OutputVolume) -> Float {
        mode == .software ? master.effectiveGain : Gain.unity
    }
}
