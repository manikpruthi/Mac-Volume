import AppKit
import ApplicationServices
import Foundation
import MacVolumeCore

/// Active Core Graphics event tap on NSSystemDefined (subtype 8) media keys.
///
/// The tap is only installed while a fixed-volume output is selected: on native
/// outputs macOS already handles the knob and mac-volume must not be in the way.
/// Returning `nil` from the callback swallows the event, which is how a software
/// volume step replaces the system one instead of doubling it.
///
/// The instance is created, used and destroyed on the main thread, and the tap source
/// is scheduled on the main run loop, so its callback also runs on the main thread.
/// `@unchecked Sendable` records that confinement so the C callback can reach it.
public final class MediaKeyTap: @unchecked Sendable {
    public enum Status: Equatable {
        case idle
        case active
        /// Created but not enabled: the app is not trusted for Accessibility.
        case disabled
    }

    /// Called on the main thread for every media key-down.
    /// - Parameters: key, whether this event is a duplicate of the previous detent, timestamp.
    public var handler: (@MainActor (MediaKey, Bool, TimeInterval) -> KeyDecision)?
    /// Called for every media key event (down and up). Used by the key diagnostic.
    public var observer: (@MainActor (_ keyCode: Int, _ isDown: Bool, _ isRepeat: Bool, _ data1: Int) -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastKeyDown: [Int: TimeInterval] = [:]
    public private(set) var status: Status = .idle

    /// Where the tap sits in the event stream. `.hid` is the earliest point and sees
    /// media keys before the system handles them; `.session` is the location most
    /// media-key tools use. The diagnostic runs both so the knob can be checked against
    /// whichever one macOS delivers to.
    public enum Location {
        case hid
        case session
    }

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Asks macOS to show the Accessibility prompt for this app.
    public static func requestTrust() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// - Parameter listenOnly: observe without ever swallowing an event (key diagnostic).
    @discardableResult
    public func start(listenOnly: Bool = false, location: Location = .hid) -> Bool {
        stop()
        guard let port = CGEvent.tapCreate(tap: location == .hid ? .cghidEventTap : .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: listenOnly ? .listenOnly : .defaultTap,
                                           eventsOfInterest: CGEventMask(1 << 14),
                                           callback: mediaKeyCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            status = .disabled
            return false
        }
        tap = port
        let created = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        source = created
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        status = CGEvent.tapIsEnabled(tap: port) ? .active : .disabled
        return status == .active
    }

    public func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        source = nil
        tap = nil
        lastKeyDown.removeAll()
        status = .idle
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            status = .active
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == 14, let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let data1 = nsEvent.data1
        let keyCode = Int((data1 & 0xFFFF0000) >> 16)
        let isDown = ((data1 & 0x0000FF00) >> 8) == 0xA
        let isRepeat = (data1 & 0x1) == 1
        // The tap source is scheduled on the main run loop, so this callback is on the
        // main thread and can reach main-actor state without a hop.
        MainActor.assumeIsolated { observer?(keyCode, isDown, isRepeat, data1) }

        guard isDown, let key = MediaKey(rawValue: keyCode) else {
            return Unmanaged.passUnretained(event)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let duplicate = KeyRouting.isDuplicate(previous: lastKeyDown[keyCode], now: now)
        if !duplicate { lastKeyDown[keyCode] = now }
        let decision = MainActor.assumeIsolated { handler?(key, duplicate, now) ?? .passThrough }
        return decision == .consume ? nil : Unmanaged.passUnretained(event)
    }
}

private let mediaKeyCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()
    return tap.handle(type: type, event: event)
}
