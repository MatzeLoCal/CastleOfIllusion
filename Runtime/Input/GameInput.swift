import Foundation
import GameController

// Input for the game, as its Windows code expects it:
// - the keyboard through DirectInput (a 256-byte DIK table in coi_dinput.c), filled from macOS key
//   codes by the window;
// - game pads through XInputGetState, up to four: PlayStation 3 controllers first (read directly,
//   `DualShock3`, as macOS never switches them on), then the GameController framework's pads (Xbox,
//   DualShock 4, DualSense, Switch, MFi) in connection order;
// - scripted presses (`COI_PRESS`) for headless runs, driven by the frame counter.

/// macOS virtual key codes (kVK_*) → DirectInput scan codes (DIK_*).
enum KeyboardMap {
    static let dik: [UInt16: UInt32] = [
        0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x04: 0x23, 0x05: 0x22, 0x06: 0x2C, 0x07: 0x2D, // A S D F H G Z X
        0x08: 0x2E, 0x09: 0x2F, 0x0B: 0x30, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13, 0x10: 0x15, // C V B Q W E R Y
        0x11: 0x14, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x16: 0x07, 0x17: 0x06, 0x18: 0x0D, // T 1 2 3 4 6 5 =
        0x19: 0x0A, 0x1A: 0x08, 0x1B: 0x0C, 0x1C: 0x09, 0x1D: 0x0B, 0x1E: 0x1B, 0x1F: 0x18, 0x20: 0x16, // 9 7 - 8 0 ] O U
        0x21: 0x1A, 0x22: 0x17, 0x23: 0x19, 0x24: 0x1C, 0x25: 0x26, 0x26: 0x24, 0x27: 0x28, 0x28: 0x25, // [ I P Return L J ' K
        0x29: 0x27, 0x2A: 0x2B, 0x2B: 0x33, 0x2C: 0x35, 0x2D: 0x31, 0x2E: 0x32, 0x2F: 0x34, 0x30: 0x0F, // ; \ , / N M . Tab
        0x31: 0x39, 0x32: 0x29, 0x33: 0x0E, 0x35: 0x01,                                                 // Space ` Delete Escape
        0x37: 0xDB, 0x36: 0xDC, 0x38: 0x2A, 0x3C: 0x36, 0x39: 0x3A, 0x3A: 0x38, 0x3D: 0xB8, 0x3B: 0x1D, // Cmd RCmd Shift RShift Caps Opt ROpt Ctrl
        0x3E: 0x9D,                                                                                     // RCtrl
        0x7A: 0x3B, 0x78: 0x3C, 0x63: 0x3D, 0x76: 0x3E, 0x60: 0x3F, 0x61: 0x40, 0x62: 0x41, 0x64: 0x42, // F1–F8
        0x65: 0x43, 0x6D: 0x44, 0x67: 0x57, 0x6F: 0x58,                                                 // F9–F12
        0x7B: 0xCB, 0x7C: 0xCD, 0x7D: 0xD0, 0x7E: 0xC8,                                                 // ← → ↓ ↑
        0x73: 0xC7, 0x77: 0xCF, 0x74: 0xC9, 0x79: 0xD1, 0x75: 0xD3, 0x72: 0xD2,                         // Home End PgUp PgDn Del Ins
        0x52: 0x52, 0x53: 0x4F, 0x54: 0x50, 0x55: 0x51, 0x56: 0x4B, 0x57: 0x4C, 0x58: 0x4D, 0x59: 0x47, // keypad 0–7
        0x5B: 0x48, 0x5C: 0x49, 0x41: 0x53, 0x43: 0x37, 0x45: 0x4E, 0x4E: 0x4A, 0x4B: 0xB5, 0x4C: 0x9C, // keypad 8 9 . * + - / Enter
        0x51: 0x8D, 0x47: 0x45,                                                                         // keypad = Clear
    ]

    /// DIK names for scripted presses.
    static let names: [String: UInt32] = [
        "ESCAPE": 0x01, "RETURN": 0x1C, "ENTER": 0x1C, "SPACE": 0x39, "TAB": 0x0F, "BACK": 0x0E,
        "UP": 0xC8, "DOWN": 0xD0, "LEFT": 0xCB, "RIGHT": 0xCD, "LSHIFT": 0x2A, "LCONTROL": 0x1D, "LALT": 0x38,
        "A": 0x1E, "B": 0x30, "C": 0x2E, "D": 0x20, "E": 0x12, "F": 0x21, "S": 0x1F, "W": 0x11, "X": 0x2D, "Z": 0x2C,
    ]
}

/// XINPUT_GAMEPAD button bits.
enum XInputButton {
    static let up: UInt16 = 0x0001, down: UInt16 = 0x0002, left: UInt16 = 0x0004, right: UInt16 = 0x0008
    static let start: UInt16 = 0x0010, back: UInt16 = 0x0020, leftThumb: UInt16 = 0x0040, rightThumb: UInt16 = 0x0080
    static let leftShoulder: UInt16 = 0x0100, rightShoulder: UInt16 = 0x0200
    static let a: UInt16 = 0x1000, b: UInt16 = 0x2000, x: UInt16 = 0x4000, y: UInt16 = 0x8000

    static let names: [String: UInt16] = ["A": a, "B": b, "X": x, "Y": y, "START": start, "BACK": back, "UP": up, "DOWN": down,
                                          "LEFT": left, "RIGHT": right, "LB": leftShoulder, "RB": rightShoulder]
}

enum GamePads {
    struct State: Equatable {
        var buttons: UInt16 = 0
        var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
        var thumbLX: Int16 = 0, thumbLY: Int16 = 0, thumbRX: Int16 = 0, thumbRY: Int16 = 0
    }

    nonisolated(unsafe) private static var packets = [UInt32](repeating: 0, count: 4)
    nonisolated(unsafe) private static var last = [State](repeating: State(), count: 4)
    /// Buttons held by scripted presses, on pad 0 (which then counts as connected).
    nonisolated(unsafe) static var scriptedButtons: UInt16 = 0
    nonisolated(unsafe) static var scripted = false

    static func start() {
        DualShock3.start()
        GCController.startWirelessControllerDiscovery {}
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { note in
            if let c = note.object as? GCController { coi_log_text("Input: game controller connected: \(c.vendorName ?? "unknown")") }
        }
    }

    private static func axis(_ v: Float) -> Int16 { Int16(max(-32767, min(32767, (v * 32767).rounded()))) }

    /// GameController's pads, without the PlayStation 3 controllers `DualShock3` reads itself (macOS
    /// lists those as a generic "HID" pad).
    static var gameControllers: [GCController] {
        GCController.controllers().filter { $0.extendedGamepad != nil && !($0.vendorName ?? "").contains("PLAYSTATION(R)3") }
    }

    nonisolated(unsafe) private static var loggedChanges = 0

    static func state(_ index: Int) -> State? {
        let dualShocks = DualShock3.pads
        var state = State()
        var connected = false
        if index < dualShocks.count {
            connected = true
            let b = dualShocks[index].buttons
            func set(_ byte: UInt8, _ bit: UInt8, _ xinput: UInt16) { if byte & bit != 0 { state.buttons |= xinput } }
            set(b.bytes.0, 0x01, XInputButton.back)          // Select
            set(b.bytes.0, 0x02, XInputButton.leftThumb)     // L3
            set(b.bytes.0, 0x04, XInputButton.rightThumb)    // R3
            set(b.bytes.0, 0x08, XInputButton.start)
            set(b.bytes.0, 0x10, XInputButton.up)
            set(b.bytes.0, 0x20, XInputButton.right)
            set(b.bytes.0, 0x40, XInputButton.down)
            set(b.bytes.0, 0x80, XInputButton.left)
            set(b.bytes.1, 0x04, XInputButton.leftShoulder)  // L1
            set(b.bytes.1, 0x08, XInputButton.rightShoulder) // R1
            set(b.bytes.1, 0x10, XInputButton.y)             // Triangle
            set(b.bytes.1, 0x20, XInputButton.b)             // Circle
            set(b.bytes.1, 0x40, XInputButton.a)             // Cross
            set(b.bytes.1, 0x80, XInputButton.x)             // Square
            state.leftTrigger = b.bytes.1 & 0x01 != 0 ? 255 : 0    // L2
            state.rightTrigger = b.bytes.1 & 0x02 != 0 ? 255 : 0   // R2
            func stick(_ v: UInt8) -> Int16 { Int16(max(-32767, (Int(v) - 128) * 256)) }
            state.thumbLX = stick(b.sticks.0)
            state.thumbLY = Int16(max(-32767, -Int(stick(b.sticks.1))))   // XInput: up is positive
            state.thumbRX = stick(b.sticks.2)
            state.thumbRY = Int16(max(-32767, -Int(stick(b.sticks.3))))
            if state.buttons != last[index].buttons, loggedChanges < 12 {
                loggedChanges += 1
                coi_log_text(String(format: "Input: DualShock 3 pad %d buttons now 0x%04X (XInput)", index, state.buttons))
            }
        }
        let controllers = gameControllers
        let gcIndex = index - dualShocks.count
        if gcIndex >= 0, gcIndex < controllers.count, let pad = controllers[gcIndex].extendedGamepad {
            connected = true
            func set(_ pressed: Bool, _ bit: UInt16) { if pressed { state.buttons |= bit } }
            set(pad.buttonA.isPressed, XInputButton.a)
            set(pad.buttonB.isPressed, XInputButton.b)
            set(pad.buttonX.isPressed, XInputButton.x)
            set(pad.buttonY.isPressed, XInputButton.y)
            set(pad.leftShoulder.isPressed, XInputButton.leftShoulder)
            set(pad.rightShoulder.isPressed, XInputButton.rightShoulder)
            set(pad.dpad.up.isPressed, XInputButton.up)
            set(pad.dpad.down.isPressed, XInputButton.down)
            set(pad.dpad.left.isPressed, XInputButton.left)
            set(pad.dpad.right.isPressed, XInputButton.right)
            set(pad.buttonMenu.isPressed, XInputButton.start)
            set(pad.buttonOptions?.isPressed ?? false, XInputButton.back)
            set(pad.leftThumbstickButton?.isPressed ?? false, XInputButton.leftThumb)
            set(pad.rightThumbstickButton?.isPressed ?? false, XInputButton.rightThumb)
            state.leftTrigger = UInt8(max(0, min(255, (pad.leftTrigger.value * 255).rounded())))
            state.rightTrigger = UInt8(max(0, min(255, (pad.rightTrigger.value * 255).rounded())))
            state.thumbLX = axis(pad.leftThumbstick.xAxis.value)
            state.thumbLY = axis(pad.leftThumbstick.yAxis.value)
            state.thumbRX = axis(pad.rightThumbstick.xAxis.value)
            state.thumbRY = axis(pad.rightThumbstick.yAxis.value)
        }
        if index == 0, scripted {
            connected = true
            state.buttons |= scriptedButtons
        }
        // First person: W A S D as the left stick (relative to the view), on pad 0 from the first use.
        if index == 0, FirstPerson.padConnected {
            connected = true
            if FirstPerson.stickX != 0 || FirstPerson.stickY != 0 {
                state.thumbLX = FirstPerson.stickX
                state.thumbLY = FirstPerson.stickY
            }
        }
        guard connected else { return nil }
        if state != last[index] {
            last[index] = state
            packets[index] &+= 1
        }
        return state
    }

    static func packet(_ index: Int) -> UInt32 { packets[index] }
}

private let ERROR_DEVICE_NOT_CONNECTED: UInt32 = 1167

/// DWORD XInputGetState(DWORD user, XINPUT_STATE*): {packet, buttons, triggers, four thumb axes}.
@_cdecl("n__XInputGetState")
func nXInputGetState(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let user = Int(call[0]), out = call[1]
    guard user < 4, out != 0, let s = GamePads.state(user) else { call.ret(ERROR_DEVICE_NOT_CONNECTED); return }
    Guest.w32(out, GamePads.packet(user))
    Guest.w16(out + 4, s.buttons)
    Guest.pointer(out + 6).storeBytes(of: s.leftTrigger, as: UInt8.self)
    Guest.pointer(out + 7).storeBytes(of: s.rightTrigger, as: UInt8.self)
    Guest.w16(out + 8, UInt16(bitPattern: s.thumbLX))
    Guest.w16(out + 10, UInt16(bitPattern: s.thumbLY))
    Guest.w16(out + 12, UInt16(bitPattern: s.thumbRX))
    Guest.w16(out + 14, UInt16(bitPattern: s.thumbRY))
    call.ret(0)
}

/// DWORD XInputSetState(DWORD user, XINPUT_VIBRATION* {WORD left motor, WORD right motor}): plays
/// on the controller's haptics (PadRumble).
@_cdecl("n__XInputSetState")
func nXInputSetState(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let call = GuestCall(cpu)
    let user = Int(call[0])
    guard user < 4, GamePads.state(user) != nil else { call.ret(ERROR_DEVICE_NOT_CONNECTED); return }
    if call[1] != 0 { PadRumble.set(index: user, left: Guest.r16(call[1]), right: Guest.r16(call[1] + 2)) }
    call.ret(0)
}

/// `COI_PRESS=frame:KEY[:frames],frame:PAD_A[:frames],…` presses a key (DIK name, or 0x.. scan
/// code) or a pad 0 button from that presented frame, for 8 frames unless a count is given. For
/// headless runs that must get past "Press START or ENTER", or walk Mickey somewhere.
/// `MOUSE_LEFT`, `MOUSE_RIGHT`, `MOUSE_UP` and `MOUSE_DOWN` move the mouse 8 points a frame
/// (first-person mouse look); W A S D go where the window sends them (FirstPerson.key first).
enum ScriptedInput {
    private struct Press { var frame: UInt64; var length: UInt64; var key: UInt32?; var button: UInt16; var mouse = (x: 0.0, y: 0.0) }
    private static let mouseMoves: [String: (x: Double, y: Double)] = [
        "MOUSE_LEFT": (-8, 0), "MOUSE_RIGHT": (8, 0), "MOUSE_UP": (0, -8), "MOUSE_DOWN": (0, 8),
    ]
    nonisolated(unsafe) private static var presses: [Press] = {
        guard let spec = ProcessInfo.processInfo.environment["COI_PRESS"] else { return [] }
        var result: [Press] = []
        for item in spec.split(separator: ",") {
            let parts = item.split(separator: ":")
            guard parts.count == 2 || parts.count == 3, let frame = UInt64(parts[0]) else { continue }
            let length = parts.count == 3 ? UInt64(parts[2]) ?? 8 : 8
            let name = parts[1].uppercased()
            if let move = mouseMoves[name] {
                result.append(Press(frame: frame, length: length, key: nil, button: 0, mouse: move))
            } else if name.hasPrefix("PAD_"), let bit = XInputButton.names[String(name.dropFirst(4))] {
                result.append(Press(frame: frame, length: length, key: nil, button: bit))
                GamePads.scripted = true
            } else if let dik = KeyboardMap.names[name] ?? (name.hasPrefix("0X") ? UInt32(name.dropFirst(2), radix: 16) : nil) {
                result.append(Press(frame: frame, length: length, key: dik, button: 0))
            } else {
                coi_log_text("COI_PRESS: unknown key \(name)")
            }
        }
        return result
    }()

    /// Called at every Present with the number of the frame just presented.
    static func frame(_ n: UInt64) {
        guard !presses.isEmpty else { return }
        var buttons: UInt16 = 0
        for p in presses {
            let held = n >= p.frame && n < p.frame + p.length
            if let key = p.key {
                if n == p.frame { coi_log_text("COI_PRESS: key 0x\(String(key, radix: 16)) down at frame \(n)") }
                if n == p.frame || n == p.frame + p.length, !FirstPerson.key(key, down: held) {
                    coi_input_set_key(key, held ? 1 : 0)
                }
            } else if held {
                buttons |= p.button
                FirstPerson.mouseX += p.mouse.x
                FirstPerson.mouseY += p.mouse.y
            }
        }
        GamePads.scriptedButtons = buttons
    }
}
