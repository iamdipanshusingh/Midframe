import AppKit
import SwiftUI

/// The window's content: the video, with the controls and stats floating over it.
final class ContainerView: NSView {
    var onMouseActivity: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onMouseActivity?() }
    override func mouseDown(with event: NSEvent) {
        onMouseActivity?()
        if event.clickCount == 2 { window?.toggleFullScreen(nil) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller: AppController
    private var window: NSWindow?

    init(options: LaunchOptions) {
        controller = AppController(options: options)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Midframe"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        if let size = controller.options.windowSize { window.setContentSize(size) }
        window.center()
        if !controller.options.floating && controller.options.windowSize == nil {
            window.setFrameAutosaveName("MidframeMain")
        }

        let container = ContainerView()
        container.onMouseActivity = { [weak controller] in controller?.userActivity() }
        let video = MetalVideoView()
        let controls = NSHostingView(rootView: ControlBar(model: controller.model, controller: controller))
        let overlay = NSHostingView(rootView: StatsOverlay(model: controller.model))
        let hint = NSHostingView(rootView: IdleHint(model: controller.model))
        for view in [video, hint, overlay, controls] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        controls.sizingOptions = [.intrinsicContentSize]
        overlay.sizingOptions = [.intrinsicContentSize]
        hint.sizingOptions = [.intrinsicContentSize]
        NSLayoutConstraint.activate([
            video.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            video.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            video.topAnchor.constraint(equalTo: container.topAnchor),
            video.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            controls.topAnchor.constraint(equalTo: container.topAnchor, constant: 34),
            controls.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            hint.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        window.contentView = container
        if controller.options.floating, let screen = NSScreen.main {
            // Measurement aid: a small window in the corner, above everything, on every Space (even a full-screen one,
            // which macOS allows only for a background app's windows).
            NSApp.setActivationPolicy(.accessory)
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let size = controller.options.windowSize ?? NSSize(width: 640, height: 360), area = screen.visibleFrame
            window.setFrame(NSRect(x: area.maxX - size.width - 24, y: area.minY + 24, width: size.width, height: size.height),
                            display: false)
        }
        window.makeKeyAndOrderFront(nil)
        self.window = window
        controller.attach(view: video, window: window)
        NSApp.activate()

        let options = controller.options
        if options.fullScreen { window.toggleFullScreen(nil) }
        if options.autostart { controller.start() }
        if let seconds = options.quitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { controller.stop() }

    // MARK: - Menu

    private func buildMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        submenu("Midframe", [
            item("About Midframe", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Hide Midframe", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Midframe", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Play", [
            item("Start / Stop", #selector(toggleRunning), "\r"),
            .separator(),
            item("Frame Generation", #selector(toggleFrameGeneration), "g"),
            item("Sharp (1080p generation)", #selector(qualitySharp), "1"),
            item("Fast (720p generation)", #selector(qualityFast), "2"),
            item("MetalFX Upscaling", #selector(toggleUpscaling), "u"),
            item("Stats", #selector(toggleStats), "i"),
        ])
        submenu("View", [
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
    }

    @objc private func toggleRunning() { controller.toggleRunning() }
    @objc private func toggleFrameGeneration() { controller.setFrameGeneration(!controller.model.frameGeneration) }
    @objc private func qualitySharp() { controller.setQuality(.sharp) }
    @objc private func qualityFast() { controller.setQuality(.fast) }
    @objc private func toggleUpscaling() { controller.setUpscaling(!controller.model.upscaling) }
    @objc private func toggleStats() { controller.setShowStats(!controller.model.showStats) }
}

// MARK: - Entry point

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTest.run(arguments: CommandLine.arguments))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(options: LaunchOptions(arguments: CommandLine.arguments))
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
