import AudioToolbox
import CoreAudio
import Foundation

// CoreAudio for FMOD Ex, the game's sound engine.
//
// FMOD's Mac output (FMOD::OutputCoreAudio) enumerates devices with the old AudioHardware /
// AudioDevice property calls, opens an output AudioUnit, gives it a render callback and starts it.
// That callback (OutputCoreAudio::renderProc → updateMixer → Output::mix) is FMOD's whole software
// mixer. Here FMOD sees one device, "the Mac's default output", and its audio unit is a stand-in:
// when FMOD starts it, a real default-output unit starts, and every time CoreAudio asks for samples
// the translated renderProc runs on CoreAudio's I/O thread with a guest AudioBufferList; the
// samples are then copied to the host buffers.
//
// `COI_MUTE=1` keeps the speakers silent (headless test runs) while still running FMOD's mixer
// and measuring the signal.

private let kDevice: UInt32 = 0x434F_4931       // 'COI1'
private let kStream: UInt32 = 0x434F_4932       // 'COI2'
private let kComponent: UInt32 = 0x434F_4943    // 'COIC'
private let kUnknownProperty: UInt32 = 0x7768_6F3F // 'who?'
private let kBadDevice: UInt32 = 0x2164_6576       // '!dev'

private func fourCC(_ v: UInt32) -> String {
    String(bytes: [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)], encoding: .ascii) ?? "?"
}

enum CoreAudioBridge {
    /// The real default output's sample rate, so CoreAudio does not have to resample FMOD's mix.
    static let sampleRate: Double = {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return 48000 }
        var rate = Float64(0)
        size = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return 48000 }
        return rate
    }()

    static let deviceFormat = AudioStreamBasicDescription(
        mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)

    nonisolated(unsafe) static var bufferFrames: UInt32 = 512

    static func writeFormat(_ f: AudioStreamBasicDescription, to a: UInt32) {
        withUnsafeBytes(of: f) { Guest.copy(to: a, from: $0.baseAddress!, count: 40) }
    }

    static func readFormat(_ a: UInt32) -> AudioStreamBasicDescription {
        var f = AudioStreamBasicDescription()
        withUnsafeMutableBytes(of: &f) { _ = memcpy($0.baseAddress!, Guest.pointer(a), 40) }
        return f
    }

    /// The bytes of a device property, or nil if it is not one we answer.
    static func deviceProperty(_ id: UInt32, input: Bool) -> [UInt8]? {
        func u32(_ values: [UInt32]) -> [UInt8] { values.flatMap { v in (0 ..< 4).map { UInt8((v >> (8 * $0)) & 0xFF) } } }
        func f64(_ v: Double) -> [UInt8] { withUnsafeBytes(of: v) { Array($0) } }
        switch fourCC(id) {
        case "name": return Array("Mac default output".utf8) + [0]
        case "stm#": return input ? [] : u32([kStream])
        case "slay": return input ? u32([0]) : u32([1, 2, 0, 0])   // AudioBufferList: 1 buffer, 2 channels
        case "nsrt": return f64(sampleRate)
        case "fsiz": return u32([bufferFrames])
        case "fsz#": return f64(64) + f64(4096)
        case "dch2": return u32([1, 2])
        case "srnd": return u32([(101 << 16) | 2, 0, 0])            // AudioChannelLayout: stereo
        case "lat ", "saft": return u32([0])
        case "alv?": return u32([1])
        case "goin": return u32([GuestAudioUnit.shared?.running == true ? 1 : 0])
        case "sfmt": return withUnsafeBytes(of: deviceFormat) { Array($0.prefix(40)) }
        default: return nil
        }
    }
}

/// FMOD's output unit. One exists at a time.
final class GuestAudioUnit {
    nonisolated(unsafe) static var shared: GuestAudioUnit?
    let handle: UInt32
    var format = CoreAudioBridge.deviceFormat
    var callback: UInt32 = 0
    var refCon: UInt32 = 0
    var running = false
    private var unit: AudioUnit?
    private let mute = ProcessInfo.processInfo.environment["COI_MUTE"] == "1"

    // Guest-side render arguments, allocated once (the I/O thread must not allocate).
    private let guestFlags: UInt32, guestTimeStamp: UInt32, guestList: UInt32
    private var guestBuffers: [UInt32] = []
    private static let bufferCapacity = 16384 * 8
    private let arguments = UnsafeMutablePointer<UInt32>.allocate(capacity: 6)

    // Signal statistics, logged by the game thread with the Present line.
    nonisolated(unsafe) static var callbacks = 0
    nonisolated(unsafe) static var frames = 0
    nonisolated(unsafe) static var peak: Float = 0
    /// Longest and total time inside FMOD's render callback, in host ticks.
    nonisolated(unsafe) static var longestRender: UInt64 = 0
    nonisolated(unsafe) static var totalRender: UInt64 = 0

    init() {
        handle = coi_calloc(1, 16)
        guestFlags = coi_calloc(1, 4)
        guestTimeStamp = coi_calloc(1, 64)
        guestList = coi_calloc(1, 4 + 12 * 16)
        for _ in 0 ..< 16 { guestBuffers.append(coi_calloc(1, UInt32(GuestAudioUnit.bufferCapacity))) }
        GuestAudioUnit.shared = self
    }

    func start() -> UInt32 {
        guard callback != 0 else { coi_log_text("CoreAudio: start without a render callback"); return 0 }
        if unit == nil {
            var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_DefaultOutput,
                                                        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
                                                        componentFlagsMask: 0)
            guard let component = AudioComponentFindNext(nil, &description) else { coi_log_text("CoreAudio: no default output"); return 0 }
            var created: AudioUnit?
            guard AudioComponentInstanceNew(component, &created) == noErr, let created else { return 0 }
            var f = format
            var status = AudioUnitSetProperty(created, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f,
                                              UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            var render = AURenderCallbackStruct(inputProc: { refCon, flags, timeStamp, bus, frames, ioData in
                Unmanaged<GuestAudioUnit>.fromOpaque(refCon).takeUnretainedValue().render(flags, timeStamp, bus, frames, ioData)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            status = status != noErr ? status : AudioUnitSetProperty(created, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                                     &render, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            status = status != noErr ? status : AudioUnitInitialize(created)
            guard status == noErr else {
                coi_log_text("CoreAudio: the output unit refused FMOD's format (\(status))")
                AudioComponentInstanceDispose(created)
                return UInt32(bitPattern: status)
            }
            unit = created
        }
        let status = AudioOutputUnitStart(unit!)
        running = status == noErr
        coi_log_text(String(format: "CoreAudio: output started: %.0f Hz, %u channels, %u bits, flags 0x%X%@", format.mSampleRate,
                            format.mChannelsPerFrame, format.mBitsPerChannel, format.mFormatFlags, mute ? " (muted: COI_MUTE)" : ""))
        return UInt32(bitPattern: status)
    }

    func stop() {
        if let unit { AudioOutputUnitStop(unit) }
        running = false
    }

    func dispose() {
        stop()
        if let unit { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
        unit = nil
        if GuestAudioUnit.shared === self { GuestAudioUnit.shared = nil }
    }

    /// CoreAudio's I/O thread: run FMOD's render callback on guest copies of the buffers.
    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timeStamp: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return noErr }
        if coi_current_cpu() == nil {
            let cpu = coi_new_cpu(1 << 20)
            _ = coi_register_current_thread(cpu, "CoreAudio I/O")
            coi_set_current_cpu(cpu)
        }
        guard let cpu = coi_current_cpu() else { return noErr }
        let started = mach_absolute_time()
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        let count = min(buffers.count, guestBuffers.count)
        Guest.w32(guestList, UInt32(count))
        for i in 0 ..< count {
            let size = min(buffers[i].mDataByteSize, UInt32(GuestAudioUnit.bufferCapacity))
            Guest.w32(guestList + 4 + 12 * UInt32(i), buffers[i].mNumberChannels)
            Guest.w32(guestList + 8 + 12 * UInt32(i), size)
            Guest.w32(guestList + 12 + 12 * UInt32(i), guestBuffers[i])
        }
        memcpy(Guest.pointer(guestTimeStamp), timeStamp, 64)
        Guest.w32(guestFlags, flags.pointee.rawValue)
        arguments[0] = refCon
        arguments[1] = guestFlags
        arguments[2] = guestTimeStamp
        arguments[3] = bus
        arguments[4] = frames
        arguments[5] = guestList
        let status = coi_invoke(cpu, callback, 6, arguments)
        let elapsed = mach_absolute_time() - started
        GuestAudioUnit.longestRender = max(GuestAudioUnit.longestRender, elapsed)
        GuestAudioUnit.totalRender += elapsed
        var peak = GuestAudioUnit.peak
        for i in 0 ..< count {
            guard let data = buffers[i].mData else { continue }
            let size = Int(min(buffers[i].mDataByteSize, UInt32(GuestAudioUnit.bufferCapacity)))
            memcpy(data, Guest.pointer(guestBuffers[i]), size)
            if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                let samples = data.assumingMemoryBound(to: Float.self)
                var k = 0
                while k < size / 4 { peak = max(peak, abs(samples[k])); k += 1 }
            }
            if mute { memset(data, 0, size) }
        }
        GuestAudioUnit.peak = peak
        GuestAudioUnit.callbacks += 1
        GuestAudioUnit.frames += Int(frames)
        flags.pointee = AudioUnitRenderActionFlags(rawValue: Guest.r32(guestFlags))
        return OSStatus(bitPattern: status)
    }

    /// One line about the signal and the render cost (called from the game thread at Present).
    static func logLevels() {
        guard callbacks > 0 else { return }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let micros = { (ticks: UInt64) in Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1000 }
        let budget = 1_000_000 * Double(frames) / Double(callbacks) / CoreAudioBridge.sampleRate
        coi_log_text(String(format: "CoreAudio: %d callbacks, %d frames, peak %.3f, render %.0f µs average, %.0f µs longest (budget %.0f µs)",
                            callbacks, frames, peak, micros(totalRender) / Double(callbacks), micros(longestRender), budget))
        callbacks = 0
        frames = 0
        peak = 0
        longestRender = 0
        totalRender = 0
    }
}

// MARK: - The imports FMOD calls

private func unit(_ handle: UInt32) -> GuestAudioUnit? {
    GuestAudioUnit.shared?.handle == handle ? GuestAudioUnit.shared : nil
}

/// AudioHardwareGetPropertyInfo(property, UInt32* size, Boolean* writable)
@_cdecl("coi_imp__AudioHardwareGetPropertyInfo")
func coiAudioHardwareGetPropertyInfo(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    switch fourCC(c[0]) {
    case "dev#", "dOut", "dIn ", "sOut":
        Guest.out(c[1], 4)
        if c[2] != 0 { Guest.pointer(c[2]).storeBytes(of: 0, as: UInt8.self) }
        c.ret(0)
    default:
        coi_log_text("CoreAudio: AudioHardwareGetPropertyInfo('\(fourCC(c[0]))') is not answered")
        c.ret(kUnknownProperty)
    }
}

/// AudioHardwareGetProperty(property, UInt32* size, void* data)
@_cdecl("coi_imp__AudioHardwareGetProperty")
func coiAudioHardwareGetProperty(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    let value: UInt32
    switch fourCC(c[0]) {
    case "dev#", "dOut", "sOut": value = kDevice
    case "dIn ": value = 0   // no input device
    default:
        coi_log_text("CoreAudio: AudioHardwareGetProperty('\(fourCC(c[0]))') is not answered")
        c.ret(kUnknownProperty)
        return
    }
    if c[1] != 0, Guest.r32(c[1]) >= 4, c[2] != 0 { Guest.w32(c[2], value); Guest.w32(c[1], 4) }
    c.ret(0)
}

@_cdecl("coi_imp__AudioHardwareAddPropertyListener")
func coiAudioHardwareAddPropertyListener(_ cpu: UnsafeMutablePointer<coi_cpu>?) { GuestCall(cpu).ret(0) }

@_cdecl("coi_imp__AudioHardwareRemovePropertyListener")
func coiAudioHardwareRemovePropertyListener(_ cpu: UnsafeMutablePointer<coi_cpu>?) { GuestCall(cpu).ret(0) }

/// AudioDeviceGetPropertyInfo(device, channel, isInput, property, UInt32* size, Boolean* writable)
@_cdecl("coi_imp__AudioDeviceGetPropertyInfo")
func coiAudioDeviceGetPropertyInfo(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    guard c[0] == kDevice else { c.ret(kBadDevice); return }
    if fourCC(c[3]) == "lnam" || fourCC(c[3]) == "uid " {
        Guest.out(c[4], 4)
    } else if let bytes = CoreAudioBridge.deviceProperty(c[3], input: c[2] & 0xFF != 0) {
        Guest.out(c[4], UInt32(bytes.count))
    } else {
        coi_log_text("CoreAudio: AudioDeviceGetPropertyInfo('\(fourCC(c[3]))', input \(c[2] & 0xFF)) is not answered")
        c.ret(kUnknownProperty)
        return
    }
    if c[5] != 0 { Guest.pointer(c[5]).storeBytes(of: fourCC(c[3]) == "fsiz" ? 1 : 0, as: UInt8.self) }
    c.ret(0)
}

/// AudioDeviceGetProperty(device, channel, isInput, property, UInt32* size, void* data)
@_cdecl("coi_imp__AudioDeviceGetProperty")
func coiAudioDeviceGetProperty(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    guard c[0] == kDevice else { c.ret(kBadDevice); return }
    let property = fourCC(c[3])
    if property == "lnam" || property == "uid " {
        let text = property == "lnam" ? "Mac default output" : "CastleOfIllusion.DefaultOutput"
        if c[5] != 0 { Guest.w32(c[5], text.withCString { coi_cf_string($0) }) }
        Guest.out(c[4], 4)
        c.ret(0)
        return
    }
    guard let bytes = CoreAudioBridge.deviceProperty(c[3], input: c[2] & 0xFF != 0) else {
        coi_log_text("CoreAudio: AudioDeviceGetProperty('\(property)', input \(c[2] & 0xFF)) is not answered")
        c.ret(kUnknownProperty)
        return
    }
    let size = c[4] != 0 ? min(Int(Guest.r32(c[4])), bytes.count) : 0
    if c[5] != 0, size > 0 { bytes.withUnsafeBytes { Guest.copy(to: c[5], from: $0.baseAddress!, count: size) } }
    Guest.out(c[4], UInt32(size))
    c.ret(0)
}

/// AudioDeviceSetProperty(device, when, channel, isInput, property, size, data)
@_cdecl("coi_imp__AudioDeviceSetProperty")
func coiAudioDeviceSetProperty(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    if fourCC(c[4]) == "fsiz", c[6] != 0 { CoreAudioBridge.bufferFrames = Guest.r32(c[6]) }
    coi_log_text("CoreAudio: AudioDeviceSetProperty('\(fourCC(c[4]))')")
    c.ret(0)
}

/// AudioComponentFindNext(after, const AudioComponentDescription*): one output component.
@_cdecl("coi_imp__AudioComponentFindNext")
func coiAudioComponentFindNext(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    let type = c[1] != 0 ? Guest.r32(c[1]) : 0
    c.ret(c[0] == 0 && type == kAudioUnitType_Output ? kComponent : 0)
}

/// AudioComponentInstanceNew(component, AudioComponentInstance*)
@_cdecl("coi_imp__AudioComponentInstanceNew")
func coiAudioComponentInstanceNew(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    guard c[0] == kComponent else { c.ret(UInt32(bitPattern: -1)); return }
    GuestAudioUnit.shared?.dispose()
    Guest.out(c[1], GuestAudioUnit().handle)
    c.ret(0)
}

@_cdecl("coi_imp__AudioComponentInstanceDispose")
func coiAudioComponentInstanceDispose(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    unit(c[0])?.dispose()
    c.ret(0)
}

@_cdecl("coi_imp__CloseComponent")
func coiCloseComponent(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    unit(c[0])?.dispose()
    c.ret(0)
}

/// AudioUnitSetProperty(unit, property, scope, element, const void* data, UInt32 size)
@_cdecl("coi_imp__AudioUnitSetProperty")
func coiAudioUnitSetProperty(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    guard let u = unit(c[0]) else { c.ret(UInt32(bitPattern: Int32(kAudioUnitErr_InvalidProperty))); return }
    switch c[1] {
    case kAudioUnitProperty_StreamFormat:
        if c[4] != 0, c[5] >= 40 {
            u.format = CoreAudioBridge.readFormat(c[4])
            coi_log_text(String(format: "CoreAudio: FMOD's format: %.0f Hz, %u channels, %u bits, flags 0x%X, %u bytes/frame",
                                u.format.mSampleRate, u.format.mChannelsPerFrame, u.format.mBitsPerChannel, u.format.mFormatFlags,
                                u.format.mBytesPerFrame))
        }
    case kAudioUnitProperty_SetRenderCallback:
        if c[4] != 0 { u.callback = Guest.r32(c[4]); u.refCon = Guest.r32(c[4] + 4) }
    case kAudioOutputUnitProperty_CurrentDevice, kAudioUnitProperty_MaximumFramesPerSlice, kAudioOutputUnitProperty_EnableIO,
         kAudioUnitProperty_AudioChannelLayout:
        break
    default:
        coi_log_text("CoreAudio: AudioUnitSetProperty(\(c[1]), scope \(c[2])) ignored")
    }
    c.ret(0)
}

/// AudioUnitGetProperty(unit, property, scope, element, void* data, UInt32* size)
@_cdecl("coi_imp__AudioUnitGetProperty")
func coiAudioUnitGetProperty(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    guard let u = unit(c[0]) else { c.ret(UInt32(bitPattern: Int32(kAudioUnitErr_InvalidProperty))); return }
    switch c[1] {
    case kAudioUnitProperty_StreamFormat:
        if c[4] != 0 { CoreAudioBridge.writeFormat(c[2] == kAudioUnitScope_Input ? u.format : CoreAudioBridge.deviceFormat, to: c[4]) }
        Guest.out(c[5], 40)
    case kAudioOutputUnitProperty_CurrentDevice:
        Guest.out(c[4], kDevice); Guest.out(c[5], 4)
    case kAudioUnitProperty_MaximumFramesPerSlice:
        Guest.out(c[4], 4096); Guest.out(c[5], 4)
    default:
        coi_log_text("CoreAudio: AudioUnitGetProperty(\(c[1]), scope \(c[2])) is not answered")
        c.ret(UInt32(bitPattern: Int32(kAudioUnitErr_InvalidProperty)))
        return
    }
    c.ret(0)
}

@_cdecl("coi_imp__AudioUnitInitialize")
func coiAudioUnitInitialize(_ cpu: UnsafeMutablePointer<coi_cpu>?) { GuestCall(cpu).ret(0) }

@_cdecl("coi_imp__AudioUnitUninitialize")
func coiAudioUnitUninitialize(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    unit(c[0])?.stop()
    c.ret(0)
}

@_cdecl("coi_imp__AudioOutputUnitStart")
func coiAudioOutputUnitStart(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    c.ret(unit(c[0])?.start() ?? UInt32(bitPattern: -1))
}

@_cdecl("coi_imp__AudioOutputUnitStop")
func coiAudioOutputUnitStop(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let c = GuestCall(cpu)
    unit(c[0])?.stop()
    c.ret(0)
}
