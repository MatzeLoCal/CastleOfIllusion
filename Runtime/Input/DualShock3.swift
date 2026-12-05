import Foundation
import IOKit.hid
import os

/// The PlayStation 3 controller (DualShock 3 / SIXAXIS, USB 054C:0268), read through IOKit HID.
///
/// macOS lists it (GameController even shows a generic "HID" pad), but never switches it on: until
/// the host sends feature report 0xF4 {42 0C 00 00} it sends no input at all. Measured on the
/// user's controller: 0 reports before, about 105 a second after. Even then GameController would
/// only offer a generic button layout, so the port reads the controller itself:
/// - **Input report 1** (49 bytes, as received):
///   - byte 2: Select, L3, R3, Start, Up, Right, Down, Left (bits 0–7);
///   - byte 3: L2, R2, L1, R1, Triangle, Circle, Cross, Square;
///   - byte 4: PS;
///   - bytes 6–9: left X, left Y, right X, right Y (0–255, 128 centre, Y down).
/// - **Output report 1** (36 bytes with the ID):
///   - rumble at 2–5: right (light) motor duration and on/off, left (heavy) motor duration and
///     force;
///   - the LED bitmap at 10 (LED 1 = 0x02 … LED 4 = 0x10);
///   - four LED timing blocks of 5 bytes at 11.
///   It lights the player's LED (they blink until a host sets one) and runs the motors for XInput
///   rumble.
///
/// `GamePads` puts these controllers first, as pads 0…, and leaves GameController's own entry for
/// them out.
final class DualShock3 {
    static let vendorID = 0x054C, productID = 0x0268

    struct Buttons: Equatable {
        var bytes: (UInt8, UInt8, UInt8) = (0, 0, 0)
        var sticks: (UInt8, UInt8, UInt8, UInt8) = (128, 128, 128, 128)
        static func == (a: Buttons, b: Buttons) -> Bool {
            a.bytes == b.bytes && a.sticks == b.sticks
        }
    }

    let device: IOHIDDevice
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private let latest = OSAllocatedUnfairLock(initialState: Buttons())
    private let output = DispatchQueue(label: "castleofillusion.dualshock3", qos: .userInitiated)
    private var player = 0
    private var motors: (left: UInt8, right: Bool) = (0, false)
    nonisolated(unsafe) private var reports = 0

    private static let lock = NSLock()
    nonisolated(unsafe) private static var connected: [DualShock3] = []
    nonisolated(unsafe) private static var manager: IOHIDManager?

    private init(device: IOHIDDevice) {
        self.device = device
    }

    /// The controllers in connection order (any thread).
    static var pads: [DualShock3] {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    /// Watches for DualShock 3 controllers (main thread; callbacks arrive on the main run loop).
    static func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(m, { _, _, _, device in DualShock3.attach(device) }, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { _, _, _, device in DualShock3.detach(device) }, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess { coi_log_text(String(format: "Input: HID manager for DualShock 3 could not open (0x%08X)", result)) }
        manager = m
    }

    private static func attach(_ device: IOHIDDevice) {
        let pad = DualShock3(device: device)
        lock.lock()
        pad.player = connected.count
        connected.append(pad)
        lock.unlock()
        IOHIDDeviceRegisterInputReportCallback(device, pad.reportBuffer, 64, { context, _, _, _, _, report, length in
            guard let context else { return }
            Unmanaged<DualShock3>.fromOpaque(context).takeUnretainedValue().received(report, length)
        }, Unmanaged.passUnretained(pad).toOpaque())
        // Switch it on: without this request it sends nothing.
        var enable: [UInt8] = [0x42, 0x0C, 0x00, 0x00]
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0xF4, &enable, enable.count)
        coi_log_text(String(format: "Input: DualShock 3 connected as pad %d, switched on (0x%08X)", pad.player, result))
        pad.sendOutput()
    }

    private static func detach(_ device: IOHIDDevice) {
        lock.lock()
        connected.removeAll { $0.device === device }
        for (index, pad) in connected.enumerated() { pad.player = index }
        let remaining = connected
        lock.unlock()
        coi_log_text("Input: DualShock 3 disconnected, \(remaining.count) left")
        for pad in remaining { pad.sendOutput() }   // renumber the LEDs
    }

    private func received(_ report: UnsafeMutablePointer<UInt8>, _ length: Int) {
        guard length >= 10, report[0] == 0x01 else { return }
        reports += 1
        if reports == 1 { coi_log_text("Input: DualShock 3 pad \(player) sends input reports (\(length) bytes)") }
        let state = Buttons(bytes: (report[2], report[3], report[4]), sticks: (report[6], report[7], report[8], report[9]))
        latest.withLock { $0 = state }
    }

    /// The last input report (any thread).
    var buttons: Buttons { latest.withLock { $0 } }

    // MARK: Output: player LED and rumble

    /// XInputSetState's motors: left (heavy) as force, right (light) on or off, as the DualShock 3
    /// has them.
    func rumble(left: UInt16, right: UInt16) {
        let wanted = (left: UInt8(left >> 8), right: right > 0x0800)
        guard wanted != motors else { return }
        motors = wanted
        sendOutput()
    }

    private func sendOutput() {
        var r = [UInt8](repeating: 0, count: 36)
        r[0] = 0x01                                   // report ID
        r[2] = motors.right ? 0xFF : 0                // right motor: duration, on
        r[3] = motors.right ? 1 : 0
        r[4] = motors.left > 0 ? 0xFF : 0             // left motor: duration, force
        r[5] = motors.left
        r[10] = UInt8(0x02 << min(player, 3))         // LED of this player
        for led in 0 ..< 4 {                          // each LED steadily on when enabled
            let base = 11 + 5 * led
            r[base] = 0xFF; r[base + 1] = 0x27; r[base + 2] = 0x10; r[base + 3] = 0x00; r[base + 4] = 0x32
        }
        let device = self.device
        output.async {
            let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0x01, r, r.count)
            if result != kIOReturnSuccess {
                LogOnce.log("ds3-output", String(format: "Input: DualShock 3 output report failed (0x%08X)", result))
            }
        }
    }
}
