import AppKit
import CoreGraphics
import KouCore

/// Persisted shortcut & trigger preferences.
struct ShortcutPreferences: Equatable {
    var primary: ShortcutBinding
    var secondaryOptionSpace: Bool
    var triggerMode: TriggerMode

    static func load(from defaults: UserDefaults = .standard) -> ShortcutPreferences {
        let preset = defaults.string(forKey: "shortcutPreset") ?? "fnControl"
        let primary: ShortcutBinding
        switch preset {
        case "optionSpace": primary = .optionSpace
        case "rightOption": primary = .rightOption
        case "rightCommand": primary = .rightCommand
        case "custom":
            let code = UInt16(defaults.integer(forKey: "customKeyCode"))
            let mods = ModifierFlags(rawValue: UInt8(defaults.integer(forKey: "customModifiers") & 0xFF))
            primary = (mods.isEmpty && !Self.isFunctionKey(code)) ? .fnControl : .custom(keyCode: code, modifiers: mods)
        default:
            primary = .fnControl
        }
        let secondary = defaults.object(forKey: "secondaryOptionSpace") == nil
            ? true
            : defaults.bool(forKey: "secondaryOptionSpace")
        let mode = defaults.string(forKey: "triggerMode").flatMap(TriggerMode.init(rawValue:)) ?? .smart
        return ShortcutPreferences(primary: primary, secondaryOptionSpace: secondary, triggerMode: mode)
    }

    func save(to defaults: UserDefaults = .standard) {
        switch primary {
        case .fnControl:
            defaults.set("fnControl", forKey: "shortcutPreset")
        case .optionSpace:
            defaults.set("optionSpace", forKey: "shortcutPreset")
        case .rightOption:
            defaults.set("rightOption", forKey: "shortcutPreset")
        case .rightCommand:
            defaults.set("rightCommand", forKey: "shortcutPreset")
        case .custom(let keyCode, let modifiers):
            defaults.set("custom", forKey: "shortcutPreset")
            defaults.set(Int(keyCode), forKey: "customKeyCode")
            defaults.set(Int(modifiers.rawValue), forKey: "customModifiers")
        }
        defaults.set(secondaryOptionSpace, forKey: "secondaryOptionSpace")
        defaults.set(triggerMode.rawValue, forKey: "triggerMode")
    }

    var primaryKeyCaps: [String] { Self.keyCaps(for: primary) }

    var primaryDisplayString: String { primaryKeyCaps.joined(separator: " + ") }

    static func keyCaps(for binding: ShortcutBinding) -> [String] {
        switch binding {
        case .fnControl: return ["fn", "control"]
        case .optionSpace: return ["⌥", "Space"]
        case .rightOption: return [L("右 ⌥", "Right ⌥")]
        case .rightCommand: return [L("右 ⌘", "Right ⌘")]
        case .custom(let keyCode, let modifiers):
            var caps: [String] = []
            if modifiers.contains(.fn) { caps.append("fn") }
            if modifiers.contains(.control) { caps.append("⌃") }
            if modifiers.contains(.option) { caps.append("⌥") }
            if modifiers.contains(.shift) { caps.append("⇧") }
            if modifiers.contains(.command) { caps.append("⌘") }
            caps.append(keyName(for: keyCode))
            return caps
        }
    }

    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90].contains(keyCode)
    }

    static func keyName(for keyCode: UInt16) -> String {
        let map: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
            27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
            36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11",
            105: "F13", 106: "F16", 107: "F14", 109: "F10", 111: "F12", 113: "F15",
            118: "F4", 120: "F2", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return map[keyCode] ?? "Key \(keyCode)"
    }
}

final class HotkeyMonitor {
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var tap: CFMachPort?
    private var thread: Thread?
    private var stopped = false
    private var active = false
    private var isRecording = false
    private var canCancel = false
    private var suspendedForRecorder = false
    private var engine = ShortcutEngine()

    var onTrigger: (() -> Void)?
    var onReleaseStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onAvailability: ((Bool) -> Void)?

    func start() {
        guard thread == nil else { return }
        let worker = Thread { [self] in run() }
        worker.name = "Kou hotkey monitor"
        worker.qualityOfService = .userInteractive
        thread = worker
        worker.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let activeLoop = loop
        lock.unlock()
        if let activeLoop { CFRunLoopStop(activeLoop) }
    }

    func setActive(_ value: Bool) {
        lock.lock()
        active = value
        if !value { engine.resetHeldState() }
        lock.unlock()
    }

    func setSessionState(isRecording: Bool, canCancel: Bool) {
        lock.lock()
        self.isRecording = isRecording
        self.canCancel = canCancel
        lock.unlock()
    }

    func configure(_ prefs: ShortcutPreferences) {
        lock.lock()
        engine.primary = prefs.primary
        engine.secondaryOptionSpace = prefs.secondaryOptionSpace
        engine.mode = prefs.triggerMode
        engine.resetHeldState()
        lock.unlock()
    }

    func setSuspendedForRecorder(_ suspended: Bool) {
        lock.lock()
        suspendedForRecorder = suspended
        if suspended { engine.resetHeldState() }
        lock.unlock()
    }

    private func run() {
        let current = CFRunLoopGetCurrent()!
        lock.lock()
        if stopped { lock.unlock(); return }
        loop = current
        lock.unlock()
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        func createTap() -> CFMachPort? {
            CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                              options: .defaultTap, eventsOfInterest: mask,
                              callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
                if monitor.receive(type: type, event: event) { return nil }
                return Unmanaged.passUnretained(event)
            }, userInfo: context)
        }
        var source: CFRunLoopSource?
        func rebuild() {
            if let old = tap { CFMachPortInvalidate(old) }
            if let source { CFRunLoopRemoveSource(current, source, .commonModes) }
            tap = createTap()
            source = tap.flatMap { CFMachPortCreateRunLoopSource(kCFAllocatorDefault, $0, 0) }
            if let source { CFRunLoopAddSource(current, source, .commonModes) }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            forgetHeldKeys()
            publishAvailability(tap != nil)
        }
        rebuild()
        // Check tap liveness every 5s when idle; disabled taps also notify immediately via callback.
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault,
                                                    CFAbsoluteTimeGetCurrent() + 5, 5, 0, 0) { [self] _ in
            if let tap, CGEvent.tapIsEnabled(tap: tap) {
                let needsSync: Bool
                lock.lock(); needsSync = engine.hasHeldState; lock.unlock()
                if needsSync {
                    let liveFlags = Self.convertFlags(CGEventSource.flagsState(.combinedSessionState))
                    lock.lock(); engine.syncModifierState(liveFlags); lock.unlock()
                }
            } else {
                if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
                if tap == nil || !CGEvent.tapIsEnabled(tap: tap!) { rebuild() }
                else { forgetHeldKeys(); publishAvailability(true) }
            }
        }
        CFRunLoopAddTimer(current, timer, .commonModes)
        CFRunLoopRun()
        CFRunLoopTimerInvalidate(timer)
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(current, source, .commonModes) }
        lock.lock(); loop = nil; lock.unlock()
    }

    private func receive(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            forgetHeldKeys()
            return false
        }

        let kind: KeyEventKind
        switch type {
        case .flagsChanged:
            kind = .flagsChanged
        case .keyDown:
            kind = .keyDown(isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp:
            kind = .keyUp
        default:
            return false
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = Self.convertFlags(event.flags)
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        let suspended = suspendedForRecorder
        let enabled = active && !suspended
        let recording = isRecording
        let cancellable = canCancel
        let decision = suspended
            ? ShortcutDecision.pass
            : engine.receive(
                kind: kind,
                keyCode: keyCode,
                modifiers: modifiers,
                time: now,
                enabled: enabled,
                isRecording: recording,
                canCancel: cancellable
            )
        lock.unlock()

        switch decision.action {
        case .none:
            break
        case .trigger:
            DispatchQueue.main.async { [weak self] in self?.onTrigger?() }
        case .releaseStop:
            DispatchQueue.main.async { [weak self] in self?.onReleaseStop?() }
        case .cancel:
            DispatchQueue.main.async { [weak self] in self?.onCancel?() }
        }
        return decision.consume
    }

    private static func convertFlags(_ flags: CGEventFlags) -> ModifierFlags {
        var result: ModifierFlags = []
        if flags.contains(.maskSecondaryFn) { result.insert(.fn) }
        if flags.contains(.maskControl) { result.insert(.control) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskCommand) { result.insert(.command) }
        if flags.contains(.maskShift) { result.insert(.shift) }
        return result
    }

    /// A disabled tap misses key-up events, so release held shortcut state.
    private func forgetHeldKeys() {
        lock.lock()
        engine.resetHeldState()
        lock.unlock()
    }

    private func publishAvailability(_ available: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onAvailability?(available) }
    }
}
