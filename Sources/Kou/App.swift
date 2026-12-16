import AppKit
import AVFoundation
import Combine
import KouCore
import ServiceManagement
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    let runtime: RuntimeManager
    let capture: CaptureController
    let island: IslandController
    let hotkey = HotkeyMonitor()
    let audioDevices = AudioDeviceMonitor()

    @Published var autoPasteTrust: AutoPasteTrust = ClipboardPaster.trustLevel()
    var accessibility: Bool { autoPasteTrust != .none }
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var hotkeyAvailable = false
    @Published var hotkeyWarning: String?
    @Published var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var loginMessage = ""
    @Published var showMenu = UserDefaults.standard.bool(forKey: "showMenu")
    @Published var profile = RuntimeManager.recommendedProfile
    @Published var shortcutPrefs: ShortcutPreferences {
        didSet {
            guard shortcutPrefs != oldValue else { return }
            shortcutPrefs.save()
            hotkey.configure(shortcutPrefs)
        }
    }
    @Published var soundFeedback: Bool {
        didSet {
            guard soundFeedback != oldValue else { return }
            UserDefaults.standard.set(soundFeedback, forKey: "soundFeedback")
            if soundFeedback { SoundCuePlayer.shared.play(.start, force: true) }
        }
    }
    @Published var isRecordingShortcut = false {
        didSet { hotkey.setSuspendedForRecorder(isRecordingShortcut) }
    }
    @Published var termsText = "" {
        didSet {
            if termsText != oldValue {
                termsMessage = ""
                scheduleTermsAutosave()
            }
        }
    }
    @Published var savedTerms = ""
    @Published var termsMessage = ""
    @Published var terminating = false

    var isWindowOpen = false {
        didSet {
            if isWindowOpen != oldValue { schedulePermissionPoll(delay: isWindowOpen ? 0.25 : 5.0) }
        }
    }

    private var resumeAfterInstall = false
    private var permissionWork: DispatchWorkItem?
    private var termsAutosaveWork: DispatchWorkItem?
    var menuChanged: (() -> Void)?

    init(paths: KouPaths) {
        runtime = RuntimeManager(paths: paths)
        island = IslandController()
        capture = CaptureController(runtime: runtime, island: island)
        shortcutPrefs = ShortcutPreferences.load()
        soundFeedback = UserDefaults.standard.bool(forKey: "soundFeedback")
        let initialTerms = (try? String(contentsOf: paths.terms, encoding: .utf8)) ?? ""
        termsText = initialTerms
        savedTerms = initialTerms

        island.onDoneCue = { SoundCuePlayer.shared.play(.done) }
        hotkey.configure(shortcutPrefs)
        hotkey.onTrigger = { [weak self] in self?.capture.toggle() }
        hotkey.onReleaseStop = { [weak self] in self?.capture.releaseStop() }
        hotkey.onCancel = { [weak self] in self?.capture.cancelActive() }
        hotkey.onAvailability = { [weak self] available in self?.hotkeyAvailable = available }
        hotkey.onRegistrationWarning = { [weak self] warning in self?.hotkeyWarning = warning }
        capture.onEnabledChanged = { [weak self] active in self?.hotkey.setActive(active) }
        capture.onSessionStateChanged = { [weak self] isRec, canCancel in
            self?.hotkey.setSessionState(isRecording: isRec, canCancel: canCancel)
        }
    }

    func start() {
        runtime.paths.sweepRecordings()
        runtime.load()
        profile = runtime.config?.profile ?? RuntimeManager.recommendedProfile
        hotkey.start()
        schedulePermissionPoll(delay: 0.5)
    }

    private func schedulePermissionPoll(delay: TimeInterval) {
        permissionWork?.cancel()
        guard !terminating else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.terminating else { return }
            self.refreshPermissionsAndState()
            let nextDelay: TimeInterval = (self.isWindowOpen || self.needsSetup || self.resumeAfterInstall || !self.runtime.ready) ? 0.5 : 5.0
            self.schedulePermissionPoll(delay: nextDelay)
        }
        permissionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func refreshPermissionsAndState() {
        // Publish only real changes: every publish makes open settings panes lay out again.
        let autoPasteTrust = ClipboardPaster.trustLevel()
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let loginEnabled = SMAppService.mainApp.status == .enabled
        if self.autoPasteTrust != autoPasteTrust { self.autoPasteTrust = autoPasteTrust }
        if self.microphone != microphone { self.microphone = microphone }
        if self.loginEnabled != loginEnabled { self.loginEnabled = loginEnabled }
        if self.capture.enabled && !self.microphone { self.capture.setEnabled(false) }
        if self.resumeAfterInstall, !self.runtime.installing, self.runtime.ready {
            self.resumeAfterInstall = false
            UserDefaults.standard.set(true, forKey: "enabled")
        }
        if UserDefaults.standard.bool(forKey: "enabled"), !self.capture.enabled, self.runtime.ready,
           self.microphone {
            self.capture.setEnabled(true)
        }
    }

    var needsSetup: Bool { runtime.config == nil || !microphone }

    func requestMicrophone() {
        NSApp.activate(ignoringOtherApps: true)
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async { self?.microphone = granted }
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied { openPrivacy("Privacy_Microphone") }
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        autoPasteTrust = ClipboardPaster.trustLevel()
        if autoPasteTrust != .allApps { openPrivacy("Privacy_Accessibility") }
    }

    func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(url) }
    }

    /// Downloads the selected model. Dictation pauses during the download and
    /// resumes once the new model passes its health check.
    func installModel() {
        resumeAfterInstall = capture.enabled || UserDefaults.standard.bool(forKey: "enabled")
        capture.setEnabled(false)
        runtime.install(profile: profile)
    }

    /// Stops a download and goes back to the installed model, if there is one.
    func cancelInstall() {
        runtime.shutdown()
        runtime.load()
        if let installed = runtime.config?.profile { profile = installed }
    }

    func setLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            loginMessage = SMAppService.mainApp.status == .requiresApproval ? L("请在“系统设置” > “通用” > “登录项”中允许 Kou。", "Allow Kou in System Settings > General > Login Items.") : ""
        } catch { loginMessage = error.localizedDescription; loginEnabled = SMAppService.mainApp.status == .enabled }
    }

    /// "system", or the language Kou uses instead of the system language.
    /// Stored as the app's AppleLanguages, the same key that the per-app language
    /// setting in System Settings writes.
    var language: String {
        let domain = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")
        return (domain?["AppleLanguages"] as? [String])?.first ?? "system"
    }

    func setLanguage(_ value: String) {
        guard value != language else { return }
        flushTermsIfNeeded()
        if value == "system" { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
        else { UserDefaults.standard.set([value], forKey: "AppleLanguages") }
        UserDefaults.standard.set(true, forKey: "openSettingsAtLaunch")
        // Reopen after this process has exited, so the new instance is not
        // mistaken for a second copy of Kou.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; open \"$0\"", Bundle.main.bundlePath]
        try? relaunch.run()
        NSApp.terminate(nil)
    }

    func setMenu(_ value: Bool) { showMenu = value; UserDefaults.standard.set(value, forKey: "showMenu"); menuChanged?() }

    // MARK: - Vocabulary

    var termsDocument: TermsDocument { TermsDocument(rawText: termsText) }
    var termsDirty: Bool { termsText != savedTerms }
    var termCount: Int { termsDocument.count }

    enum AddTermOutcome {
        case added(String)
        case duplicate(String)
        case empty
    }

    @discardableResult
    func addTerm(_ raw: String) -> AddTermOutcome {
        let doc = TermsDocument(rawText: termsText)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if doc.contains(trimmed) {
            termsMessage = L("「\(trimmed)」已在词表中", "“\(trimmed)” is already in your vocabulary")
            return .duplicate(trimmed)
        }
        let (updated, added) = doc.adding(trimmed)
        guard let added else { return .empty }
        termsText = updated.rawText
        saveTerms(feedback: L("已添加「\(added)」", "Added “\(added)”"))
        return .added(added)
    }

    func removeTerm(_ term: String) {
        let (updated, removed) = TermsDocument(rawText: termsText).removing(term)
        guard removed else { return }
        termsText = updated.rawText
        saveTerms(feedback: L("已移除「\(term)」", "Removed “\(term)”"))
    }

    private func scheduleTermsAutosave() {
        termsAutosaveWork?.cancel()
        guard termsDirty else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.saveTerms(feedback: L("已自动保存", "Saved automatically"))
        }
        termsAutosaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    func reloadTermsIfClean() {
        guard !termsDirty else { return }
        let disk = (try? String(contentsOf: runtime.paths.terms, encoding: .utf8)) ?? ""
        if disk != termsText {
            savedTerms = disk
            termsText = disk
            termsMessage = ""
        }
    }

    func flushTermsIfNeeded() {
        termsAutosaveWork?.cancel()
        termsAutosaveWork = nil
        if termsDirty { saveTerms(feedback: L("已保存", "Saved")) }
    }

    func saveTerms(feedback: String? = nil) {
        termsAutosaveWork?.cancel()
        termsAutosaveWork = nil
        do {
            try Data(termsText.utf8).write(to: runtime.paths.terms, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runtime.paths.terms.path)
            try? FileManager.default.removeItem(at: runtime.paths.cache.appendingPathComponent("terms.cache"))
            savedTerms = termsText
            termsMessage = feedback ?? L("已保存，下次听写时生效。", "Saved. Changes apply to your next dictation.")
        } catch { termsMessage = L("无法保存：\(error.localizedDescription)", "Couldn’t save: \(error.localizedDescription)") }
    }

    func copyText(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyLastTranscript() {
        copyText(capture.lastTranscript)
    }

    func shutdown() {
        flushTermsIfNeeded()
        terminating = true
        permissionWork?.cancel(); permissionWork = nil
        capture.shutdown(); hotkey.stop(); runtime.shutdown()
    }
}

/// Matches the parser in zh-voice: one term per line; `#` starts a comment; duplicates count once.
func countTerms(_ text: String) -> Int {
    TermsDocument(rawText: text).count
}

enum ModelOption: String, CaseIterable, Identifiable {
    case large, small
    var id: Self { self }
    var name: String { self == .large ? "Qwen3-ASR 1.7B" : "Qwen3-ASR 0.6B" }
    var size: String { self == .large ? L("约 2.5 GB", "about 2.5 GB") : L("约 1.0 GB", "about 1.0 GB") }
    var summary: String { self == .large ? L("识别更准确，适合大多数 Mac。约 2.5 GB。", "More accurate. Best for most Macs. About 2.5 GB.") : L("速度更快，适合 M1 芯片的 Mac。约 1.0 GB。", "Faster. Best for Macs with M1. About 1.0 GB.") }
}

// MARK: - Reusable Controls

struct KeyCaps: View {
    let keys: [String]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 24, minHeight: 22)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A form row with a title, an optional secondary description, and trailing content.
struct DetailRow<Trailing: View>: View {
    let title: String
    var detail: String = ""
    @ViewBuilder var trailing: Trailing
    var body: some View {
        LabeledContent {
            trailing
        } label: {
            Text(title)
            if !detail.isEmpty { Text(detail) }
        }
    }
}

/// Inline recorder for custom keyboard shortcuts (requires at least one modifier or a function key).
struct CustomShortcutRecorder: View {
    @ObservedObject var model: AppModel
    @State private var monitor: Any?

    var body: some View {
        Button {
            if model.isRecordingShortcut { stopRecording() } else { startRecording() }
        } label: {
            if model.isRecordingShortcut {
                Text(L("按下快捷键…（Esc 取消）", "Press shortcut… (Esc to cancel)"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 24)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.accentColor.opacity(0.6), lineWidth: 1))
            } else {
                HStack(spacing: 6) {
                    KeyCaps(keys: model.shortcutPrefs.primaryKeyCaps)
                    Text(L("更改", "Record"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        stopRecording()
        model.isRecordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            if code == ShortcutBinding.escapeKeyCode {
                stopRecording()
                return nil
            }
            var mods: ModifierFlags = []
            let flags = event.modifierFlags
            if flags.contains(.function) { mods.insert(.fn) }
            if flags.contains(.control) { mods.insert(.control) }
            if flags.contains(.option) { mods.insert(.option) }
            if flags.contains(.shift) { mods.insert(.shift) }
            if flags.contains(.command) { mods.insert(.command) }
            // Accept function keys alone or any non-modifier key with at least one real modifier.
            let nonFnMods = mods.subtracting(.fn)
            guard !nonFnMods.isEmpty || ShortcutPreferences.isFunctionKey(code) else {
                NSSound.beep()
                return nil
            }
            model.shortcutPrefs.primary = .custom(keyCode: code, modifiers: nonFnMods)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let existing = monitor {
            NSEvent.removeMonitor(existing)
            monitor = nil
        }
        if model.isRecordingShortcut { model.isRecordingShortcut = false }
    }
}

// MARK: - Settings panes

struct GeneralPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var runtime: RuntimeManager
    @ObservedObject var capture: CaptureController
    @ObservedObject var audioDevices: AudioDeviceMonitor
    @State private var copiedCommand = false

    init(model: AppModel) {
        self.model = model
        runtime = model.runtime
        capture = model.capture
        audioDevices = model.audioDevices
    }

    private var installed: String? { runtime.config?.profile }

    private enum PresetTag: String, CaseIterable, Identifiable {
        case fnControl, optionSpace, rightOption, rightCommand, custom
        var id: Self { self }
        var title: String {
            switch self {
            case .fnControl: return "fn + control"
            case .optionSpace: return "⌥ Space"
            case .rightOption: return L("右 ⌥（单击切换）", "Right ⌥ (Tap)")
            case .rightCommand: return L("右 ⌘（单击切换）", "Right ⌘ (Tap)")
            case .custom: return L("自定义快捷键…", "Custom Shortcut…")
            }
        }
    }

    private var selectedPreset: PresetTag {
        switch model.shortcutPrefs.primary {
        case .fnControl: return .fnControl
        case .optionSpace: return .optionSpace
        case .rightOption: return .rightOption
        case .rightCommand: return .rightCommand
        case .custom: return .custom
        }
    }

    private var isSoloModifier: Bool {
        model.shortcutPrefs.primary == .rightOption || model.shortcutPrefs.primary == .rightCommand
    }

    private var statusColor: Color {
        if runtime.installing { return .accentColor }
        if !model.needsSetup && runtime.ready && capture.enabled { return .green }
        if !model.needsSetup && !runtime.ready { return .orange }
        return .secondary
    }

    private var enableDetail: String {
        if runtime.config == nil { return L("请先下载下方的语音识别模型。", "Download a speech model below first.") }
        if !model.microphone { return L("请先允许下方的麦克风权限。", "Allow Microphone access below first.") }
        if capture.enabled && runtime.ready { return runtime.status }
        return capture.enabled || capture.activity == L("听写已关闭", "Dictation is off") ? runtime.status : capture.activity
    }

    private var triggerModeDetail: String {
        if isSoloModifier {
            return L("单独修饰键固定为轻按切换，避免与 ⌥/⌘ 组合键冲突。录音时按 Esc 取消。",
                     "Solo modifier keys always tap to toggle so combos never misfire. Press Esc to cancel.")
        }
        switch model.shortcutPrefs.triggerMode {
        case .smart:
            return L("短按切换开关；长按说话，松手立即结束并粘贴。按 Esc 随时取消。",
                     "Tap to toggle, or hold while speaking and release to paste. Press Esc to cancel.")
        case .toggle:
            return L("按一次开始录音，再按一次结束并粘贴。按 Esc 随时取消。",
                     "Press once to start, press again to stop and paste. Press Esc to cancel.")
        case .hold:
            return L("按住快捷键说话，松开立即结束并粘贴。按 Esc 随时取消。",
                     "Hold the shortcut while speaking, and release to stop and paste. Press Esc to cancel.")
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { capture.enabled }, set: capture.setEnabled)) {
                    HStack(spacing: 7) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                        Text(L("启用听写", "Enable Dictation"))
                    }
                    if !enableDetail.isEmpty { Text(enableDetail) }
                }
                .disabled(!capture.enabled && model.needsSetup)
            }

            if !model.microphone {
                Section(L("需要权限", "Permissions Required")) {
                    DetailRow(title: L("麦克风", "Microphone"), detail: L("用于录下你说的话。", "Kou records what you say.")) {
                        Button(L("允许…", "Allow…")) { model.requestMicrophone() }
                    }
                }
            }

            Section(L("快捷键与输入", "Shortcut & Input")) {
                Picker(selection: Binding<PresetTag>(
                    get: { selectedPreset },
                    set: { next in
                        switch next {
                        case .fnControl: model.shortcutPrefs.primary = .fnControl
                        case .optionSpace: model.shortcutPrefs.primary = .optionSpace
                        case .rightOption: model.shortcutPrefs.primary = .rightOption
                        case .rightCommand: model.shortcutPrefs.primary = .rightCommand
                        case .custom:
                            if case .custom = model.shortcutPrefs.primary { break }
                            model.shortcutPrefs.primary = .custom(keyCode: 96, modifiers: []) // F5 default custom starter
                        }
                    }
                )) {
                    ForEach(PresetTag.allCases) { tag in Text(tag.title).tag(tag) }
                } label: {
                    Text(L("听写快捷键", "Dictation Shortcut"))
                    Text(L("单次最长 2 分钟，随时可按 Esc 取消。", "Up to 2 minutes per dictation. Press Esc to cancel anytime."))
                }

                if selectedPreset == .custom {
                    DetailRow(title: L("自定义按键", "Custom Key"), detail: L("点击后按下组合键或功能键（如 ⌃⇧Space、F5）。", "Click and press a key combo or function key.")) {
                        CustomShortcutRecorder(model: model)
                    }
                }

                if let warning = model.hotkeyWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }

                if model.shortcutPrefs.primary != .optionSpace {
                    Toggle(isOn: Binding(
                        get: { model.shortcutPrefs.secondaryOptionSpace },
                        set: { model.shortcutPrefs.secondaryOptionSpace = $0 }
                    )) {
                        Text(L("同时启用 ⌥ Space", "Also Allow ⌥ Space"))
                        Text(L("如果其他应用（如 Raycast）使用 ⌥ Space，可在此关闭。", "Turn off if another app such as Raycast uses ⌥ Space."))
                    }
                }

                Picker(selection: Binding(
                    get: { model.shortcutPrefs.triggerMode },
                    set: { model.shortcutPrefs.triggerMode = $0 }
                )) {
                    Text(L("智能", "Smart")).tag(TriggerMode.smart)
                    Text(L("轻按切换", "Toggle")).tag(TriggerMode.toggle)
                    Text(L("按住说话", "Hold")).tag(TriggerMode.hold)
                } label: {
                    Text(L("触发方式", "Trigger Mode"))
                    Text(triggerModeDetail)
                }
                .pickerStyle(.segmented)
                .disabled(isSoloModifier)

                Picker(selection: Binding(
                    get: { capture.inputDeviceUID },
                    set: { capture.inputDeviceUID = $0 }
                )) {
                    Text(L("跟随系统（\(audioDevices.defaultDeviceName)）", "System Default (\(audioDevices.defaultDeviceName))")).tag("")
                    if !audioDevices.devices.isEmpty {
                        Divider()
                        ForEach(audioDevices.devices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                } label: {
                    Text(L("麦克风", "Microphone"))
                }

                Toggle(isOn: $model.soundFeedback) {
                    Text(L("起止提示音", "Sound Feedback"))
                    Text(L("开始录音、粘贴完成或取消时播放轻柔提示音。", "Play subtle chimes when starting, pasting, or canceling."))
                }

                switch model.autoPasteTrust {
                case .allApps:
                    DetailRow(title: L("自动粘贴", "Auto-Paste"),
                              detail: L("已开启（所有 App），粘贴后自动恢复原剪贴板。", "Enabled for all apps. Your clipboard is restored after pasting.")) {
                        Text(L("已开启", "On"))
                            .foregroundStyle(.secondary)
                    }
                case .selectedApps:
                    DetailRow(title: L("自动粘贴", "Auto-Paste"),
                              detail: L("仅对已选 App 自动粘贴；其余自动拷贝，按 ⌘V 粘贴。", "Auto-pastes into selected apps; copies for ⌘V elsewhere.")) {
                        Button(L("管理…", "Manage…")) { model.openPrivacy("Privacy_Accessibility") }
                    }
                case .none:
                    DetailRow(title: L("自动粘贴", "Auto-Paste"),
                              detail: L("未授权：转写结果将自动拷贝，按 ⌘V 粘贴。授权后可自动输入。", "Not granted: dictations copy to your clipboard for ⌘V. Grant access to paste automatically.")) {
                        Button(L("打开系统设置…", "Open System Settings…")) { model.requestAccessibility() }
                    }
                }
            }

            Section(L("语音识别模型", "Speech Model")) {
                Picker(L("模型", "Model"), selection: $model.profile) {
                    ForEach(ModelOption.allCases) { option in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.name + (option.rawValue == RuntimeManager.recommendedProfile ? L("（推荐）", " (Recommended)") : ""))
                            Text(option.summary).font(.callout).foregroundStyle(.secondary)
                        }
                        .tag(option.rawValue)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(runtime.installing)

                VStack(alignment: .leading, spacing: 8) {
                    DetailRow(title: runtime.status, detail: runtime.installing && !runtime.installPhaseDetail.isEmpty
                              ? runtime.installPhaseDetail
                              : L("模型保存在这台 Mac 上，听写时不联网。", "The model stays on this Mac. Dictation works offline.")) {
                        if runtime.installing {
                            Button(L("取消", "Cancel")) { model.cancelInstall() }
                        } else if let cmd = runtime.missingBrewCommand {
                            Button(copiedCommand ? L("已拷贝", "Copied") : L("拷贝命令", "Copy Command")) {
                                model.copyText(cmd)
                                copiedCommand = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCommand = false }
                            }
                        } else if installed != model.profile {
                            Button(installed == nil ? L("下载", "Download") : L("下载并切换", "Download and Switch")) { model.installModel() }
                        } else if !runtime.ready {
                            Button(L("重新检查", "Check Again")) { runtime.checkHealth() }
                        }
                    }
                    if runtime.installing, let progress = runtime.installProgress {
                        ProgressView(value: progress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                }
            }

            Section(L("应用", "App")) {
                Picker(selection: Binding(get: { model.language }, set: model.setLanguage)) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("简体中文").tag("zh-Hans")
                    Text("English").tag("en")
                } label: {
                    Text(L("语言", "Language"))
                    Text(L("更改后 Kou 会重新打开。", "Kou reopens after you change it."))
                }
                Toggle(isOn: Binding(get: { model.loginEnabled }, set: model.setLogin)) {
                    Text(L("登录时打开 Kou", "Open Kou at Login"))
                    if !model.loginMessage.isEmpty { Text(model.loginMessage) }
                }
                Toggle(isOn: Binding(get: { model.showMenu }, set: model.setMenu)) {
                    Text(L("在菜单栏中显示 Kou", "Show Kou in Menu Bar"))
                    Text(L("隐藏后，再次打开 Kou 即可显示此窗口。", "When hidden, open Kou again to show this window."))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 590)
        .disabled(model.terminating)
    }
}

struct VocabularyPane: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    @State private var editRaw = false
    @State private var hoveredTerm: String?

    private var filteredTerms: [String] {
        model.termsDocument.filtered(by: query)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canAddQuery: Bool {
        !trimmedQuery.isEmpty && !model.termsDocument.contains(trimmedQuery)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("", text: $query, prompt: Text(L("搜索或输入新术语，回车添加…", "Filter or type a term, press Return to add…")))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .onSubmit { addFromField() }
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Button(L("添加", "Add")) { addFromField() }
                        .disabled(!canAddQuery)
                }
                HStack {
                    Text(!model.termsMessage.isEmpty
                         ? model.termsMessage
                         : (model.termsDirty ? L("正在保存…", "Saving…") : L("已自动保存 · 下次听写生效", "Auto-saved · Applies to next dictation")))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $editRaw) {
                        Text(L("列表", "List")).tag(false)
                        Text(L("文本", "Plain Text")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                }
            } header: {
                HStack {
                    Text(L("词汇表", "Vocabulary"))
                    Spacer()
                    Text(L("\(model.termCount) 个词", "\(model.termCount) terms")).monospacedDigit()
                }
            }

            if editRaw {
                Section {
                    TextEditor(text: $model.termsText)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .frame(height: 360)
                    HStack {
                        Text(L("每行一个词，支持空格（如 Visual Studio Code），# 后为注释。", "One term per line. Spaces allowed (e.g. Visual Studio Code). Text after # is a comment."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L("立即保存", "Save Now")) { model.saveTerms() }
                            .keyboardShortcut("s", modifiers: .command)
                            .disabled(!model.termsDirty)
                    }
                }
            } else {
                Section {
                    if canAddQuery && filteredTerms.isEmpty {
                        Button { addFromField() } label: {
                            Label(L("添加「\(trimmedQuery)」到词汇表", "Add “\(trimmedQuery)” to Vocabulary"), systemImage: "plus.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 6)
                    } else if filteredTerms.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "character.book.closed")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                            Text(L("还没有自定义词汇", "No custom vocabulary yet"))
                                .font(.headline)
                            Text(L("添加人名、产品名或技术术语（如 Claude Code、mLSTM），Kou 会优先识别这些写法。",
                                   "Add names, product names, or technical terms so Kou prefers those spellings."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(filteredTerms, id: \.self) { term in
                                    HStack(spacing: 10) {
                                        Text(term)
                                            .font(.system(.body, design: .default))
                                            .textSelection(.enabled)
                                        Spacer()
                                        Button {
                                            model.removeTerm(term)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 22, height: 22)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .opacity(hoveredTerm == term ? 1 : 0.45)
                                        .help(L("移除", "Remove"))
                                    }
                                    .padding(.vertical, 7)
                                    .padding(.horizontal, 4)
                                    .contentShape(Rectangle())
                                    .onHover { isHovering in hoveredTerm = isHovering ? term : (hoveredTerm == term ? nil : hoveredTerm) }
                                    if term != filteredTerms.last { Divider() }
                                }
                            }
                        }
                        .frame(height: 360)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 590)
        .disabled(model.terminating)
        .onDisappear { model.flushTermsIfNeeded() }
    }

    private func addFromField() {
        guard !trimmedQuery.isEmpty else { return }
        if case .added = model.addTerm(trimmedQuery) {
            query = ""
        }
    }
}

struct RecentPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var capture: CaptureController
    @State private var search = ""
    @State private var copiedID: UUID?
    @State private var sandboxText = ""

    init(model: AppModel) {
        self.model = model
        self.capture = model.capture
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var records: [DictationRecord] {
        capture.history.filtered(by: search)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "mic")
                        .foregroundStyle(.secondary)
                    TextField("", text: $sandboxText,
                              prompt: Text(L("点此并按 \(model.shortcutPrefs.primaryDisplayString) 试说一句…",
                                             "Click here and press \(model.shortcutPrefs.primaryDisplayString) to try dictating…")))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                    if !sandboxText.isEmpty {
                        Button { sandboxText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text(L("试说体验", "Try Dictating"))
            }

            Section {
                if !capture.history.items.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("", text: $search, prompt: Text(L("搜索本次会话的听写记录…", "Search recent dictations…")))
                            .labelsHidden()
                            .textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Button(L("清空", "Clear")) { capture.clearHistory() }
                    }
                }

                if records.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                        Text(capture.history.items.isEmpty
                             ? L("暂无听写记录", "No dictations yet")
                             : L("没有匹配的记录", "No matching dictations"))
                            .font(.headline)
                        Text(L("本次启动后的听写结果会临时保留在这里，方便随时拷贝或找回。",
                               "Dictations from this session stay here temporarily so you can copy them anytime."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 52)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(records) { item in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.text)
                                        .font(.body)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    HStack(spacing: 10) {
                                        Text(Self.timeFormatter.string(from: item.timestamp))
                                        Text(ElapsedFormatter.format(item.durationSeconds))
                                        Text(L("\(item.text.count) 字", "\(item.text.count) chars"))
                                        if !item.pasted {
                                            Text(L("未自动粘贴", "Not pasted"))
                                                .foregroundStyle(.orange)
                                        }
                                        Spacer()
                                        Button {
                                            model.copyText(item.text)
                                            copiedID = item.id
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                                if copiedID == item.id { copiedID = nil }
                                            }
                                        } label: {
                                            Label(copiedID == item.id ? L("已拷贝", "Copied") : L("拷贝", "Copy"),
                                                  systemImage: copiedID == item.id ? "checkmark" : "doc.on.doc")
                                                .font(.callout)
                                        }
                                        .buttonStyle(.borderless)
                                        Button {
                                            capture.removeHistoryItem(id: item.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.callout)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.borderless)
                                        .help(L("删除此条", "Delete"))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                }
                                .padding(.vertical, 8)
                                if item.id != records.last?.id { Divider() }
                            }
                        }
                    }
                    .frame(height: 330)
                }
            } header: {
                HStack {
                    Text(L("最近听写", "Recent Dictations"))
                    Spacer()
                    Text(L("\(capture.history.items.count) 条", "\(capture.history.items.count) items")).monospacedDigit()
                }
            } footer: {
                Label(L("仅保存在内存中（最多 30 条），不会写入磁盘，退出 Kou 后自动清空。",
                        "Kept in memory only (up to 30 items). Never written to disk; cleared when Kou quits."),
                      systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 590)
        .disabled(model.terminating)
    }
}

// MARK: - Settings window

enum SettingsPane: Int, CaseIterable, Identifiable {
    case general, vocabulary, recent
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .general: return L("通用", "General")
        case .vocabulary: return L("词汇", "Vocabulary")
        case .recent: return L("最近", "Recent")
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .vocabulary: return "character.book.closed"
        case .recent: return "clock.arrow.circlepath"
        }
    }
}

/// One capsule per pane. The selected capsule is Liquid Glass and slides to the new pane.
struct PaneSwitcher: View {
    let selection: SettingsPane
    let select: (SettingsPane) -> Void
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SettingsPane.allCases) { pane in
                let selected = pane == selection
                Button { select(pane) } label: {
                    Label(pane.title, systemImage: pane.symbol)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 96, minHeight: 30)
                        .contentShape(Capsule())
                        .background {
                            if selected { Thumb().matchedGeometryEffect(id: "thumb", in: thumb) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    private struct Thumb: View {
        var body: some View {
            if #available(macOS 26, *) {
                Capsule().fill(.clear).glassEffect(.regular.interactive(), in: Capsule())
            } else {
                Capsule().fill(.background).shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            }
        }
    }
}

/// The selected settings pane. `forward` changes one update before `pane`, because
/// the outgoing pane keeps the transition from its last update.
@MainActor final class SettingsState: ObservableObject {
    @Published private(set) var pane: SettingsPane
    @Published private(set) var forward = true

    init(initial: SettingsPane? = nil) {
        pane = initial ?? SettingsPane(rawValue: UserDefaults.standard.integer(forKey: "settingsPane")) ?? .general
    }

    func select(_ next: SettingsPane) {
        guard next != pane else { return }
        forward = next.rawValue > pane.rawValue
        UserDefaults.standard.set(next.rawValue, forKey: "settingsPane")
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { self.pane = next }
        }
    }
}

/// Settings: the pane switcher on top, and the selected pane below. A pane slides in
/// from the side of its capsule while the old pane slides out and blurs.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var state: SettingsState

    var body: some View {
        VStack(spacing: 0) {
            PaneSwitcher(selection: state.pane, select: state.select)
            // Below the title bar, which would take clicks as window drags.
            .padding(.top, 30)
            .padding(.bottom, 2)
            ZStack {
                switch state.pane {
                case .general: GeneralPane(model: model).transition(slide)
                case .vocabulary: VocabularyPane(model: model).transition(slide)
                case .recent: RecentPane(model: model).transition(slide)
                }
            }
            .frame(width: 540, height: 590)
            .clipped()
        }
        .background {
            // Hidden keyboard shortcuts: ⌘1 General, ⌘2 Vocabulary, ⌘3 Recent
            Group {
                Button("") { state.select(.general) }.keyboardShortcut("1", modifiers: .command)
                Button("") { state.select(.vocabulary) }.keyboardShortcut("2", modifiers: .command)
                Button("") { state.select(.recent) }.keyboardShortcut("3", modifiers: .command)
            }
            .opacity(0)
            .frame(width: 0, height: 0)
        }
    }

    private var slide: AnyTransition {
        let shift: CGFloat = state.forward ? 36 : -36
        return .asymmetric(
            insertion: .modifier(active: PaneShift(x: shift, amount: 1), identity: PaneShift(x: 0, amount: 0)),
            removal: .modifier(active: PaneShift(x: -shift, amount: 1), identity: PaneShift(x: 0, amount: 0)))
    }
}

private struct PaneShift: ViewModifier {
    let x: CGFloat
    let amount: CGFloat
    func body(content: Content) -> some View {
        content.offset(x: x).opacity(1 - amount).blur(radius: 4 * amount)
    }
}

// MARK: - Onboarding

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var runtime: RuntimeManager
    @ObservedObject var capture: CaptureController
    @State private var tryText = ""
    @State private var copiedCommand = false
    let finish: () -> Void

    init(model: AppModel, finish: @escaping () -> Void) {
        self.model = model
        self.runtime = model.runtime
        self.capture = model.capture
        self.finish = finish
    }

    private var option: ModelOption { ModelOption(rawValue: model.profile) ?? .large }
    private var modelDone: Bool { runtime.config != nil }
    private var requiredDone: Bool { modelDone && model.microphone }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 84, height: 84)
                Text(L("欢迎使用 Kou", "Welcome to Kou")).font(.largeTitle.weight(.semibold))
                Text(L("按 \(model.shortcutPrefs.primaryDisplayString) 说话，松开或再按一次，文字就会出现在光标处。识别全程在本机完成。",
                       "Press \(model.shortcutPrefs.primaryDisplayString) and speak. Release or press again, and text appears at your cursor. Everything runs on this Mac."))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 24)
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        step(1, done: modelDone, title: L("下载语音识别模型", "Download the Speech Model"),
                             detail: runtime.installing || runtime.status != RuntimeManager.notDownloaded
                                 ? (runtime.installing && !runtime.installPhaseDetail.isEmpty ? "\(runtime.status) \(runtime.installPhaseDetail)" : runtime.status)
                                 : L("\(option.name)，\(option.size)。只需下载一次。", "\(option.name), \(option.size). You download it only once.")) {
                            if runtime.installing {
                                Button(L("取消", "Cancel")) { model.cancelInstall() }
                            } else if let cmd = runtime.missingBrewCommand {
                                Button(copiedCommand ? L("已拷贝", "Copied") : L("拷贝命令", "Copy")) {
                                    model.copyText(cmd)
                                    copiedCommand = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCommand = false }
                                }
                            } else {
                                HStack(spacing: 8) {
                                    Picker("", selection: $model.profile) {
                                        Text("1.7B").tag("large")
                                        Text("0.6B").tag("small")
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .frame(width: 96)
                                    Button(L("下载", "Download")) { model.installModel() }
                                }
                            }
                        }
                        if runtime.installing, let progress = runtime.installProgress {
                            ProgressView(value: progress, total: 1.0)
                                .progressViewStyle(.linear)
                                .padding(.leading, 34)
                        }
                    }
                    step(2, done: model.microphone, title: L("允许使用麦克风", "Allow Microphone Access"), detail: L("用于录下你说的话。", "Kou records what you say.")) {
                        Button(L("允许…", "Allow…")) { model.requestMicrophone() }
                    }
                    step(3, done: model.accessibility, title: L("自动粘贴（可选）", "Auto-Paste (Optional)"),
                         detail: L("授权后文字会自动输入到当前 App；不授权也可以听写，结果会自动拷贝到剪贴板。", "Allow access to paste text into the current app automatically. Without it, Kou copies text to your clipboard.")) {
                        Button(L("打开系统设置…", "Open System Settings…")) { model.requestAccessibility() }
                    }
                }
                if requiredDone {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "waveform")
                                .foregroundStyle(Color.accentColor)
                            TextField("", text: $tryText,
                                      prompt: Text(runtime.ready
                                                   ? L("点此并按 \(model.shortcutPrefs.primaryDisplayString) 试说一句…", "Click here and press \(model.shortcutPrefs.primaryDisplayString) to try it…")
                                                   : L("正在加载模型，稍候即可试说…", "Loading model… ready in a moment")))
                                .labelsHidden()
                                .textFieldStyle(.plain)
                                .disabled(!runtime.ready)
                        }
                    } header: {
                        Text(L("立即试试", "Try It Out"))
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                let start = Button(L("开始使用", "Get Started")) { finish() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!requiredDone)
                if #available(macOS 26, *) { start.buttonStyle(.glassProminent) } else { start }
            }
            .padding(.horizontal, 20).padding(.bottom, 18)
        }
        .frame(width: 560, height: requiredDone ? 555 : 495)
        .animation(.smooth, value: requiredDone)
        .disabled(model.terminating)
        .onChange(of: requiredDone) { _, ready in
            if ready && runtime.ready && !capture.enabled {
                capture.setEnabled(true)
            }
        }
        .onChange(of: runtime.ready) { _, ready in
            if ready && requiredDone && !capture.enabled {
                capture.setEnabled(true)
            }
        }
    }

    private func step<Action: View>(_ number: Int, done: Bool, title: String, detail: String,
                                    @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .font(.title2)
                .foregroundStyle(done ? Color.green : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if !done { action() }
        }
        .padding(.vertical, 4)
        .animation(.smooth, value: done)
    }
}

// MARK: - App delegate

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    var model: AppModel?
    private var settingsWindow: NSWindow?
    private var settingsState: SettingsState?
    private var onboardingWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var observations: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private var terminationPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["showMenu": true])
        do {
            let paths = try KouPaths()
            model = AppModel(paths: paths)
            guard let model else { return }
            installMainMenu()
            model.menuChanged = { [weak self] in self?.updateMenu() }
            model.capture.onRecordingStarted = { [weak self] in
                // Keep Kou's window open when the user is dictating directly into its sandbox or vocabulary field.
                guard !NSApp.isActive else { return }
                self?.settingsWindow?.close(); self?.onboardingWindow?.close()
            }
            model.capture.$enabled.combineLatest(model.capture.$isRecording)
                .sink { [weak self] enabled, recording in
                    self?.updateStatusIcon(enabled: enabled, recording: recording)
                }
                .store(in: &cancellables)
            model.start()
            updateMenu()
            let center = NSWorkspace.shared.notificationCenter
            observations.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak model] _ in
                Task { @MainActor in model?.capture.sleep() }
            })
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
                observations.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak model] _ in
                    Task { @MainActor in
                        model?.island.rebuild(); model?.capture.wake(); model?.runtime.checkHealth()
                    }
                })
            }
            observations.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak model] _ in
                Task { @MainActor in model?.island.rebuild() }
            })
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(showMainWindow), name: NSNotification.Name("KouShowSettings"), object: nil)
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(recoverDaemonFromCLI), name: NSNotification.Name("KouRecoverDaemon"), object: nil)
            if UserDefaults.standard.bool(forKey: "openSettingsAtLaunch") {
                UserDefaults.standard.removeObject(forKey: "openSettingsAtLaunch")
                showMainWindow()
            } else if model.needsSetup || !UserDefaults.standard.bool(forKey: "enabled") { showMainWindow() }
        } catch {
            let alert = NSAlert(); alert.messageText = L("Kou 无法启动", "Kou Can’t Start"); alert.informativeText = error.localizedDescription
            alert.runModal(); NSApp.terminate(nil)
        }
    }

    // An accessory app has no visible menu bar, but key equivalents still route
    // through the main menu; without it ⌘C/⌘V/⌘W do nothing in Kou's windows.
    private func installMainMenu() {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: L("设置…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: L("退出 Kou", "Quit Kou"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: L("编辑", "Edit"))
        edit.addItem(withTitle: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windowMenu = NSMenu(title: L("窗口", "Window"))
        windowMenu.addItem(withTitle: L("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        for submenu in [app, edit, windowMenu] {
            let item = NSMenuItem(); item.submenu = submenu; main.addItem(item)
        }
        NSApp.mainMenu = main
    }

    @objc func showMainWindow() {
        guard let model else { return }
        if model.needsSetup { openOnboarding() } else { openSettings() }
    }

    @objc private func recoverDaemonFromCLI() {
        model?.runtime.recover()
    }

    private func openOnboarding() {
        guard let model, !model.terminating else { return }
        if onboardingWindow == nil {
            let view = OnboardingView(model: model) { [weak self] in
                UserDefaults.standard.set(true, forKey: "enabled")
                self?.onboardingWindow?.close()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            onboardingWindow = window
        }
        model.isWindowOpen = true
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func openSettings() {
        showSettings(pane: nil)
    }

    private func showSettings(pane: SettingsPane?) {
        guard let model, !model.terminating else { return }
        if settingsWindow == nil {
            let state = SettingsState(initial: pane)
            settingsState = state
            let view = SettingsView(model: model, state: state)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.title = L("Kou 设置", "Kou Settings")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("KouSettingsFrame")
            settingsWindow = window
        } else if let pane {
            settingsState?.select(pane)
        }
        model.reloadTermsIfClean()
        model.isWindowOpen = true
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // A hidden window keeps its SwiftUI panes subscribed to the models, and AppKit
    // keeps observation records for every layout they cause. Release closed windows.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow {
            model?.flushTermsIfNeeded()
            settingsWindow = nil
            settingsState = nil
        }
        if window === onboardingWindow { onboardingWindow = nil }
        model?.isWindowOpen = (settingsWindow != nil || onboardingWindow != nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showMainWindow(); return true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        model?.shutdown()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard ManagedTask.activeCount == 0 else { return }
            timer.invalidate()
            MainActor.assumeIsolated {
                self?.model?.runtime.paths.sweepRecordings()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }

    private func updateMenu() {
        guard let model else { return }
        if !model.showMenu {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil; return
        }
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.delegate = self
            statusItem?.menu = menu
            menuNeedsUpdate(menu)
        }
        updateStatusIcon(enabled: model.capture.enabled, recording: model.capture.isRecording)
    }

    private func updateStatusIcon(enabled: Bool, recording: Bool) {
        statusItem?.button?.image = recording ? Self.menuBarRecordingIcon : Self.menuBarIcon
        statusItem?.button?.appearsDisabled = !enabled && !recording
        let label: String
        if recording { label = L("Kou 正在录音", "Kou is recording") }
        else if enabled { label = L("Kou 听写已启用", "Kou dictation is on") }
        else { label = L("Kou 听写已关闭", "Kou dictation is off") }
        statusItem?.button?.setAccessibilityLabel(label)
    }

    /// The rounded square from the app icon (口), drawn as a template image.
    private static let menuBarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 3.5, dy: 3.5), xRadius: 3, yRadius: 3)
            path.lineWidth = 1.8
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// Rounded square with a centered recording dot inside, drawn as a template image.
    private static let menuBarRecordingIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 3.5, dy: 3.5), xRadius: 3, yRadius: 3)
            path.lineWidth = 1.8
            NSColor.black.setStroke()
            path.stroke()
            let dot = NSBezierPath(ovalIn: NSRect(x: 7, y: 7, width: 4, height: 4))
            NSColor.black.setFill()
            dot.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    private static func truncatePreview(_ text: String, maxChars: Int = 26) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if single.count <= maxChars { return single }
        return String(single.prefix(maxChars)) + "…"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let model else { return }

        // Status header
        let statusTitle: String
        if model.needsSetup { statusTitle = L("需要完成设置", "Setup required") }
        else if model.capture.isRecording { statusTitle = L("正在听写…（按 Esc 取消）", "Listening… (Esc to cancel)") }
        else { statusTitle = model.runtime.status }
        let header = menu.addItem(withTitle: statusTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false

        if !model.needsSetup {
            let toggle = menu.addItem(withTitle: L("启用听写（\(model.shortcutPrefs.primaryDisplayString)）", "Enable Dictation (\(model.shortcutPrefs.primaryDisplayString))"),
                                      action: #selector(toggleEnabled), keyEquivalent: "")
            toggle.target = self
            toggle.state = model.capture.enabled ? .on : .off
        }
        menu.addItem(.separator())

        // Copy last + Recent submenu
        if !model.capture.lastTranscript.isEmpty {
            let preview = Self.truncatePreview(model.capture.lastTranscript, maxChars: 22)
            let copy = menu.addItem(withTitle: L("拷贝：「\(preview)」", "Copy: “\(preview)”"),
                                    action: #selector(copyLast), keyEquivalent: "")
            copy.target = self
        } else {
            let empty = menu.addItem(withTitle: L("拷贝上一次听写", "Copy Last Dictation"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
        }

        let recentItems = Array(model.capture.history.items.prefix(10))
        if !recentItems.isEmpty {
            let recentRoot = menu.addItem(withTitle: L("最近听写（\(model.capture.history.items.count)）", "Recent Dictations (\(model.capture.history.items.count))"),
                                          action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for item in recentItems {
                let entry = sub.addItem(withTitle: Self.truncatePreview(item.text, maxChars: 38),
                                        action: #selector(copyHistoryMenuItem(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.text
            }
            sub.addItem(.separator())
            let openHistory = sub.addItem(withTitle: L("查看全部…", "Show All…"), action: #selector(openRecentPane), keyEquivalent: "")
            openHistory.target = self
            let clear = sub.addItem(withTitle: L("清空记录", "Clear History"), action: #selector(clearHistoryMenu), keyEquivalent: "")
            clear.target = self
            recentRoot.submenu = sub
        }

        // Microphone quick switcher
        model.audioDevices.refresh()
        let micRoot = menu.addItem(withTitle: L("麦克风", "Microphone"), action: nil, keyEquivalent: "")
        let micMenu = NSMenu()
        let defaultItem = micMenu.addItem(
            withTitle: L("跟随系统（\(model.audioDevices.defaultDeviceName)）", "System Default (\(model.audioDevices.defaultDeviceName))"),
            action: #selector(selectMicrophoneMenuItem(_:)), keyEquivalent: ""
        )
        defaultItem.target = self
        defaultItem.representedObject = ""
        defaultItem.state = model.capture.inputDeviceUID.isEmpty ? .on : .off
        if !model.audioDevices.devices.isEmpty {
            micMenu.addItem(.separator())
            for dev in model.audioDevices.devices {
                let item = micMenu.addItem(withTitle: dev.name, action: #selector(selectMicrophoneMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dev.uid
                item.state = model.capture.inputDeviceUID == dev.uid ? .on : .off
            }
        }
        micRoot.submenu = micMenu

        menu.addItem(.separator())
        menu.addItem(withTitle: L("设置…", "Settings…"), action: #selector(showMainWindow), keyEquivalent: ",").target = self
        menu.addItem(withTitle: L("关于 Kou", "About Kou"), action: #selector(about), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: L("退出 Kou", "Quit Kou"), action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func toggleEnabled() { guard let model, !model.terminating else { return }; model.capture.setEnabled(!model.capture.enabled) }
    @objc private func copyLast() { model?.copyLastTranscript() }
    @objc private func copyHistoryMenuItem(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String { model?.copyText(text) }
    }
    @objc private func openRecentPane() { showSettings(pane: .recent) }
    @objc private func clearHistoryMenu() { model?.capture.clearHistory() }
    @objc private func selectMicrophoneMenuItem(_ sender: NSMenuItem) {
        if let uid = sender.representedObject as? String { model?.capture.inputDeviceUID = uid }
    }
    @objc private func about() { NSApp.activate(ignoringOtherApps: true); NSApp.orderFrontStandardAboutPanel(nil) }
    @objc private func quit() { NSApp.terminate(nil) }
}
