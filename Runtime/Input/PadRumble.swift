import CoreHaptics
import Foundation
import GameController

/// XInput rumble on a game controller's haptics.
///
/// The game drives two motors through `XInputSetState`: the left one heavy and low (big hits,
/// landings), the right one light and high (buzzes). On a pad whose haptics have left and right
/// handles (Xbox, DualShock/DualSense) each motor becomes a continuous haptic on its handle, with a
/// low and a high sharpness; otherwise the stronger of the two plays on the whole pad. Intensity
/// follows the motor speed (0–65535) through a dynamic parameter, so a change costs one call.
///
/// The game sets the motors from its own threads, often every frame with the same values; only
/// changes reach CoreHaptics, on a serial queue, so engine start-up never blocks the game.
final class PadRumble {
    private struct Motor {
        let engine: CHHapticEngine
        let sharpness: Float
        var player: CHHapticAdvancedPatternPlayer?
    }

    private static let queue = DispatchQueue(label: "castleofillusion.rumble", qos: .userInitiated)
    nonisolated(unsafe) private static var pads: [ObjectIdentifier: PadRumble] = [:]
    nonisolated(unsafe) private static var lastRequest = [(UInt16, UInt16)](repeating: (0, 0), count: 4)
    nonisolated(unsafe) static var requests = 0

    private var motors: [Motor] = []
    private let split: Bool

    private init?(controller: GCController) {
        guard let haptics = controller.haptics else { return nil }
        let localities = haptics.supportedLocalities
        split = localities.contains(.leftHandle) && localities.contains(.rightHandle)
        let wanted: [(GCHapticsLocality, Float)] = split ? [(.leftHandle, 0.2), (.rightHandle, 0.8)] : [(.default, 0.5)]
        for (locality, sharpness) in wanted {
            guard let engine = haptics.createEngine(withLocality: locality) else { return nil }
            engine.isAutoShutdownEnabled = true
            motors.append(Motor(engine: engine, sharpness: sharpness, player: nil))
        }
        coi_log_text("Input: rumble on \(controller.vendorName ?? "a controller") (\(split ? "left and right handles" : "whole pad"))")
    }

    /// XInputSetState for player `index`: only changes go on to the controller.
    static func set(index: Int, left: UInt16, right: UInt16) {
        guard index < 4, lastRequest[index] != (left, right) else { return }
        lastRequest[index] = (left, right)
        requests += 1
        if requests <= 5 { coi_log_text("Input: rumble request \(requests) for pad \(index): left \(left), right \(right)") }
        let dualShocks = DualShock3.pads
        if index < dualShocks.count {
            dualShocks[index].rumble(left: left, right: right)
            return
        }
        let controllers = GamePads.gameControllers
        guard index - dualShocks.count < controllers.count else { return }
        let controller = controllers[index - dualShocks.count]
        queue.async {
            let key = ObjectIdentifier(controller)
            if pads[key] == nil { pads[key] = PadRumble(controller: controller) }
            pads[key]?.apply(left: left, right: right)
        }
    }

    /// The Controller menu's test: left motor 0.5 s, right motor 0.5 s, off. False without a pad.
    static func test() -> Bool {
        guard !DualShock3.pads.isEmpty || !GamePads.gameControllers.isEmpty else {
            coi_log_text("Input: rumble test: no game controller connected")
            return false
        }
        set(index: 0, left: 48000, right: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { set(index: 0, left: 0, right: 48000) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { set(index: 0, left: 0, right: 0) }
        return true
    }

    private func apply(left: UInt16, right: UInt16) {
        let l = Float(left) / 65535, r = Float(right) / 65535
        if split {
            update(0, l)
            update(1, r)
        } else {
            update(0, max(l, r))
        }
    }

    private func update(_ index: Int, _ intensity: Float) {
        do {
            if intensity <= 0.01 {
                try motors[index].player?.stop(atTime: CHHapticTimeImmediate)
                motors[index].player = nil
                return
            }
            if motors[index].player == nil {
                try motors[index].engine.start()
                let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: motors[index].sharpness),
                ], relativeTime: 0, duration: 30)
                let player = try motors[index].engine.makeAdvancedPlayer(with: CHHapticPattern(events: [event], parameters: []))
                player.loopEnabled = true
                try player.start(atTime: CHHapticTimeImmediate)
                motors[index].player = player
            }
            try motors[index].player?.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity,
                                                                               relativeTime: 0)], atTime: CHHapticTimeImmediate)
        } catch {
            LogOnce.log("rumble-error", "Input: rumble failed: \(error)")
            motors[index].player = nil
        }
    }
}
