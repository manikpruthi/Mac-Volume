import Foundation

/// A small append-only log of the events that matter when something does not behave:
/// key events, graph changes, permission state and failures. Never
/// called from the render thread.
public enum Diagnostics {
    private static let limit = 256 * 1024
    private static let url: URL = {
        let directory = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/Mac-Volume")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("app.log")
    }()
    private static let queue = DispatchQueue(label: "com.macvolume.log", qos: .utility)

    public static func log(_ message: String) {
        let timestamp = Date().timeIntervalSince1970
        queue.async { write(message, at: timestamp) }
    }

    private static func write(_ message: String, at timestamp: TimeInterval) {
        rotateIfNeeded()
        let line = "[\(timestamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private static func rotateIfNeeded() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, size > limit else { return }
        let previous = url.deletingLastPathComponent().appendingPathComponent("app.log.1")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: url, to: previous)
    }
}
