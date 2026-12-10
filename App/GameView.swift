import AppKit
import QuartzCore

/// The window's content: a CAMetalLayer the Direct3D device presents into from the game's thread.
/// The game renders at its own back-buffer size; Present scales that into the layer, keeping the
/// aspect ratio.
///
/// The mouse pointer is invisible over the view while the window is key: the game takes no mouse
/// input (DirectInput's mouse reports no movement). Over the title bar, the menu bar and other
/// apps it is the normal arrow. With the first-person camera on (Runtime/Game/FirstPerson.swift)
/// the window locks the pointer while it is key, and the mouse turns the view.
final class GameView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        metalLayer.device = MetalContext.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        // The view's cursor while the pointer is over it in the key window; follows resizes.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("GameView is created in code") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalLayer.contentsScale = window?.backingScaleFactor ?? 2
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.drawableSize = CGSize(width: max(bounds.width * scale, 1), height: max(bounds.height * scale, 1))
    }

    override var acceptsFirstResponder: Bool { true }

    // MARK: Mouse pointer

    /// A cursor with a fully transparent image.
    private static let hiddenCursor: NSCursor = {
        let size = 16
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: size * 4, bitsPerPixel: 32)!
        rep.bitmapData?.initialize(repeating: 0, count: size * size * 4)
        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: .zero)
    }()

    override func cursorUpdate(with event: NSEvent) { GameView.hiddenCursor.set() }

    /// Without a mouse move there is no cursor update: hide it when the window becomes key (at
    /// launch, after switching back) with the pointer already over the view.
    private func hideCursorIfInside() {
        guard let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if bounds.contains(point) { GameView.hiddenCursor.set() }
    }

    // MARK: Keyboard → DirectInput

    override func keyDown(with event: NSEvent) { key(event.keyCode, down: true) }
    override func keyUp(with event: NSEvent) { key(event.keyCode, down: false) }

    /// Modifier keys arrive as flag changes; the key code says which one changed.
    override func flagsChanged(with event: NSEvent) {
        let flags = event.modifierFlags
        let down: Bool
        switch event.keyCode {
        case 0x38, 0x3C: down = flags.contains(.shift)
        case 0x3B, 0x3E: down = flags.contains(.control)
        case 0x3A, 0x3D: down = flags.contains(.option)
        case 0x37, 0x36: down = flags.contains(.command)
        case 0x39: down = flags.contains(.capsLock)
        default: return
        }
        key(event.keyCode, down: down)
    }

    private func key(_ code: UInt16, down: Bool) {
        guard let dik = KeyboardMap.dik[code] else { return }
        if FirstPerson.key(dik, down: down) { return }
        coi_input_set_key(dik, down ? 1 : 0)
    }

    // MARK: First person: mouse look and click to throw

    private var pointerLocked = false
    private var clickThrows = false

    /// Locks the pointer (centred in the view) while first person is on and the window is key, so
    /// the mouse only turns the view; unlocks it otherwise. Called on key changes and by the View menu.
    func updatePointerLock() {
        let lock = FirstPerson.enabled && (window?.isKeyWindow ?? false)
        guard lock != pointerLocked else { return }
        pointerLocked = lock
        if lock, let window, let primary = NSScreen.screens.first {
            let rect = window.convertToScreen(convert(bounds, to: nil))
            CGWarpMouseCursorPosition(CGPoint(x: rect.midX, y: primary.frame.maxY - rect.midY))   // Quartz: y down
        }
        CGAssociateMouseAndMouseCursorPosition(lock ? 0 : 1)
        coi_log_text("Window: pointer \(lock ? "locked for mouse look" : "free")")
        if !lock, clickThrows {
            clickThrows = false
            coi_input_set_key(0x1D, 0)
        }
    }

    override func mouseMoved(with event: NSEvent) { look(event) }
    override func mouseDragged(with event: NSEvent) { look(event) }
    override func rightMouseDragged(with event: NSEvent) { look(event) }
    override func otherMouseDragged(with event: NSEvent) { look(event) }

    private func look(_ event: NSEvent) {
        guard pointerLocked else { return }
        FirstPerson.mouseX += Double(event.deltaX)
        FirstPerson.mouseY += Double(event.deltaY)
    }

    /// A left click throws (Ctrl, the default layout's throw key) while the camera is in Mickey's head.
    override func mouseDown(with event: NSEvent) {
        guard pointerLocked, FirstPerson.active else { return }
        clickThrows = true
        coi_input_set_key(0x1D, 1)
    }

    override func mouseUp(with event: NSEvent) {
        guard clickThrows else { return }
        clickThrows = false
        coi_input_set_key(0x1D, 0)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        // Keys held while the window loses focus would otherwise stay down for the game.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            coi_input_clear_keys()
            FirstPerson.releaseKeys()
            MainActor.assumeIsolated { self?.updatePointerLock() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hideCursorIfInside()
                self?.updatePointerLock()
            }
        }
        window.makeFirstResponder(self)
    }
}
