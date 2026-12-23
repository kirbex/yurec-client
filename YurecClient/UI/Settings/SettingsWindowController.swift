import AppKit
import SwiftUI

class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let hostingController = NSHostingController(rootView: SettingsView())
        let window = NSWindow(contentViewController: hostingController)
        window.title = String(localized: "Settings")
        window.styleMask = [.titled, .closable, .resizable]
        window.contentMinSize = NSSize(width: 640, height: 430)
        let bounds = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1000, height: 760)
        window.setContentSize(NSSize(width: min(820, bounds.width - 32),
                                     height: min(590, bounds.height - 64)))
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    func showWindow() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
