import ApplicationServices
import Foundation

/// Whether this process may capture other apps' audio.
///
/// Without the permission a Core Audio process tap is still created and its callback
/// still runs, but it delivers pure digital silence. Because mac-volume's taps mute the
/// original stream, building a graph without the permission would mean silence for the
/// user, so the permission is checked before anything is built.
public enum CapturePermission {
    public static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Asks macOS to prompt and to list this app under Privacy & Security › Screen &
    /// System Audio Recording. macOS only prompts until the user answers, so this is
    /// called once.
    public static func request() { _ = CGRequestScreenCaptureAccess() }
}
