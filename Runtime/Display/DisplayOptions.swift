import CoreGraphics
import Foundation

/// The display settings Feral's launcher layer (`CMacGame`) kept for the game, the display modes
/// Direct3D reports, and the bridge from the game's choices to the window.
///
/// **How the game uses them** (disassembly):
/// - At start-up `oz::ViewerApp::Init` asks `CMacGame::GetFullScreen` and
///   `CMacGame::LoadDisplayOptions` (width, height, antialiasing), then creates its render window:
///   windowed, a swap chain of that size; full screen, the device reset to it.
/// - **Help and Options → Video → CONFIRM** runs `oz::UIMenuBars::ApplyVideoOptions`:
///   `LoadDisplayOptions`, the chosen mode, `SetFullScreen`, `SaveDisplayOptions`, then
///   `DX9Renderer::CreateRenderWindow`. The game then asks "keep these display settings?" and
///   applies the old ones again on No.
///
/// **The port** keeps the settings in `<writable>/display.txt`. Full screen is macOS full screen
/// (`fullScreenHandler`, set by the app). In a window, the app sizes the content to the presented
/// back buffer (`D3D9Device.backBufferSizeHandler`).
enum DisplayOptions {
    struct Settings: Equatable {
        var width = 1280, height = 720
        var fullScreen = false
        /// VideoOptions +0x18: 4 when the game's AntiAlias box is ticked, else 0.
        var antialias = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: Settings?
    /// Called on the main thread when the game switches full screen on or off.
    nonisolated(unsafe) static var fullScreenHandler: ((Bool) -> Void)?

    static var settings: Settings {
        lock.lock()
        defer { lock.unlock() }
        if let stored { return stored }
        let loaded = load()
        stored = loaded
        return loaded
    }

    fileprivate static func update(_ change: (inout Settings) -> Void) {
        lock.lock()
        var s = stored ?? load()
        let before = s
        change(&s)
        stored = s
        lock.unlock()
        if s != before { save(s) }
    }

    /// The window entered or left full screen on its own (green button, Window menu): remembered for
    /// the next start, without telling the game, whose Video menu shows its own state.
    static func noteFullScreen(_ on: Bool) { update { $0.fullScreen = on } }

    // MARK: File

    private static var path: String {
        var buffer = [CChar](repeating: 0, count: 1400)
        coi_host_path("display.txt", &buffer, buffer.count, 1)
        return String(cString: buffer)
    }

    private static func load() -> Settings {
        var s = Settings()
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return s }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let value = Int(parts[1]) else { continue }
            switch parts[0] {
            case "width" where value >= 320: s.width = value
            case "height" where value >= 200: s.height = value
            case "fullscreen": s.fullScreen = value != 0
            case "antialias": s.antialias = value
            default: break
            }
        }
        return s
    }

    private static func save(_ s: Settings) {
        let text = "width=\(s.width)\nheight=\(s.height)\nfullscreen=\(s.fullScreen ? 1 : 0)\nantialias=\(s.antialias)\n"
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            coi_log_text("Display: could not save \(path): \(error)")
        }
    }

    // MARK: Display modes

    /// The main display's current mode in pixels (a Retina "looks like 1512×982" mode is 3024×1964).
    static let nativeSize: (width: Int, height: Int) = {
        guard let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()), mode.pixelWidth > 0 else { return (1920, 1080) }
        return (mode.pixelWidth, mode.pixelHeight)
    }()

    /// The full-screen modes Direct3D reports (`GetAdapterModeCount` / `EnumAdapterModes`), which
    /// become the Video menu's Resolution list: the common sizes that fit the main display, its
    /// size in points and its size in pixels.
    static let modes: [(UInt32, UInt32)] = {
        let common = [(640, 480), (800, 600), (1024, 768), (1280, 720), (1280, 800), (1366, 768), (1440, 900), (1600, 900),
                      (1680, 1050), (1920, 1080), (1920, 1200), (2560, 1440), (2560, 1600), (2880, 1800), (3200, 1800),
                      (3840, 2160), (5120, 2880)]
        let native = nativeSize
        var sizes = common.filter { $0.0 <= native.width && $0.1 <= native.height }
        if let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()) { sizes.append((mode.width, mode.height)) }
        sizes.append(native)
        var seen = Set<Int>()
        let unique = sizes.filter { seen.insert($0.0 << 16 | $0.1).inserted }.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        coi_log_text("Display: main display \(native.width)×\(native.height) pixels, \(unique.count) modes up to it")
        return unique.map { (UInt32($0.0), UInt32($0.1)) }
    }()
}

// MARK: - Called from C (coi_feral.c, coi_win32.c)

/// CMacGame::GetFullScreen / LoadDisplayOptions: the saved settings. Returns full screen.
@_cdecl("coi_display_get")
func coi_display_get(_ width: UnsafeMutablePointer<Int32>?, _ height: UnsafeMutablePointer<Int32>?,
                     _ antialias: UnsafeMutablePointer<Int32>?) -> Int32 {
    let s = DisplayOptions.settings
    width?.pointee = Int32(s.width)
    height?.pointee = Int32(s.height)
    antialias?.pointee = Int32(s.antialias)
    return s.fullScreen ? 1 : 0
}

/// CMacGame::SaveDisplayOptions.
@_cdecl("coi_display_save_mode")
func coi_display_save_mode(_ width: Int32, _ height: Int32, _ antialias: Int32) {
    guard width >= 320, height >= 200 else { return }
    coi_log_text("Display: the game saves \(width)×\(height), antialias \(antialias)")
    DisplayOptions.update { $0.width = Int(width); $0.height = Int(height); $0.antialias = Int(antialias) }
}

/// CMacGame::SetFullScreen: remembered, and the window follows.
@_cdecl("coi_display_set_fullscreen")
func coi_display_set_fullscreen(_ on: Int32) {
    coi_log_text("Display: the game sets full screen \(on != 0 ? "on" : "off")")
    DisplayOptions.update { $0.fullScreen = on != 0 }
    let handler = DisplayOptions.fullScreenHandler
    DispatchQueue.main.async { handler?(on != 0) }
}

/// GetSystemMetrics(SM_CXSCREEN / SM_CYSCREEN).
@_cdecl("coi_display_native_size")
func coi_display_native_size(_ width: UnsafeMutablePointer<Int32>?, _ height: UnsafeMutablePointer<Int32>?) {
    width?.pointee = Int32(DisplayOptions.nativeSize.width)
    height?.pointee = Int32(DisplayOptions.nativeSize.height)
}
