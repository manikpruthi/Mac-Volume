import Foundation

/// Gain arithmetic shared by the engine, the UI and the tests.
///
/// Every gain in Mac-Volume is an attenuation factor in `0...1`. There is no boost:
/// 1.0 means "leave the samples alone", 0 means silence.
public enum Gain {
    /// macOS moves the system volume in sixteenths when a volume key is pressed.
    public static let steps: Float = 16
    public static let unity: Float = 1
    public static let silence: Float = 0

    public static func clamp(_ gain: Float) -> Float {
        guard gain.isFinite else { return silence }
        return min(max(gain, silence), unity)
    }

    /// Snaps to the 1/16 grid and moves one step, so a slider dragged to 43% still
    /// steps to 50% / 37.5% the way the system volume keys do.
    public static func stepped(_ current: Float, up: Bool) -> Float {
        let grid = (clamp(current) * steps).rounded()
        let next = up ? min(grid + 1, steps) : max(grid - 1, 0)
        return next / steps
    }

    /// Gain actually applied to one app's samples.
    ///
    /// Master and per-app gains multiply exactly once: an app is either inside the
    /// master tap or inside its own tap, never both, so `effective` is the only
    /// place the two factors meet.
    public static func effective(master: Float, masterMuted: Bool, app: Float, appMuted: Bool) -> Float {
        guard !masterMuted, !appMuted else { return silence }
        return clamp(master) * clamp(app)
    }

    /// Per-sample increment for a linear ramp that takes `rampSeconds` to get from
    /// `from` to `to`. The ramp state lives in the render callback and is carried
    /// across callbacks, so the block size does not change the ramp length.
    @inlinable
    public static func rampIncrement(from: Float, to: Float, sampleRate: Double, rampSeconds: Double) -> Float {
        guard sampleRate > 0, rampSeconds > 0 else { return to - from }
        let samples = Float(rampSeconds * sampleRate)
        guard samples >= 1 else { return to - from }
        return (to - from) / samples
    }

    /// Advances a ramped gain by one sample without overshooting its target.
    @inlinable
    public static func rampAdvance(_ current: Float, target: Float, increment: Float) -> Float {
        guard increment != 0 else { return target }
        let next = current + increment
        if increment > 0 { return next >= target ? target : next }
        return next <= target ? target : next
    }
}
