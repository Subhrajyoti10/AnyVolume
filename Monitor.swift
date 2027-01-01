import Foundation
import IOKit

/// Sets a monitor's own volume over the display cable (DDC/CI). Apple silicon only: it uses private
/// IOKit calls, looked up at run time so the app still runs where they don't exist.
final class MonitorVolume: VolumeControl {
    let label = "monitor volume"
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private static func symbol<T>(_ name: String, _: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
    }
    private static let create = symbol("IOAVServiceCreateWithService", Create.self)
    private static let readI2C = symbol("IOAVServiceReadI2C", Transfer.self)
    private static let writeI2C = symbol("IOAVServiceWriteI2C", Transfer.self)

    // Mute is volume 0: some monitors (e.g. Dell S3225QC) report a mute state that never changes.
    private static let volumeCode: UInt8 = 0x62
    private let service: CFTypeRef
    private let maximum: Int
    private let queue = DispatchQueue(label: "anyvolume.ddc")
    private let lock = NSLock()
    private var pending: (level: Float, muted: Bool)?

    init?(_ device: OutputDevice) {
        guard device.isMonitor else { return nil }
        let found = Self.services()
        let named = found.filter { $0.name == device.name }
        // Never guess between several monitors: changing the wrong one is worse than falling back.
        guard let match = named.count == 1 ? named[0] : (found.count == 1 ? found[0] : nil) else { return nil }
        service = match.service
        guard let v = Self.get(service, Self.volumeCode), v.max > 0 else { return nil }
        maximum = v.max
    }

    func load() -> (level: Float, muted: Bool)? {
        queue.sync {
            guard let v = Self.get(service, Self.volumeCode) else { return nil }
            return (min(1, Float(v.current) / Float(maximum)), v.current == 0)
        }
    }

    /// DDC is slow, so only the newest value is sent while dragging.
    func apply(level: Float, muted: Bool) {
        lock.withLock { pending = (level, muted) }
        queue.async { [self] in
            guard let p = lock.withLock({ let p = pending; pending = nil; return p }) else { return }
            let value = Int((p.level * Float(maximum)).rounded())
            let wanted = p.muted ? 0 : value
            // Monitors can silently drop a command that follows another closely, so check the last one.
            for _ in 0..<4 {
                Self.set(service, Self.volumeCode, wanted)
                if lock.withLock({ pending != nil }) { return } // a newer value is already queued
                if Self.get(service, Self.volumeCode)?.current == wanted { return }
            }
        }
    }
    func flush() { queue.sync {} }

    private static func services() -> [(name: String?, service: CFTypeRef)] {
        guard let create, readI2C != nil, writeI2C != nil else { return [] }
        var it: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault), kIOServicePlane,
                                            IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var result: [(name: String?, service: CFTypeRef)] = [], lastName: String?
        while case let entry = IOIteratorNext(it), entry != 0 {
            defer { IOObjectRelease(entry) }
            func property(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(entry, k as CFString, nil, 0)?.takeRetainedValue() }
            var raw = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(entry, &raw)
            switch String(cString: raw) {
            case "AppleCLCD2", "IOMobileFramebufferShim": // the display that owns the next AV service
                let product = (property("DisplayAttributes") as? [String: Any])?["ProductAttributes"] as? [String: Any]
                lastName = product?["ProductName"] as? String
            case "DCPAVServiceProxy" where property("Location") as? String == "External":
                if let s = create(nil, entry)?.takeRetainedValue() { result.append((lastName, s)) }
            default: break
            }
        }
        return result
    }

    private static func get(_ s: CFTypeRef, _ code: UInt8) -> (current: Int, max: Int)? {
        for _ in 0..<4 {
            var q: [UInt8] = [0x82, 0x01, code, 0]
            q[3] = q[0..<3].reduce(0x6E ^ 0x51, ^)
            guard writeI2C!(s, 0x37, 0x51, &q, 4) == 0 else { usleep(40_000); continue }
            usleep(50_000)
            var r = [UInt8](repeating: 0, count: 11)
            let ok = readI2C!(s, 0x37, 0, &r, 11) == 0
            usleep(20_000)
            // Valid reply: right feature, "supported" result code, matching checksum.
            if ok, r[2] == 0x02, r[3] == 0, r[4] == code, r[0..<10].reduce(0x50, ^) == r[10] {
                return (Int(r[8]) << 8 | Int(r[9]), Int(r[6]) << 8 | Int(r[7]))
            }
        }
        return nil
    }

    private static func set(_ s: CFTypeRef, _ code: UInt8, _ value: Int) {
        var p: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF), 0]
        p[5] = p[0..<5].reduce(0x6E ^ 0x51, ^)
        for _ in 0..<3 {
            let ok = writeI2C!(s, 0x37, 0x51, &p, 6) == 0
            usleep(50_000)
            if ok { return }
        }
    }
}
