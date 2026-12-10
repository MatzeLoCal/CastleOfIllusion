import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var gameView: GameView?
    /// The recompiled game: guest memory, the mapped binary, native replacements. Kept for the run.
    private var runtime: GuestRuntime?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenus()
        createWindow()

        let install: GameInstall
        do {
            if let configured = try GameLocator.configured() {
                install = configured
            } else if let chosen = GameLocator.chooseWithPanel() {
                install = chosen
            } else {
                NSApp.terminate(nil)
                return
            }
        } catch {
            fail("The configured game could not be used", error)
            return
        }
        loadGame(install)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Loads the game and runs it on its own thread: static initializers, then WinMain, which
    /// presents into the window's Metal layer. The app quits when WinMain returns.
    private func loadGame(_ install: GameInstall) {
        do {
            let runtime = try GuestRuntime(install: install)
            self.runtime = runtime
            D3D9Device.layer = gameView?.metalLayer
            D3D9Device.frameRateHandler = { [weak window] fps in
                DispatchQueue.main.async { window?.title = String(format: "Castle of Illusion — %.0f fps", fps) }
            }
            D3D9Device.backBufferSizeHandler = { [weak self] width, height in
                DispatchQueue.main.async { self?.followBackBuffer(width, height) }
            }
            DisplayOptions.fullScreenHandler = { [weak self] on in self?.setFullScreen(on) }
            // The game starts in full screen when it was left that way (it asks CMacGame::GetFullScreen).
            if DisplayOptions.settings.fullScreen { setFullScreen(true) }
            // `COI_QUIT_AFTER=<seconds>` ends a window test run by itself.
            if let seconds = ProcessInfo.processInfo.environment["COI_QUIT_AFTER"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    coi_log_text("Window: COI_QUIT_AFTER \(seconds) s reached, quitting")
                    NSApp.terminate(nil)
                }
            }
            GamePads.start()
            _ = GuestRuntime.runOnGuestThread(name: "WinMain") { cpu in
                _ = coi_register_current_thread(cpu, "WinMain")
                runtime.runStaticInitializers(cpu)
                let result = runtime.runWinMain(cpu)
                print("WinMain returned \(result)")
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } catch {
            fail("The original game could not be loaded", error)
        }
    }

    private func fail(_ message: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "\(error)"
        alert.alertStyle = .critical
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func createWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Castle of Illusion"
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        let view = GameView(frame: window.contentLayoutRect)
        gameView = view
        window.contentView = view
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = window
    }

    private func buildMenus() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Castle of Illusion",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Castle of Illusion", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Castle of Illusion", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let viewMenu = NSMenu(title: "View")
        let firstPerson = viewMenu.addItem(withTitle: "First-Person Camera", action: #selector(toggleFirstPerson(_:)), keyEquivalent: "p")
        firstPerson.keyEquivalentModifierMask = [.command, .control]
        firstPerson.target = self
        firstPerson.state = FirstPerson.enabled ? .on : .off
        let viewItem = NSMenuItem()
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let controllerMenu = NSMenu(title: "Controller")
        let testRumble = controllerMenu.addItem(withTitle: "Test Rumble", action: #selector(testRumble(_:)), keyEquivalent: "")
        testRumble.target = self
        let controllerItem = NSMenuItem()
        controllerItem.submenu = controllerMenu
        mainMenu.addItem(controllerItem)

        let windowMenu = NSMenu(title: "Window")
        let fullScreen = windowMenu.addItem(withTitle: "Enter Full Screen",
                                            action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    // MARK: Full screen and resolution

    /// The size of the back buffer the game presents last, which a window shows 1:1 in points.
    private var backBufferSize = NSSize(width: 1280, height: 720)
    /// Full screen as last asked for, by the game or the window: the window's own state changes only
    /// after the animation, and a resize must not land in between.
    private var wantsFullScreen = false

    /// The game's Video menu, or its start-up, switched full screen (macOS full screen, its own Space).
    func setFullScreen(_ on: Bool) {
        guard let window else { return }
        wantsFullScreen = on
        if window.styleMask.contains(.fullScreen) != on {
            coi_log_text("Window: \(on ? "entering" : "leaving") full screen for the game")
            window.toggleFullScreen(nil)
        }
    }

    /// The game presents at a new size (start-up, or a resolution chosen in its Video menu): the
    /// window takes that size in points, made smaller to fit the screen, and keeps its aspect ratio
    /// when resized. In full screen only the aspect ratio changes; Present fits the picture with bars.
    private func followBackBuffer(_ width: Int, _ height: Int) {
        guard let window, width > 0, height > 0 else { return }
        backBufferSize = NSSize(width: width, height: height)
        window.contentAspectRatio = backBufferSize
        guard !wantsFullScreen, !window.styleMask.contains(.fullScreen) else { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let chrome = window.frameRect(forContentRect: .zero).size   // title bar
        let scale = min(1, (screen.width - chrome.width) / backBufferSize.width, (screen.height - chrome.height) / backBufferSize.height)
        let content = NSSize(width: (backBufferSize.width * scale).rounded(), height: (backBufferSize.height * scale).rounded())
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)   // keep the top-left corner
        frame.origin.x = min(max(frame.minX, screen.minX), screen.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, screen.minY), screen.maxY - frame.height)
        window.setFrame(frame, display: true)
        coi_log_text("Window: content \(Int(window.contentLayoutRect.width))×\(Int(window.contentLayoutRect.height)) points for a \(width)×\(height) back buffer (screen \(Int(screen.width))×\(Int(screen.height)) points)")
    }

    /// Plays the left (heavy) motor, then the right (light) one, on the first controller: the same
    /// path the game's XInputSetState takes, for checking haptics without finding a rumble moment.
    @objc private func testRumble(_ sender: Any?) {
        guard PadRumble.test() else {
            NSSound.beep()
            return
        }
    }

    /// View ▸ First-Person Camera (an experiment, Runtime/Game/FirstPerson.swift): the game thread
    /// picks the switch up on its next frame; the window locks or frees the pointer for mouse look.
    @objc private func toggleFirstPerson(_ sender: NSMenuItem) {
        FirstPerson.enabled.toggle()
        sender.state = FirstPerson.enabled ? .on : .off
        gameView?.updatePointerLock()
        coi_log_text("FirstPerson: \(FirstPerson.enabled ? "on" : "off") (View menu)")
    }
}

// MARK: - The window entering or leaving full screen

extension AppDelegate: NSWindowDelegate {
    /// Full screen chosen with the green button or Window ▸ Enter Full Screen is remembered for the
    /// next start too. The game's own Video menu keeps showing the state it set itself.
    func windowDidEnterFullScreen(_ notification: Notification) {
        wantsFullScreen = true
        coi_log_text("Window: in full screen")
        DisplayOptions.noteFullScreen(true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        wantsFullScreen = false
        coi_log_text("Window: out of full screen")
        DisplayOptions.noteFullScreen(false)
        // The game may have changed its resolution while the window was in full screen.
        followBackBuffer(Int(backBufferSize.width), Int(backBufferSize.height))
    }
}
