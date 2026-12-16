import AppKit
import MacVolumeControl

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = VolumeController()
    private let hud = VolumeHUD()
    private var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = StatusItemController(controller: controller)
        statusItem = item
        item.install()

        controller.onChange = { [weak self] in
            self?.statusItem?.refresh()
        }
        controller.onSoftwareVolumeEvent = { [weak self] volume in
            self?.hud.show(volume: volume)
        }
        controller.onVolumeMessage = { [weak self] message in
            self?.hud.show(message: message)
        }
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
