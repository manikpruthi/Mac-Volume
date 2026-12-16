import AppKit
import Foundation
import MacVolumeAudio
import MacVolumeCore

/// Records what macOS receives from the volume knob.
///
/// This has to run inside Mac-Volume itself: a media key tap is only delivered to a
/// process that is trusted for Accessibility, and the app is the identity the user
/// grants that permission to.
enum KeyDiagnostic {
    private static let names: [Int: String] = [
        0: "SOUND_UP", 1: "SOUND_DOWN", 2: "BRIGHTNESS_UP", 3: "BRIGHTNESS_DOWN",
        4: "CAPS_LOCK", 5: "HELP", 6: "POWER", 7: "MUTE",
        16: "PLAY", 17: "NEXT", 18: "PREVIOUS", 19: "FAST", 20: "REWIND",
    ]

    @MainActor
    static func run(seconds: Double, logPath: String?) {
        let path = logPath ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/Mac-Volume/keys.log")
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: nil)
        let handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        func log(_ line: String) {
            let stamped = "[\(formatter.string(from: Date()))] \(line)\n"
            print(stamped, terminator: "")
            if let data = stamped.data(using: .utf8) { try? handle?.write(contentsOf: data) }
        }

        var events = 0
        var seen: Set<String> = []
        let taps: [(String, MediaKeyTap)] = [("HID", MediaKeyTap()), ("SESSION", MediaKeyTap())]
        for (label, tap) in taps {
            tap.observer = { keyCode, isDown, isRepeat, data1 in
                events += 1
                seen.insert(label)
                let name = names[keyCode] ?? "code\(keyCode)"
                log("\(label) KEY \(name) (\(keyCode)) \(isDown ? "DOWN" : "UP  ") repeat=\(isRepeat) data1=0x\(String(data1, radix: 16))")
            }
        }

        // A diagnostic instance is not the normal app, but it should still answer
        // AppleEvents so Finder does not report it as not responding.
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        log("Mac-Volume key diagnostic, \(Int(seconds))s, log: \(path)")
        for (label, tap) in taps {
            let active = tap.start(listenOnly: true, location: label == "HID" ? .hid : .session)
            log(active ? "\(label) tap active (listen only, nothing is swallowed)"
                       : "\(label) tap DISABLED: grant Accessibility to Mac-Volume in System Settings › Privacy & Security")
        }
        log("READY — turn the AULA F75 knob: up, down, fast, then press it")

        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
        }
        for (_, tap) in taps { tap.stop() }
        log("done: \(events) media key events, delivered to: \(seen.sorted().joined(separator: ", "))")
        try? handle?.close()
    }
}
