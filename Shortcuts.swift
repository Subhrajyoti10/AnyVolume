import Carbon.HIToolbox
import Foundation

enum VolumeKey: UInt32 { case up = 1, down, mute }

/// System-wide shortcuts: Control-Option-Command with Up, Down or M. These need no permission.
final class Shortcuts {
    private let action: (VolumeKey) -> Void
    private var refs: [EventHotKeyRef?] = []
    private var repeater: Timer?
    private(set) var failed = 0

    init(action: @escaping (VolumeKey) -> Void) {
        self.action = action
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, info in
            var id = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  let key = VolumeKey(rawValue: id.id) else { return OSStatus(eventNotHandledErr) }
            Unmanaged<Shortcuts>.fromOpaque(info!).takeUnretainedValue().handle(key, down: GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (code, key) in [(kVK_UpArrow, VolumeKey.up), (kVK_DownArrow, .down), (kVK_ANSI_M, .mute)] {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey | cmdKey), Self.id(key),
                                   GetApplicationEventTarget(), 0, &ref) != noErr { failed += 1 }
            refs.append(ref)
        }
    }

    private static func id(_ key: VolumeKey) -> EventHotKeyID { EventHotKeyID(signature: 0x416E_7956, id: key.rawValue) }

    /// Shortcuts don't repeat by themselves, so keep going while the key is held.
    private func handle(_ key: VolumeKey, down: Bool) {
        repeater?.invalidate()
        repeater = nil
        guard down else { return }
        action(key)
        guard key != .mute else { return }
        let t = Timer(fire: Date().addingTimeInterval(0.4), interval: 0.1, repeats: true) { [weak self] _ in self?.action(key) }
        RunLoop.main.add(t, forMode: .common)
        repeater = t
    }

    /// Sends the same event macOS sends for the shortcut (used by --debug).
    func simulate(_ key: VolumeKey) {
        for kind in [kEventHotKeyPressed, kEventHotKeyReleased] {
            var event: EventRef?, id = Self.id(key)
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0, 0, &event)
            SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id)
            SendEventToEventTarget(event, GetApplicationEventTarget())
            ReleaseEvent(event)
        }
    }
}
