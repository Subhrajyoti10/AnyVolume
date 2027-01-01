import AudioToolbox
import CoreAudio
import Foundation

// MARK: Core Audio helpers

func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func read<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var a = addr, value = initial, size = UInt32(MemoryLayout<T>.size)
    let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
    return err == noErr ? value : nil
}

@discardableResult
func write<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) -> Bool {
    var a = addr, v = value
    return withUnsafePointer(to: &v) { AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) } == noErr
}

func readString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = address(sel), ref: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ref) == noErr else { return nil }
    return ref?.takeRetainedValue() as String?
}

func isSettable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
    var a = addr, settable: DarwinBoolean = false
    return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &settable) == noErr && settable.boolValue
}

let systemObject = AudioObjectID(kAudioObjectSystemObject)

struct OutputDevice: Equatable {
    let id: AudioObjectID
    let name: String
    let uid: String

    init?(_ id: AudioObjectID) {
        guard id != 0, let uid = readString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        self.id = id
        self.uid = uid
        name = readString(id, kAudioObjectPropertyName) ?? uid
    }

    var isMonitor: Bool {
        let t = read(id, address(kAudioDevicePropertyTransportType), UInt32(0))
        return t == kAudioDeviceTransportTypeDisplayPort || t == kAudioDeviceTransportTypeHDMI
    }

    static var current: OutputDevice? {
        read(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)).flatMap(OutputDevice.init)
    }

    static var all: [OutputDevice] {
        var a = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter {
            var s = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), n: UInt32 = 0
            return AudioObjectGetPropertyDataSize($0, &s, 0, nil, &n) == noErr && n > 0
        }.compactMap(OutputDevice.init).filter { !$0.uid.hasPrefix(SoftwareVolume.uidPrefix) }
    }

    func makeDefault() { write(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), id) }
}

// MARK: Ways to control volume. Levels are 0...1.

protocol VolumeControl: AnyObject {
    var label: String { get }
    func load() -> (level: Float, muted: Bool)?
    func apply(level: Float, muted: Bool)
}

/// The device has its own macOS volume control.
final class NativeVolume: VolumeControl {
    let label = "macOS volume"
    private let id: AudioObjectID
    private let volume = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private let mute = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)

    init?(_ device: OutputDevice) {
        id = device.id
        guard isSettable(id, volume) else { return nil }
    }
    func load() -> (level: Float, muted: Bool)? {
        guard let v = read(id, volume, Float32(0)) else { return nil }
        return (v, (read(id, mute, UInt32(0)) ?? 0) != 0)
    }
    func apply(level: Float, muted: Bool) {
        if isSettable(id, mute) {
            write(id, volume, level)
            write(id, mute, UInt32(muted ? 1 : 0))
        } else {
            write(id, volume, muted ? 0 : level)
        }
    }
}

/// Scales all system audio with a Core Audio process tap. Works with any output, needs macOS 14.2
/// and the "System Audio Recording" permission. Audio is only scaled in memory, never stored.
@available(macOS 14.2, *)
final class TapEngine {
    private var tap = AudioObjectID(0), aggregate = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?
    let gain = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    let stats = UnsafeMutablePointer<Int>.allocate(capacity: 3) // callbacks, tap channels, output channels

    let peaks = UnsafeMutablePointer<Float>.allocate(capacity: 2) // loudest sample in and out, for --test-software

    init?(_ device: OutputDevice, gain initial: Float, measure: Bool = false) {
        peaks.initialize(repeating: 0, count: 2)
        gain.initialize(to: initial)
        stats.initialize(repeating: 0, count: 3)
        // Leave our own output out of the tap, otherwise it would feed back.
        var pid = getpid(), me = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        guard AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me) == noErr, me != 0
        else { return nil }
        // Tap the device's own channels. The stereo mixdown is only a fallback: it comes out far too
        // quiet on outputs with many channels (12 dB on an 8-channel monitor).
        var desc = CATapDescription(excludingProcesses: [me], deviceUID: device.uid, stream: 0)
        func makeTap() -> Bool {
            desc.name = "AnyVolume"
            desc.isPrivate = true
            desc.muteBehavior = .mutedWhenTapped
            return AudioHardwareCreateProcessTap(desc, &tap) == noErr
        }
        if !makeTap() {
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
            guard makeTap() else { return nil }
        }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AnyVolume",
            kAudioAggregateDeviceUIDKey: SoftwareVolume.uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate) == noErr else { stop(); return nil }
        let gain = gain, stats = stats, peaks = peaks
        var smooth = initial
        let err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outs = UnsafeMutableAudioBufferListPointer(output)
            for o in outs { if let d = o.mData { memset(d, 0, Int(o.mDataByteSize)) } }
            // The device's own inputs come first; the tap is the last stream.
            guard let src = ins.last, let s = src.mData?.assumingMemoryBound(to: Float.self), src.mNumberChannels > 0 else { return }
            let sc = Int(src.mNumberChannels), frames = Int(src.mDataByteSize) / 4 / sc
            stats[0] += 1; stats[1] = sc
            let start = smooth, target = gain.pointee
            let step = (target - start) / Float(max(frames, 1)) // ramp over one buffer, avoids clicks
            var channel = 0
            for o in outs {
                let oc = Int(o.mNumberChannels)
                guard oc > 0, let d = o.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let n = min(frames, Int(o.mDataByteSize) / 4 / oc)
                for c in 0..<oc where channel + c < max(sc, 2) {
                    let from = min(channel + c, sc - 1)
                    for f in 0..<n {
                        let x = s[f * sc + from], y = x * (start + step * Float(f))
                        d[f * oc + c] = y
                        if measure { peaks[0] = max(peaks[0], abs(x)); peaks[1] = max(peaks[1], abs(y)) }
                    }
                }
                channel += oc
            }
            stats[2] = channel
            smooth = target
        }
        guard err == noErr, AudioDeviceStart(aggregate, proc) == noErr else { stop(); return nil }
    }

    func stop() {
        if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; aggregate = 0; tap = 0
    }
    deinit { stop(); gain.deallocate(); stats.deallocate(); peaks.deallocate() }
}

final class SoftwareVolume: VolumeControl {
    static let uidPrefix = "local.anyvolume.aggregate."
    let label = "software volume"
    private let key: String
    private var engine: AnyObject?

    init?(_ device: OutputDevice) {
        guard #available(macOS 14.2, *) else { return nil }
        key = "level." + device.uid
        guard let e = TapEngine(device, gain: 0) else { return nil }
        engine = e
        let s = load()!
        apply(level: s.level, muted: s.muted)
    }
    func load() -> (level: Float, muted: Bool)? {
        let d = UserDefaults.standard
        return ((d.object(forKey: key) as? Float) ?? 0.5, d.bool(forKey: key + ".muted"))
    }
    func apply(level: Float, muted: Bool) {
        UserDefaults.standard.set(level, forKey: key)
        UserDefaults.standard.set(muted, forKey: key + ".muted")
        if #available(macOS 14.2, *), let e = engine as? TapEngine { e.gain.pointee = muted ? 0 : level * level }
    }
}
