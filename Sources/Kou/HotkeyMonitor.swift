import AppKit
import Carbon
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

@MainActor final class HotkeyMonitor {
    private static let hotKeySignature: OSType = 0x4B4F5548 // 'KOUH'

    private struct RegisteredHotKey {
        let spec: HotKeySlotSpec
        let ref: EventHotKeyRef
    }

    private var started = false
    private var active = false
    private var isRecording = false
    private var canCancel = false
    private var suspendedForRecorder = false
    private var engine = ShortcutEngine()

    private var carbonHandler: EventHandlerRef?
    private var hotKeys: [HotKeySlotID: RegisteredHotKey] = [:]
    private var pressedHotKeys: [HotKeySlotID: HotKeySlotSpec] = [:]
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var reconcileTimer: Timer?
    private var soloDownStartTime: Double?
    private var lastPublishedAvailability: Bool?
    private var lastPublishedWarning: String?

    var onTrigger: (() -> Void)?
    var onReleaseStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onAvailability: ((Bool) -> Void)?
    var onRegistrationWarning: ((String?) -> Void)?

    func start() {
        guard !started else { return }
        started = true
        installCarbonHandler()
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlagsChanged(event) }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlagsChanged(event) }
            return event
        }
        syncHotKeys()
        publishStatus()
    }

    func stop() {
        guard started else { return }
        started = false
        stopReconcileTimer()
        unregisterAllHotKeys()
        if let handler = carbonHandler {
            RemoveEventHandler(handler)
            carbonHandler = nil
        }
        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = localFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            localFlagsMonitor = nil
        }
        resetHeldState()
        lastPublishedAvailability = nil
        lastPublishedWarning = nil
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        if !value { resetHeldState() }
        syncHotKeys()
        publishStatus()
    }

    func setSessionState(isRecording: Bool, canCancel: Bool) {
        let cancelChanged = self.canCancel != canCancel
        self.isRecording = isRecording
        self.canCancel = canCancel
        if cancelChanged {
            syncHotKeys()
            publishStatus()
        }
    }

    func configure(_ prefs: ShortcutPreferences) {
        engine.primary = prefs.primary
        engine.secondaryOptionSpace = prefs.secondaryOptionSpace
        engine.mode = prefs.triggerMode
        resetHeldState()
        syncHotKeys()
        publishStatus()
    }

    func setSuspendedForRecorder(_ suspended: Bool) {
        guard suspendedForRecorder != suspended else { return }
        suspendedForRecorder = suspended
        if suspended { resetHeldState() }
        syncHotKeys()
        publishStatus()
    }

    private func installCarbonHandler() {
        guard carbonHandler == nil else { return }
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let context = Unmanaged.passUnretained(self).toOpaque()
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr,
                      hotKeyID.signature == HotkeyMonitor.hotKeySignature,
                      let slot = HotKeySlotID(rawValue: hotKeyID.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                let kind = GetEventKind(eventRef)
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    if kind == UInt32(kEventHotKeyPressed) {
                        monitor.handleHotKeyPressed(slot: slot)
                    } else if kind == UInt32(kEventHotKeyReleased) {
                        monitor.handleHotKeyReleased(slot: slot)
                    }
                }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            context,
            &ref
        )
        if status == noErr {
            carbonHandler = ref
        }
    }

    private func desiredHotKeys() -> [HotKeySlotID: HotKeySlotSpec] {
        HotKeyPlanner.desiredSlots(
            started: started,
            active: active,
            suspendedForRecorder: suspendedForRecorder,
            handlerInstalled: carbonHandler != nil,
            primary: engine.primary,
            secondaryOptionSpace: engine.secondaryOptionSpace,
            canCancel: canCancel
        )
    }

    private func syncHotKeys() {
        let desired = desiredHotKeys()
        for (slot, existing) in hotKeys where desired[slot] != existing.spec {
            UnregisterEventHotKey(existing.ref)
            hotKeys.removeValue(forKey: slot)
        }
        for (slot, spec) in desired where hotKeys[slot]?.spec != spec {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: slot.rawValue)
            let status = RegisterEventHotKey(
                UInt32(spec.keyCode),
                Self.carbonModifiers(for: spec.modifiers),
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeys[slot] = RegisteredHotKey(spec: spec, ref: ref)
            }
        }
    }

    private func unregisterAllHotKeys() {
        for (_, existing) in hotKeys {
            UnregisterEventHotKey(existing.ref)
        }
        hotKeys.removeAll()
        pressedHotKeys.removeAll()
    }

    private func handleHotKeyPressed(slot: HotKeySlotID) {
        guard started, !suspendedForRecorder, let entry = hotKeys[slot] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let spec = entry.spec
        if slot != .escape {
            pressedHotKeys[slot] = spec
        }
        let decision = engine.receive(
            kind: .keyDown(isAutorepeat: false),
            keyCode: spec.keyCode,
            modifiers: spec.modifiers,
            time: now,
            enabled: active,
            isRecording: isRecording,
            canCancel: canCancel
        )
        if !engine.isTrackingSoloModifier {
            soloDownStartTime = nil
        }
        updateReconcileTimer()
        dispatch(decision.action)
    }

    private func handleHotKeyReleased(slot: HotKeySlotID) {
        guard slot != .escape else { return }
        guard let spec = pressedHotKeys.removeValue(forKey: slot) ?? hotKeys[slot]?.spec else { return }
        guard started, !suspendedForRecorder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let decision = engine.receive(
            kind: .keyUp,
            keyCode: spec.keyCode,
            modifiers: spec.modifiers,
            time: now,
            enabled: active,
            isRecording: isRecording,
            canCancel: canCancel
        )
        updateReconcileTimer()
        dispatch(decision.action)
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard started, !suspendedForRecorder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let modifiers = Self.convertNSEventFlags(event.modifierFlags)
        let wasTrackingSolo = engine.isTrackingSoloModifier

        if wasTrackingSolo, let start = soloDownStartTime {
            let elapsed = max(0, now - start)
            let sinceKeyDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            if ShortcutEngine.didKeyDownInterfere(sinceLastKeyDown: sinceKeyDown, holdElapsed: elapsed) {
                engine.markSoloModifierDirty()
            }
        }

        let decision = engine.receive(
            kind: .flagsChanged,
            keyCode: event.keyCode,
            modifiers: modifiers,
            time: now,
            enabled: active,
            isRecording: isRecording,
            canCancel: canCancel
        )

        if !wasTrackingSolo && engine.isTrackingSoloModifier {
            let eventTime = event.timestamp
            soloDownStartTime = (eventTime > 0 && eventTime <= now) ? eventTime : now
        } else if !engine.isTrackingSoloModifier {
            soloDownStartTime = nil
        }

        updateReconcileTimer()
        dispatch(decision.action)
    }

    private func dispatch(_ action: ShortcutAction) {
        guard started, active, !suspendedForRecorder else { return }
        switch action {
        case .none:
            break
        case .trigger:
            onTrigger?()
        case .releaseStop:
            onReleaseStop?()
        case .cancel:
            onCancel?()
        }
    }

    private func updateReconcileTimer() {
        if engine.hasHeldState || !pressedHotKeys.isEmpty {
            guard reconcileTimer == nil else { return }
            reconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let liveFlags = Self.convertCGFlags(CGEventSource.flagsState(.combinedSessionState))
                    self.engine.syncHardwareState(modifiers: liveFlags) { code in
                        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
                    }
                    self.pressedHotKeys = self.pressedHotKeys.filter { _, spec in
                        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(spec.keyCode))
                    }
                    if !self.engine.isTrackingSoloModifier {
                        self.soloDownStartTime = nil
                    }
                    if !self.engine.hasHeldState && self.pressedHotKeys.isEmpty {
                        self.stopReconcileTimer()
                    }
                }
            }
        } else {
            stopReconcileTimer()
        }
    }

    private func stopReconcileTimer() {
        reconcileTimer?.invalidate()
        reconcileTimer = nil
    }

    private func resetHeldState() {
        engine.resetHeldState()
        pressedHotKeys.removeAll()
        soloDownStartTime = nil
        stopReconcileTimer()
    }

    private func publishStatus() {
        let desired = desiredHotKeys()
        let result = HotKeyPlanner.evaluateAvailability(
            started: started,
            active: active,
            suspendedForRecorder: suspendedForRecorder,
            handlerInstalled: carbonHandler != nil,
            hasGlobalFlagsMonitor: globalFlagsMonitor != nil,
            primary: engine.primary,
            desired: desired,
            registered: Set(hotKeys.keys)
        )
        let warning: String?
        if !started || !active || suspendedForRecorder {
            warning = nil
        } else if !result.primaryAvailable {
            warning = L("当前快捷键无法注册，可能与其他应用或系统限制冲突，请更换快捷键。",
                        "Couldn’t register this shortcut. It may conflict with another app or macOS restriction—choose another shortcut.")
        } else if result.failedSlots.contains(.secondary) {
            warning = L("备用快捷键 ⌥ Space 无法注册，可能已被其他应用独占。",
                        "Couldn’t register ⌥ Space—another app may hold it exclusively.")
        } else if result.failedSlots.contains(.escape) {
            warning = L("Esc 取消键无法注册，可能已被其他应用独占。",
                        "Couldn’t register Esc to cancel—another app may hold it exclusively.")
        } else {
            warning = nil
        }
        if lastPublishedAvailability != result.primaryAvailable {
            lastPublishedAvailability = result.primaryAvailable
            onAvailability?(result.primaryAvailable)
        }
        if lastPublishedWarning != warning {
            lastPublishedWarning = warning
            onRegistrationWarning?(warning)
        }
    }

    private static func carbonModifiers(for flags: ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }

    private static func convertNSEventFlags(_ flags: NSEvent.ModifierFlags) -> ModifierFlags {
        var result: ModifierFlags = []
        if flags.contains(.function) { result.insert(.fn) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }

    private static func convertCGFlags(_ flags: CGEventFlags) -> ModifierFlags {
        var result: ModifierFlags = []
        if flags.contains(.maskSecondaryFn) { result.insert(.fn) }
        if flags.contains(.maskControl) { result.insert(.control) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskCommand) { result.insert(.command) }
        if flags.contains(.maskShift) { result.insert(.shift) }
        return result
    }
}
