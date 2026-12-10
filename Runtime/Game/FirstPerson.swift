import Foundation

/// A first-person camera: an experiment the user asked for (2026-12-06). It is off unless switched
/// on (View ▸ First-Person Camera, or `COI_FIRST_PERSON=1` at start-up).
///
/// How the game places its camera: `CameraManager::Update` blends the active camera components,
/// applies the modifiers and the smoothing, and hands the result to
/// `oz::Camera::Set(pos, lookAt, up, fov)` on the main camera. The renderer, the culling, the
/// render-settings zones and the 3D controls use that camera. The port swaps only the arguments of
/// that one call (the one returning to 0x257956): the camera sits in Mickey's head, while the
/// manager and its smoothing run as before.
///
/// Mickey is the `oz::PlayerComponent` the game updates (+0xC8 its current state, +0xD4 → +8 the
/// entity of his mesh). That entity's world transform holds his position (row 3) and his facing
/// (row 2): on the 2.5D paths the game turns him round by mirroring the mesh (a z scale of ±1), in
/// the 3D areas it rotates it. Cutscenes (state 15), the level start (14), death (12) and respawn
/// (13) keep the original camera. His own mesh (`oz::MickeySkinnedMeshComponent`) is not drawn while
/// the camera is in his head.
///
/// **Looking and moving.** Until the mouse moves, the view turns with Mickey. Once it moves, the
/// mouse turns and tilts the view (the window locks the pointer while first person is on). W A S D
/// move relative to where you look, as the left stick of pad 0 (see `moveStick`): on a 2.5D path
/// only the part along the path moves Mickey, in the 3D areas he walks where you look. A left click
/// throws (Ctrl). The arrow keys and pads work as before; in the 3D areas the game itself makes
/// them relative to the view, because it reads the rendered camera.
///
/// **Ducking** (2026-12-07): the game ducks only on paths, when the vertical input drops below a
/// threshold (`PlayerStateIdleComponent` / `PlayerStateWalkComponent::OnUpdateState` → state 3);
/// in the 3D areas `PlayerInput3D` leaves that input at 0, so there is no ducking there. In first
/// person C ducks (the stick down, on paths), like ↓ does, and the eye sinks while Mickey ducks
/// (state 3) or slides (state 11).
enum FirstPerson {
    /// Switched on the main thread (View menu), read by the game thread once per frame.
    nonisolated(unsafe) static var enabled = ProcessInfo.processInfo.environment["COI_FIRST_PERSON"] == "1"

    // MARK: Tuning (game units; Mickey stands at about y −10.4 at the start of the Enchanted Forest,
    // the game's own camera follows about 10 units away; its fov of 50° vertical is kept)

    static let eyeHeight: Float = 1.0
    /// The eye while Mickey ducks or slides; it moves a quarter of the way each frame. Measured:
    /// `PlayerStateDuckingComponent` checks the roof from m_RoofRaycastOffset 0.63 (the top of the
    /// ducking Mickey) up m_RoofRaycastDistance 0.6 (so 1.23 standing); the standing eye is at 81 %
    /// of that, and 81 % of 0.63 is 0.51.
    static let duckEyeHeight: Float = 0.5
    static let eyeRate: Float = 0.25
    /// Looking slightly down helps to see the ground ahead when jumping.
    static let defaultPitch: Float = -8 * .pi / 180
    static let pitchLimit: Float = 70 * .pi / 180
    /// Fraction of the remaining turn taken each frame while the view follows Mickey.
    static let turnRate: Float = 0.25
    /// Mouse look: radians per point of mouse movement.
    static let radiansPerPoint: Float = 0.15 * .pi / 180

    // MARK: Input (main thread: the window; game thread: scripted presses)

    /// The mouse's movement, summed in points (deltaX right, deltaY down). The game thread takes the
    /// difference to its last reading, so no movement is lost between frames.
    nonisolated(unsafe) static var mouseX: Double = 0
    nonisolated(unsafe) static var mouseY: Double = 0
    /// W A S D and C (duck) held for first person (bits 1, 2, 4, 8, 16), by DirectInput scan code.
    nonisolated(unsafe) private static var heldKeys: UInt8 = 0
    private static let movementKeys: [UInt32: UInt8] = [0x11: 1, 0x1E: 2, 0x1F: 4, 0x20: 8, 0x2E: 16]

    /// A key from the window or a scripted press. W A S D and C pressed while the camera is in
    /// Mickey's head move him here and the game does not see them; returns true when the key was taken.
    static func key(_ dik: UInt32, down: Bool) -> Bool {
        guard let bit = movementKeys[dik] else { return false }
        if down {
            guard enabled, active else { return false }
            heldKeys |= bit
            return true
        }
        guard heldKeys & bit != 0 else { return false }
        heldKeys &= ~bit
        return true
    }

    static func releaseKeys() { heldKeys = 0 }

    // MARK: Game-thread state

    /// The `PlayerComponent` the game updated last; checked against its vtable before each use.
    nonisolated(unsafe) static var player: UInt32 = 0
    /// True while this frame's camera is in Mickey's head (his mesh is skipped, W A S D are his).
    nonisolated(unsafe) static var active = false
    /// The left stick W A S D make, for pad 0 (GamePads); pad 0 counts as connected once it was used.
    nonisolated(unsafe) static var stickX: Int16 = 0
    nonisolated(unsafe) static var stickY: Int16 = 0
    nonisolated(unsafe) static var padConnected = false

    nonisolated(unsafe) private static var yaw: Float?
    nonisolated(unsafe) private static var pitch = defaultPitch
    nonisolated(unsafe) private static var eyeOffset = eyeHeight
    nonisolated(unsafe) private static var mouseLook = false
    nonisolated(unsafe) private static var lastMouse = (x: 0.0, y: 0.0)
    nonisolated(unsafe) private static var scratch: UInt32 = 0

    /// Where `CameraManager::Update` calls `Camera::Set` (the return address).
    private static let managerCall: UInt32 = 0x257956
    /// Non-lazy pointers to the vtables (the objects point 8 bytes in).
    private static let playerVTable: UInt32 = 0x9943C0
    private static let mickeyMeshVTable: UInt32 = 0x994568
    /// `oz::Entity::GetWorldTransform() const` → `oz::Matrix*` (row-major, rows of 16 bytes).
    private static let getWorldTransform: UInt32 = 0x32A570

    static var mickeyMeshVPtr: UInt32 { Guest.r32(mickeyMeshVTable) &+ 8 }

    /// `Camera::Set(this, Vector3* pos, Vector3* lookAt, Vector3* up, float fov)`: the vectors are
    /// passed by address. Replaces them (in a buffer of the port's own) when first person applies.
    static func cameraSet(_ cpu: UnsafeMutablePointer<coi_cpu>) {
        let esp = cpu.pointee.esp
        guard Guest.r32(esp) == managerCall else { return }
        active = false
        stickX = 0
        stickY = 0

        // Mouse movement since the last frame (dropped while the camera is not in Mickey's head).
        let mouse = (x: mouseX, y: mouseY)
        let dx = Float(mouse.x - lastMouse.x), dy = Float(mouse.y - lastMouse.y)
        lastMouse = mouse

        guard enabled else { yaw = nil; mouseLook = false; return }
        guard let feet = eye(cpu) else { yaw = nil; return }

        // Ducking (3) and sliding (11) lower the eye; it follows smoothly, from the start at once.
        let ducking = feet.state == 3 || feet.state == 11
        let height = ducking ? duckEyeHeight : eyeHeight
        eyeOffset = yaw == nil ? height : eyeOffset + (height - eyeOffset) * eyeRate
        if abs(eyeOffset - height) < 1e-3 { eyeOffset = height }
        if feet.state != lastState, (ducking || lastState == 3 || lastState == 11), duckChanges < 40 {
            duckChanges += 1
            coi_log_text(ducking ? "FirstPerson: Mickey \(feet.state == 3 ? "ducks" : "slides"), eye lowered" : "FirstPerson: Mickey stands up, eye raised")
        }
        lastState = feet.state
        let eye = (x: feet.x, y: feet.y + eyeOffset, z: feet.z)

        if dx != 0 || dy != 0 { mouseLook = true }
        var current = yaw ?? feet.facing
        if yaw == nil { pitch = defaultPitch }
        if mouseLook {
            current += dx * radiansPerPoint
            pitch = max(-pitchLimit, min(pitchLimit, pitch - dy * radiansPerPoint))
        } else {
            current += wrapped(feet.facing - current) * turnRate
        }
        current = wrapped(current)
        yaw = current

        // The look direction (x right when looking along +z, y up) and the camera.
        let look = (x: sinf(current) * cosf(pitch), y: sinf(pitch), z: cosf(current) * cosf(pitch))
        if scratch == 0 { scratch = coi_malloc(36) }
        let values: [Float] = [
            eye.x, eye.y, eye.z,
            eye.x + look.x * 10, eye.y + look.y * 10, eye.z + look.z * 10,
            0, 1, 0,
        ]
        moveStick(yaw: current, onPath: feet.onPath, gamePosition: Guest.r32(esp + 8), gameLookAt: Guest.r32(esp + 12))
        for (i, v) in values.enumerated() { Guest.wf(scratch + UInt32(4 * i), v) }
        Guest.w32(esp + 8, scratch)
        Guest.w32(esp + 12, scratch + 12)
        Guest.w32(esp + 16, scratch + 24)
        active = true
        LogOnce.log("first-person-on", "FirstPerson: camera in Mickey's head")
        if feet.onPath != lastOnPath, movementChanges < 20 {
            movementChanges += 1
            lastOnPath = feet.onPath
            coi_log_text("FirstPerson: Mickey \(feet.onPath ? "follows a path (W A S D: along it)" : "moves freely (W A S D: where you look)")")
        }
    }

    nonisolated(unsafe) private static var lastOnPath: Bool?
    nonisolated(unsafe) private static var movementChanges = 0
    nonisolated(unsafe) private static var lastState: UInt32 = 0
    nonisolated(unsafe) private static var duckChanges = 0

    /// W A S D as the left stick.
    /// - **3D areas:** `PlayerInput3D::UpdateController` turns the stick by the yaw of the rendered
    ///   camera, which is the view here, so W A S D go to the stick as they are.
    /// - **Paths:** `PlayerInputBreadcumb` moves along the path, stick right being right as seen
    ///   by the game's own camera, which looks across the path. So the direction relative to the
    ///   view is taken into that camera's frame, and only its sideways part is kept: the other
    ///   axis would duck (down) or enter doors (up) there. The sideways part is scaled up, so a view
    ///   turned up to about 40° from the path still walks at full speed.
    /// - **C** pushes the stick down, which ducks on paths (the game ignores it in the 3D areas).
    private static func moveStick(yaw: Float, onPath: Bool, gamePosition: UInt32, gameLookAt: UInt32) {
        let held = heldKeys
        let forward = Float(held & 1 != 0 ? 1 : 0) - Float(held & 4 != 0 ? 1 : 0)
        let side = Float(held & 8 != 0 ? 1 : 0) - Float(held & 2 != 0 ? 1 : 0)
        let duck = held & 16 != 0
        guard forward != 0 || side != 0 || duck else { return }
        defer {
            // In the 3D areas the stick's y walks forward and back, so C does nothing there.
            if duck, onPath { stickY = -32767 }
            if !padConnected {
                padConnected = true
                coi_log_text("FirstPerson: W A S D and C drive the left stick of pad 0")
            }
        }
        guard forward != 0 || side != 0 else { return }
        guard onPath else {
            let length = (forward * forward + side * side).squareRoot()
            stickX = Int16((side / length * 32767).rounded())
            stickY = Int16((forward / length * 32767).rounded())
            return
        }
        // Right of a direction (x, z) is (z, −x).
        let fx = sinf(yaw), fz = cosf(yaw)
        var wx = fx * forward + fz * side, wz = fz * forward - fx * side
        let length = (wx * wx + wz * wz).squareRoot()
        wx /= length
        wz /= length

        var gx = Guest.rf(gameLookAt) - Guest.rf(gamePosition)
        var gz = Guest.rf(gameLookAt + 8) - Guest.rf(gamePosition + 8)
        let g = (gx * gx + gz * gz).squareRoot()
        guard g > 1e-4, g.isFinite else { return }
        gx /= g
        gz /= g
        let x = (wx * gz + wz * -gx) * 1.5
        stickX = Int16((max(-1, min(1, x)) * 32767).rounded())
    }

    private static func wrapped(_ angle: Float) -> Float {
        var a = angle
        while a > .pi { a -= 2 * .pi }
        while a < -.pi { a += 2 * .pi }
        return a
    }

    /// Mickey's feet, the yaw he faces, whether he follows a path and his state, or nil when the
    /// original camera should stay. On a path `PlayerComponent::IsBreadcrumbMovement` is true:
    /// `[player + 0xA0] + 4` is 0.
    private static func eye(_ cpu: UnsafeMutablePointer<coi_cpu>) -> (x: Float, y: Float, z: Float, facing: Float, onPath: Bool, state: UInt32)? {
        guard player != 0, Guest.r32(player) == Guest.r32(playerVTable) &+ 8 else { return nil }
        let state = Guest.r32(player + 0xC8)
        guard !(12...15).contains(state) else { return nil }
        let movement = Guest.r32(player + 0xA0)
        let onPath = movement == 0 || Guest.r32(movement + 4) == 0
        let holder = Guest.r32(player + 0xD4)
        guard holder != 0 else { return nil }
        let mesh = Guest.r32(holder + 8)
        guard mesh != 0 else { return nil }
        var argument = mesh
        let m = coi_invoke(cpu, getWorldTransform, 1, &argument)
        guard m != 0 else { return nil }

        let fx = Guest.rf(m + 32), fz = Guest.rf(m + 40)
        let x = Guest.rf(m + 48), y = Guest.rf(m + 52), z = Guest.rf(m + 56)
        guard fx.isFinite, fz.isFinite, fx * fx + fz * fz > 1e-6, x.isFinite, y.isFinite, z.isFinite else { return nil }
        return (x, y, z, atan2f(fx, fz), onPath, state)
    }
}

/// `oz::Camera::Set(Vector3, Vector3, Vector3, float)` (this, three vectors by address, the fov).
@_cdecl("coi_hook_CameraSet")
func coiHookCameraSet(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    FirstPerson.cameraSet(cpu!)
    coi_hook_CameraSet_original(cpu)
}

/// `oz::PlayerComponent::Update(float)`: remembers which component is Mickey's.
@_cdecl("coi_hook_PlayerUpdate")
func coiHookPlayerUpdate(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    FirstPerson.player = GuestCall(cpu)[0]
    coi_hook_PlayerUpdate_original(cpu)
}

/// `oz::SkinnedMeshComponent::Draw(int)`: Mickey's mesh is skipped while the camera is in his head.
@_cdecl("coi_hook_SkinnedMeshDraw")
func coiHookSkinnedMeshDraw(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    if FirstPerson.active, Guest.r32(GuestCall(cpu)[0]) == FirstPerson.mickeyMeshVPtr {
        coi_return_void(cpu)
        return
    }
    coi_hook_SkinnedMeshDraw_original(cpu)
}
