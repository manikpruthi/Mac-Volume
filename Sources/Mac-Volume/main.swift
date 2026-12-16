import AppKit

let arguments = CommandLine.arguments

if let index = arguments.firstIndex(of: "--diagnose-keys") {
    let seconds = index + 1 < arguments.count ? Double(arguments[index + 1]) ?? 60 : 60
    var logPath: String?
    if let logIndex = arguments.firstIndex(of: "--log"), logIndex + 1 < arguments.count {
        logPath = arguments[logIndex + 1]
    }
    KeyDiagnostic.run(seconds: seconds, logPath: logPath)
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
