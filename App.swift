import AppKit
import CoreAudio
import ServiceManagement

/// nil result = this output needs software volume, which the user turns on.
func automaticControl(for d: OutputDevice) -> VolumeControl? { NativeVolume(d) ?? MonitorVolume(d) }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let percent = NSTextField(labelWithString: "–")
    private let sliderRow = NSView(frame: NSRect(x: 0, y: 0, width: 270, height: 32))
    private let hud = HUD()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 150),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let nameLabel = NSTextField(labelWithString: "")
    private let bigSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let bigPercent = NSTextField(labelWithString: "–")
    private let muteBox = NSButton(checkboxWithTitle: "Mute", target: nil, action: nil)
    private let probe = DispatchQueue(label: "anyvolume.probe")
    private var device: OutputDevice?
    private var control: VolumeControl?
    private var level: Float = 0, muted = false
    private var generation = 0
    private var keyTap: CFMachPort?
    private var shortcuts: Shortcuts?

    func applicationDidFinishLaunching(_: Notification) {
        slider.target = self
        slider.action = #selector(dragged(_:))
        slider.frame = NSRect(x: 14, y: 4, width: 196, height: 24)
        slider.setAccessibilityLabel("Volume")
        percent.frame = NSRect(x: 214, y: 7, width: 46, height: 17)
        percent.alignment = .right
        sliderRow.addSubview(slider)
        sliderRow.addSubview(percent)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu

        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &a, .main) { [weak self] _, _ in self?.reconnect() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.reconnect() }
        }
        buildWindow()
        reconnect()
        startKeys()
        shortcuts = Shortcuts { [weak self] in self?.press($0) }
        // Stay out of the way when macOS starts the app at login.
        let atLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if !atLogin { showWindow() }
        if let i = CommandLine.arguments.firstIndex(of: "--debug"), i + 1 < CommandLine.arguments.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.debug(CommandLine.arguments[i + 1]) }
        }
    }

    /// Opening the app again while it runs brings the window back.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool { showWindow(); return false }

    // MARK: Window

    private func buildWindow() {
        window.title = "AnyVolume"
        window.isReleasedWhenClosed = false
        nameLabel.font = .boldSystemFont(ofSize: 14)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.frame = NSRect(x: 20, y: 110, width: 320, height: 20)
        bigSlider.frame = NSRect(x: 18, y: 72, width: 262, height: 26)
        bigSlider.target = self
        bigSlider.action = #selector(dragged(_:))
        bigSlider.setAccessibilityLabel("Volume")
        bigPercent.frame = NSRect(x: 284, y: 76, width: 56, height: 18)
        bigPercent.alignment = .right
        muteBox.frame = NSRect(x: 18, y: 24, width: 90, height: 20)
        muteBox.target = self
        muteBox.action = #selector(toggleMute)
        let more = NSButton(title: "Outputs & Options…", target: self, action: #selector(showOptions(_:)))
        more.frame = NSRect(x: 180, y: 16, width: 164, height: 32)
        let hint = NSTextField(labelWithString: "Shortcuts:  ⌃⌥⌘↑ louder   ⌃⌥⌘↓ quieter   ⌃⌥⌘M mute")
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 20, y: 52, width: 320, height: 16)
        for v in [hint, nameLabel, bigSlider, bigPercent, muteBox, more] as [NSView] { window.contentView!.addSubview(v) }
        window.center()
    }
    private func showWindow() {
        if control is NativeVolume, let s = control?.load() { (level, muted) = s; refresh() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    @objc private func showOptions(_ sender: NSButton) {
        item.menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
    }
    private func debug(_ path: String) {
        let v = window.contentView!, b = item.button?.window
        print("window visible", window.isVisible, "| icon visible", item.isVisible, "| icon frame", b?.frame ?? .zero,
              "| icon on screen", b?.occlusionState.contains(.visible) ?? false, "| accessibility", AXIsProcessTrusted())
        if let shortcuts {
            print("shortcuts that failed to register:", shortcuts.failed)
            for k in [VolumeKey.down, .up, .mute, .mute] { shortcuts.simulate(k); print("after", k, percent.stringValue) }
        }
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        fflush(stdout)
    }

    // MARK: Output handling

    private func softwareKey(_ d: OutputDevice) -> String { "software." + d.uid }

    private func reconnect(then done: (() -> Void)? = nil) {
        generation += 1
        let now = generation
        control = nil // stops software volume on the old output
        device = OutputDevice.current
        refresh()
        guard let d = device else { return }
        let software = UserDefaults.standard.bool(forKey: softwareKey(d))
        probe.async { // monitors answer slowly, and software volume may wait for a permission prompt
            let c = software ? SoftwareVolume(d) : automaticControl(for: d), s = c?.load()
            DispatchQueue.main.async {
                guard now == self.generation else { return }
                self.control = s == nil ? nil : c
                if let s { (self.level, self.muted) = s }
                self.refresh()
                done?()
            }
        }
    }

    private func change(level new: Float, muted m: Bool) {
        guard let control else { return }
        level = min(1, max(0, new))
        muted = m
        control.apply(level: level, muted: muted)
        refresh()
    }

    private func refresh() {
        slider.isEnabled = control != nil
        slider.floatValue = muted ? 0 : level
        percent.stringValue = control == nil ? "–" : muted ? "Muted" : "\(Int((level * 100).rounded()))%"
        nameLabel.stringValue = device?.name ?? "No sound output"
        bigSlider.isEnabled = control != nil
        bigSlider.floatValue = slider.floatValue
        bigPercent.stringValue = percent.stringValue
        muteBox.isEnabled = control != nil
        muteBox.state = muted ? .on : .off
        let name = control == nil || muted || level == 0 ? "speaker.slash.fill"
            : level < 0.34 ? "speaker.wave.1.fill" : level < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "AnyVolume")
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        startKeys() // picks up the permission once granted
        if control is NativeVolume, let s = control?.load() { (level, muted) = s } // may have changed elsewhere
        refresh()
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false) -> NSMenuItem {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = self
            i.isEnabled = action != nil
            i.state = on ? .on : .off
            return i
        }
        let how = control?.label ?? "no volume control found"
        _ = add(device.map { "\($0.name) – \(how)" } ?? "No sound output", nil)
        let row = NSMenuItem()
        row.view = sliderRow
        menu.addItem(row)
        if control != nil { _ = add("Mute", #selector(toggleMute), on: muted) }
        if let device, !(control is NativeVolume), #available(macOS 14.2, *) {
            _ = add("Use Software Volume", #selector(toggleSoftware), on: UserDefaults.standard.bool(forKey: softwareKey(device)))
        }
        menu.addItem(.separator())
        _ = add("Output", nil)
        for d in OutputDevice.all { add(d.name, #selector(pick), on: d == device).representedObject = d.uid }
        menu.addItem(.separator())
        if keyTap == nil { _ = add("Turn On Volume Keys…", #selector(askForKeys)) }
        _ = add("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        _ = add("Quit AnyVolume", #selector(quit))
    }

    @objc private func dragged(_ sender: NSSlider) { change(level: sender.floatValue, muted: false) }
    @objc private func toggleMute() { change(level: level, muted: !muted) }
    @objc private func quit() { control = nil; NSApp.terminate(nil) }
    @objc private func pick(_ sender: NSMenuItem) {
        OutputDevice.all.first { $0.uid == sender.representedObject as? String }?.makeDefault()
    }
    @objc private func toggleSoftware() {
        guard let device else { return }
        let key = softwareKey(device), turnOn = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(turnOn, forKey: key)
        reconnect { [self] in
            guard turnOn else { return }
            if control != nil {
                alert("Software volume is on", "If macOS asks, allow audio recording. AnyVolume only adjusts the sound and never saves it. If you hear nothing, that permission is missing: turn software volume off to get your sound back.")
                return
            }
            UserDefaults.standard.set(false, forKey: key)
            reconnect()
            alert("Software volume couldn't start", "Allow AnyVolume in System Settings → Privacy & Security → Screen & System Audio Recording, then try again.")
        }
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { alert("Couldn't change Open at Login", error.localizedDescription) }
    }
    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: Volume keys (needs Accessibility)

    @objc private func askForKeys() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            self?.startKeys()
            if self?.keyTap != nil { t.invalidate() }
        }
    }

    private func startKeys() {
        guard keyTap == nil, AXIsProcessTrusted() else { return }
        let systemDefined: UInt64 = 1 << 14
        keyTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                   eventsOfInterest: systemDefined, callback: { _, type, event, info in
            let app = Unmanaged<AppDelegate>.fromOpaque(info!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = app.keyTap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            return app.handleKey(event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let keyTap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, keyTap, 0), .commonModes) }
    }

    /// True when the key was handled here. macOS keeps the keys for outputs it can control itself.
    private func handleKey(_ cg: CGEvent) -> Bool {
        guard cg.type.rawValue == 14, let control, !(control is NativeVolume),
              let e = NSEvent(cgEvent: cg), e.subtype.rawValue == 8 else { return false }
        let key = (e.data1 >> 16) & 0xFFFF, down = (e.data1 >> 8) & 0xFF == 0x0A, isRepeat = e.data1 & 1 == 1
        guard key == 0 || key == 1 || key == 7 else { return false } // up, down, mute
        guard down else { return true }
        if key != 7 || !isRepeat { press(key == 0 ? .up : key == 1 ? .down : .mute) }
        return true
    }

    /// One press of a volume key or shortcut.
    private func press(_ key: VolumeKey) {
        if control is NativeVolume, let s = control?.load() { (level, muted) = s } // may have changed elsewhere
        let step: Float = 1 / 16
        switch key {
        case .up: change(level: level + step, muted: false)
        case .down: change(level: level - step, muted: muted)
        case .mute: change(level: level, muted: !muted)
        }
        hud.show(muted ? 0 : level, control == nil ? "N/A" : percent.stringValue)
    }
}

/// Small on-screen volume display for the keys.
final class HUD {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 48),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let bar = NSLevelIndicator(frame: NSRect(x: 16, y: 16, width: 150, height: 16))
    private let text = NSTextField(labelWithString: "")
    private var hide: DispatchWorkItem?

    init() {
        let back = NSVisualEffectView(frame: panel.contentLayoutRect)
        back.material = .hudWindow
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 14
        bar.levelIndicatorStyle = .continuousCapacity
        bar.maxValue = 1
        bar.fillColor = .controlAccentColor
        text.frame = NSRect(x: 172, y: 15, width: 54, height: 18)
        text.alignment = .right
        back.addSubview(bar)
        back.addSubview(text)
        panel.contentView = back
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    func show(_ level: Float, _ label: String) {
        bar.floatValue = level
        text.stringValue = label
        if let f = NSScreen.main?.visibleFrame { panel.setFrameOrigin(NSPoint(x: f.midX - 120, y: f.maxY - 64)) }
        panel.orderFrontRegardless()
        hide?.cancel()
        let w = DispatchWorkItem { [panel] in panel.orderOut(nil) }
        hide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }
}

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if ["--status", "--set", "--test-software"].contains(where: args.contains) { return commandLine(args) }
        let app = NSApplication.shared, delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// AnyVolume --status            show each output and how it can be controlled
    /// AnyVolume --set 30 [--mute]   set the current output, or add --device "name"
    /// AnyVolume --test-software     measure software volume at 100, 50 and 0% (play something meanwhile)
    private static func commandLine(_ args: [String]) {
        let named = args.firstIndex(of: "--device").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let target = named == nil ? OutputDevice.current : OutputDevice.all.first { $0.name == named }
        if args.contains("--test-software") {
            guard #available(macOS 14.2, *), let d = target, let e = TapEngine(d, gain: 1, measure: true)
            else { print("Software volume can't start."); exit(1) }
            print("ready"); fflush(stdout)
            sleep(1)
            for level: Float in [1, 0.5, 0] {
                e.gain.pointee = level * level
                usleep(300_000)
                e.peaks[0] = 0; e.peaks[1] = 0
                sleep(1)
                print("level \(Int(level * 100))% | sound in", e.peaks[0], "| sound out", e.peaks[1])
            }
            print(d.name, "| callbacks", e.stats[0], "| tap channels", e.stats[1], "| output channels", e.stats[2])
            e.stop()
            return
        }
        if let i = args.firstIndex(of: "--set") {
            guard i + 1 < args.count, let n = Float(args[i + 1]), (0...100).contains(n), let d = target,
                  let c = automaticControl(for: d) else { print("Can't set the volume of this output."); exit(1) }
            c.apply(level: n / 100, muted: args.contains("--mute"))
            (c as? MonitorVolume)?.flush()
        }
        for d in OutputDevice.all {
            let c = automaticControl(for: d), s = c?.load()
            print(d == OutputDevice.current ? "*" : " ", d.name, "|", c?.label ?? "needs software volume", "|",
                  s.map { "\(Int(($0.level * 100).rounded()))%\($0.muted ? " muted" : "")" } ?? "-")
        }
    }
}
