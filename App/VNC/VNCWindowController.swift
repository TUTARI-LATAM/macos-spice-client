import AppKit
import SwiftUI

/// Owns one native VNC console window and ties its key/window lifecycle to the model.
///
/// Closing the window always closes the RFB session (AGENTS.md security requirement), and
/// the model stops polling the clipboard first.
@MainActor
final class VNCWindowController: NSWindowController, NSWindowDelegate {
    let id = UUID()
    let model: VNCConsoleModel
    private var keyObservers: [any NSObjectProtocol] = []

    init(model: VNCConsoleModel) {
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)

        let view = VNCConsoleView(model: model,
                                  closeWindow: { [weak window] in window?.performClose(nil) })
        let hosting = NSHostingController(rootView: view)
        hosting.sceneBridgingOptions = [.toolbars, .title]
        window.contentViewController = hosting
        window.title = model.title + " — VNC"
        window.subtitle = model.endpointDescription
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.toolbarStyle = .unified
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.setContentSize(NSSize(width: 1024, height: 768))
        window.contentMinSize = NSSize(width: 320, height: 240)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("")
        window.center()

        let center = NotificationCenter.default
        keyObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                              object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.isWindowKey = true }
        })
        keyObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification,
                                              object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.isWindowKey = false }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func removeKeyObservers() {
        for observer in keyObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        keyObservers.removeAll()
    }

    func start() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        model.isWindowKey = window?.isKeyWindow ?? false
        model.start()
    }

    func windowWillClose(_ notification: Notification) {
        removeKeyObservers()
        model.stop()
        VNCWindowManager.shared.controllerDidClose(self)
    }
}

/// Opens and tracks VNC console windows (one per console, like SPICE sessions).
@MainActor
final class VNCWindowManager {
    static let shared = VNCWindowManager()

    private var controllers: [UUID: VNCWindowController] = [:]

    var hasSessions: Bool { !controllers.isEmpty }

    @discardableResult
    func open(model: VNCConsoleModel) -> VNCWindowController {
        let controller = VNCWindowController(model: model)
        controllers[controller.id] = controller
        controller.start()
        return controller
    }

    func controllerDidClose(_ controller: VNCWindowController) {
        controllers.removeValue(forKey: controller.id)
    }

    /// Closes every VNC console (application termination).
    func closeAll() {
        for controller in controllers.values {
            controller.window?.performClose(nil)
        }
        controllers.removeAll()
    }
}
