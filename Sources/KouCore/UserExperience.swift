import Foundation

/// How the dictation shortcut starts and stops a recording.
public enum TriggerMode: String, CaseIterable, Codable, Equatable, Sendable {
    /// Tap quickly (< holdThreshold) to toggle; hold >= holdThreshold and release to stop.
    case smart
    /// Press once to start, press again to stop.
    case toggle
    /// Hold to speak, release to stop.
    case hold
}

/// Modifier flags relevant to shortcuts, independent of AppKit/CoreGraphics so KouCore stays pure Foundation.
public struct ModifierFlags: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let fn = ModifierFlags(rawValue: 1 << 0)
    public static let control = ModifierFlags(rawValue: 1 << 1)
    public static let option = ModifierFlags(rawValue: 1 << 2)
    public static let command = ModifierFlags(rawValue: 1 << 3)
    public static let shift = ModifierFlags(rawValue: 1 << 4)
}

/// Configured dictation shortcut.
public enum ShortcutBinding: Equatable, Hashable, Codable, Sendable {
    case fnControl
    case optionSpace
    case rightOption
    case rightCommand
    /// Custom key + required modifiers (must have at least one modifier or be a function key).
    case custom(keyCode: UInt16, modifiers: ModifierFlags)

    public static let rightOptionKeyCode: UInt16 = 61
    public static let rightCommandKeyCode: UInt16 = 54
    public static let spaceKeyCode: UInt16 = 49
    public static let escapeKeyCode: UInt16 = 53
}

/// Actions emitted by `ShortcutEngine` on keyboard events.
public enum ShortcutAction: Equatable, Sendable {
    case none
    /// Start recording, or toggle recording if already active.
    case trigger
    /// Stop an active recording because a held shortcut was released.
    case releaseStop
    /// Cancel an active recording or transcription (Escape).
    case cancel
}

/// Outcome of inspecting a single raw keyboard event.
public struct ShortcutDecision: Equatable, Sendable {
    public let action: ShortcutAction
    /// Whether the event tap should swallow the event so the focused app does not receive it.
    public let consume: Bool

    public init(action: ShortcutAction, consume: Bool) {
        self.action = action
        self.consume = consume
    }

    public static let pass = ShortcutDecision(action: .none, consume: false)
}

public enum KeyEventKind: Equatable, Sendable {
    case flagsChanged
    case keyDown(isAutorepeat: Bool)
    case keyUp
}

/// Pure, deterministic state machine for Kou's dictation shortcuts, trigger modes, and Esc cancellation.
///
/// Key invariants:
/// - `fn + control` delegates edge & 0.4s debounce semantics to `HotkeyGate`.
/// - Standalone right modifiers (`rightOption` / `rightCommand`) NEVER trigger if any other key or
///   modifier was pressed while held (protects Option+key characters like `@`/`€` on ISO keyboards).
/// - In `smart` mode, holding a shortcut for >= `holdThreshold` (default 0.45s) stops recording on
///   release; tapping and releasing faster than `holdThreshold` keeps recording in toggle mode.
/// - Releasing a shortcut that was pressed to *stop* a recording never triggers a second action.
/// - `Esc` (no modifiers) cancels and is consumed ONLY while `isDictating` is true.
public struct ShortcutEngine: Sendable {
    public var primary: ShortcutBinding
    public var secondaryOptionSpace: Bool
    public var mode: TriggerMode
    public var holdThreshold: Double
    public var debounceInterval: Double

    private var fnControlGate = HotkeyGate()
    private var lastNonFnTrigger = -Double.infinity

    /// Active hold-tracking state for whichever shortcut initiated a press.
    private enum HeldSource: Equatable {
        case fnControl
        case optionSpace
        case custom(keyCode: UInt16)
        case soloModifier(keyCode: UInt16)
    }

    private var heldSource: HeldSource?
    private var heldSince: Double = -Double.infinity
    /// True only when the current hold started a new recording (not when pressing again to stop).
    private var heldStartedRecording = false
    /// Keycodes whose keyUp should be swallowed because we consumed their keyDown.
    private var consumedKeyDowns: Set<UInt16> = []

    /// State for solo right-modifier press tracking (to cancel if another key is typed while held).
    private var soloDownKeyCode: UInt16?
    private var soloDownTime: Double = -Double.infinity
    private var soloDirty = false
    /// Whether the solo modifier already fired a hold-start on press (only in `.hold` mode? No —
    /// solo right modifiers always wait until no other key interferes, or fire on clean release in
    /// toggle/smart; in hold mode, we fire on key down ONLY if no other modifiers are held, and if
    /// another key is pressed before release it stays safe — wait: on German QWERTZ, Right Option + L = @,
    /// so Right Option MUST NOT fire on keyDown! It fires on clean solo release for toggle, and in
    /// hold mode only starts after release-free press. Keeping solo modifiers clean-release-only
    /// guarantees zero misfires when typing @ or €!).

    public init(
        primary: ShortcutBinding = .fnControl,
        secondaryOptionSpace: Bool = true,
        mode: TriggerMode = .smart,
        holdThreshold: Double = 0.45,
        debounceInterval: Double = 0.4
    ) {
        self.primary = primary
        self.secondaryOptionSpace = secondaryOptionSpace
        self.mode = mode
        self.holdThreshold = holdThreshold
        self.debounceInterval = debounceInterval
    }

    /// True if any key or chord is currently considered held down.
    public var hasHeldState: Bool {
        fnControlGate.chordDown || heldSource != nil || soloDownKeyCode != nil || !consumedKeyDowns.isEmpty
    }

    /// True when a standalone right-modifier key press is currently being tracked.
    public var isTrackingSoloModifier: Bool {
        soloDownKeyCode != nil
    }

    /// Marks an in-progress standalone right-modifier press as dirty so releasing it will not trigger dictation.
    public mutating func markSoloModifierDirty() {
        if soloDownKeyCode != nil {
            soloDirty = true
        }
    }

    /// Reset transient key-down state (e.g. when the event tap was disabled or rebuilt).
    public mutating func resetHeldState() {
        fnControlGate.resetChord()
        heldSource = nil
        heldSince = -Double.infinity
        heldStartedRecording = false
        consumedKeyDowns.removeAll()
        soloDownKeyCode = nil
        soloDownTime = -Double.infinity
        soloDirty = false
    }

    /// Reconciles held shortcut state against live hardware modifier and physical key states.
    public mutating func syncHardwareState(modifiers flags: ModifierFlags, isKeyDown: (UInt16) -> Bool) {
        syncModifierState(flags)
        consumedKeyDowns = consumedKeyDowns.filter { isKeyDown($0) }
        if let source = heldSource {
            switch source {
            case .optionSpace where !isKeyDown(ShortcutBinding.spaceKeyCode):
                heldSource = nil
                heldStartedRecording = false
            case .custom(let code) where !isKeyDown(code):
                heldSource = nil
                heldStartedRecording = false
            default:
                break
            }
        }
    }

    /// Returns true if a non-modifier keyDown occurred during a standalone right-modifier hold.
    public static func didKeyDownInterfere(sinceLastKeyDown: Double, holdElapsed: Double) -> Bool {
        sinceLastKeyDown.isFinite && sinceLastKeyDown >= 0 && holdElapsed.isFinite && holdElapsed > 0
            && sinceLastKeyDown < holdElapsed
    }

    /// Reconcile held shortcut state against live hardware modifier state.
    public mutating func syncModifierState(_ flags: ModifierFlags) {
        if !flags.contains(.fn) || !flags.contains(.control) {
            fnControlGate.resetChord()
            if heldSource == .fnControl {
                heldSource = nil
                heldStartedRecording = false
            }
        }
        if let source = heldSource {
            switch source {
            case .optionSpace where !flags.contains(.option):
                heldSource = nil
                heldStartedRecording = false
            case .custom:
                if case .custom(_, let required) = primary, !required.isEmpty, !flags.isSuperset(of: required) {
                    heldSource = nil
                    heldStartedRecording = false
                }
            default:
                break
            }
        }
        if let solo = soloDownKeyCode {
            let expected: ModifierFlags = solo == ShortcutBinding.rightOptionKeyCode ? .option : .command
            if !flags.contains(expected) {
                soloDownKeyCode = nil
                soloDirty = false
            }
        }
    }

    /// Process one keyboard event.
    /// - Parameters:
    ///   - enabled: Whether dictation is currently enabled.
    ///   - isRecording: Whether Kou is currently actively recording audio.
    ///   - canCancel: Whether Kou has an active session (recording, finishing, or transcribing) that Esc can cancel.
    public mutating func receive(
        kind: KeyEventKind,
        keyCode: UInt16,
        modifiers: ModifierFlags,
        time: Double,
        enabled: Bool,
        isRecording: Bool,
        canCancel: Bool
    ) -> ShortcutDecision {
        // Any non-modifier key press dirties a held solo modifier so Option+L (@) never triggers dictation.
        if case .keyDown = kind, soloDownKeyCode != nil {
            soloDirty = true
        }

        // Consume matching keyUp for any keyDown we previously consumed.
        if case .keyUp = kind, consumedKeyDowns.remove(keyCode) != nil {
            if let source = heldSource, matchesKeyUp(source: source, keyCode: keyCode) {
                let decision = handleRelease(time: time, enabled: enabled, isRecording: isRecording)
                return ShortcutDecision(action: decision.action, consume: true)
            }
            return ShortcutDecision(action: .none, consume: true)
        }

        // Esc cancels an active recording or transcription (only when no modifiers are held).
        if case .keyDown(let isAutorepeat) = kind,
           keyCode == ShortcutBinding.escapeKeyCode,
           modifiers.isEmpty,
           enabled,
           canCancel {
            if !isAutorepeat {
                heldSource = nil
                heldStartedRecording = false
                return ShortcutDecision(action: .cancel, consume: true)
            }
            return ShortcutDecision(action: .none, consume: true)
        }

        switch kind {
        case .flagsChanged:
            return handleFlagsChanged(
                keyCode: keyCode,
                modifiers: modifiers,
                time: time,
                enabled: enabled,
                isRecording: isRecording
            )
        case .keyDown(let isAutorepeat):
            return handleKeyDown(
                keyCode: keyCode,
                modifiers: modifiers,
                isAutorepeat: isAutorepeat,
                time: time,
                enabled: enabled,
                isRecording: isRecording
            )
        case .keyUp:
            return .pass
        }
    }

    private mutating func handleFlagsChanged(
        keyCode: UInt16,
        modifiers: ModifierFlags,
        time: Double,
        enabled: Bool,
        isRecording: Bool
    ) -> ShortcutDecision {
        // 1. Check release of a held non-fnControl shortcut whose modifier was lifted before keyUp.
        if let source = heldSource {
            switch source {
            case .optionSpace where !modifiers.contains(.option):
                if soloDownKeyCode == ShortcutBinding.rightOptionKeyCode {
                    soloDownKeyCode = nil
                    soloDirty = false
                }
                return handleRelease(time: time, enabled: enabled, isRecording: isRecording)
            case .custom:
                if case .custom(_, let required) = primary, !required.isEmpty, !modifiers.isSuperset(of: required) {
                    if let solo = soloDownKeyCode {
                        let expected: ModifierFlags = solo == ShortcutBinding.rightOptionKeyCode ? .option : .command
                        if !modifiers.contains(expected) {
                            soloDownKeyCode = nil
                            soloDirty = false
                        }
                    }
                    return handleRelease(time: time, enabled: enabled, isRecording: isRecording)
                }
            default:
                break
            }
        }

        // 2. Primary = fn + control
        if primary == .fnControl {
            let wasDown = fnControlGate.chordDown
            let fired = fnControlGate.update(
                fn: modifiers.contains(.fn),
                control: modifiers.contains(.control),
                command: modifiers.contains(.command),
                option: modifiers.contains(.option),
                shift: modifiers.contains(.shift),
                time: time
            )
            if fired {
                if enabled {
                    heldSource = .fnControl
                    heldSince = time
                    heldStartedRecording = !isRecording
                    return ShortcutDecision(action: .trigger, consume: false)
                }
                return .pass
            }
            // Chord released while held
            if wasDown && !fnControlGate.chordDown && heldSource == .fnControl {
                return handleRelease(time: time, enabled: enabled, isRecording: isRecording)
            }
            return .pass
        }

        // 3. Primary = standalone rightOption or rightCommand
        if primary == .rightOption || primary == .rightCommand {
            let targetKeyCode: UInt16 = primary == .rightOption
                ? ShortcutBinding.rightOptionKeyCode
                : ShortcutBinding.rightCommandKeyCode
            let targetFlag: ModifierFlags = primary == .rightOption ? .option : .command
            let targetIsDown = modifiers.contains(targetFlag)
            let extraModifiers = modifiers.subtracting(targetFlag)

            if keyCode == targetKeyCode {
                if targetIsDown && extraModifiers.isEmpty {
                    if soloDownKeyCode == nil {
                        soloDownKeyCode = targetKeyCode
                        soloDownTime = time
                        soloDirty = false
                    }
                } else if !targetIsDown, soloDownKeyCode == targetKeyCode {
                    let wasDirty = soloDirty
                    let pressedAt = soloDownTime
                    soloDownKeyCode = nil
                    soloDirty = false
                    // Trigger on clean solo release (short tap < 0.6s) when no other key was pressed.
                    if !wasDirty && enabled && (time - pressedAt) < 0.6 && (time - lastNonFnTrigger) >= debounceInterval {
                        lastNonFnTrigger = time
                        return ShortcutDecision(action: .trigger, consume: false)
                    }
                } else if !extraModifiers.isEmpty {
                    soloDirty = true
                }
            } else if soloDownKeyCode != nil {
                // Another modifier changed while solo key is down: mark dirty so combos like Option+Cmd don't trigger.
                soloDirty = true
            }
        }

        return .pass
    }

    private mutating func handleKeyDown(
        keyCode: UInt16,
        modifiers: ModifierFlags,
        isAutorepeat: Bool,
        time: Double,
        enabled: Bool,
        isRecording: Bool
    ) -> ShortcutDecision {
        guard enabled else { return .pass }

        // Check Option+Space (as primary OR as enabled secondary when primary != optionSpace)
        let optionSpaceActive = (primary == .optionSpace) || (secondaryOptionSpace && primary != .optionSpace)
        if optionSpaceActive,
           keyCode == ShortcutBinding.spaceKeyCode,
           modifiers == .option {
            consumedKeyDowns.insert(keyCode)
            if !isAutorepeat, (time - lastNonFnTrigger) >= debounceInterval {
                lastNonFnTrigger = time
                heldSource = .optionSpace
                heldSince = time
                heldStartedRecording = !isRecording
                return ShortcutDecision(action: .trigger, consume: true)
            }
            return ShortcutDecision(action: .none, consume: true)
        }

        // Check Custom shortcut
        if case .custom(let targetKey, let requiredMods) = primary,
           keyCode == targetKey,
           modifiers == requiredMods {
            consumedKeyDowns.insert(keyCode)
            if !isAutorepeat, (time - lastNonFnTrigger) >= debounceInterval {
                lastNonFnTrigger = time
                heldSource = .custom(keyCode: targetKey)
                heldSince = time
                heldStartedRecording = !isRecording
                return ShortcutDecision(action: .trigger, consume: true)
            }
            return ShortcutDecision(action: .none, consume: true)
        }

        return .pass
    }

    private mutating func handleRelease(time: Double, enabled: Bool, isRecording: Bool) -> ShortcutDecision {
        let startedHere = heldStartedRecording
        let heldDuration = time - heldSince
        heldSource = nil
        heldStartedRecording = false
        guard enabled, isRecording, startedHere else { return .pass }
        switch mode {
        case .toggle:
            return .pass
        case .hold:
            return ShortcutDecision(action: .releaseStop, consume: false)
        case .smart:
            if heldDuration >= holdThreshold {
                return ShortcutDecision(action: .releaseStop, consume: false)
            }
            return .pass
        }
    }

    private func matchesKeyUp(source: HeldSource, keyCode: UInt16) -> Bool {
        switch source {
        case .optionSpace: return keyCode == ShortcutBinding.spaceKeyCode
        case .custom(let code): return keyCode == code
        case .fnControl, .soloModifier: return false
        }
    }
}

/// Comment-preserving editor and query helper for Kou's `terms.txt` format.
/// Format matches `Runtime/zh-voice`: one term per line; `#` starts a comment; duplicates count once.
public struct TermsDocument: Equatable, Sendable {
    public var rawText: String

    public init(rawText: String = "") {
        self.rawText = rawText
    }

    /// Deduplicated terms in order of first appearance.
    public var terms: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in rawText.split(whereSeparator: \.isNewline) {
            let trimmed = Self.extractTerm(from: line)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    public var count: Int { terms.count }

    public func contains(_ term: String) -> Bool {
        let clean = Self.sanitize(term)
        guard !clean.isEmpty else { return false }
        return terms.contains(clean)
    }

    /// Returns a new document with `term` appended if valid and not already present.
    /// Returns `(updated, addedTerm)` where `addedTerm` is nil if empty or duplicate.
    public func adding(_ term: String) -> (document: TermsDocument, added: String?) {
        let clean = Self.sanitize(term)
        guard !clean.isEmpty, !contains(clean) else { return (self, nil) }
        let lineEnding = rawText.contains("\r\n") ? "\r\n" : "\n"
        var next = rawText
        if let last = next.last, !last.isNewline { next += lineEnding }
        next += clean + lineEnding
        return (TermsDocument(rawText: next), clean)
    }

    /// Returns a new document with all lines matching `term` removed (comments and line endings preserved).
    public func removing(_ term: String) -> (document: TermsDocument, removed: Bool) {
        let clean = Self.sanitize(term)
        guard !clean.isEmpty else { return (self, false) }
        var kept = ""
        var removed = false
        var lineStart = rawText.startIndex
        let end = rawText.endIndex
        let defaultEnding = rawText.contains("\r\n") ? "\r\n" : "\n"
        var lastKeptHadNewline = true

        while lineStart < end {
            var cursor = lineStart
            while cursor < end && !rawText[cursor].isNewline {
                cursor = rawText.index(after: cursor)
            }
            let content = rawText[lineStart..<cursor]
            let lineEnd: String.Index
            let ending: Substring
            if cursor < end {
                lineEnd = rawText.index(after: cursor)
                ending = rawText[cursor..<lineEnd]
            } else {
                lineEnd = end
                ending = ""
            }
            if Self.extractTerm(from: content) == clean {
                removed = true
            } else {
                kept.append(contentsOf: content)
                kept.append(contentsOf: ending)
                lastKeptHadNewline = !ending.isEmpty
            }
            lineStart = lineEnd
        }
        guard removed else { return (self, false) }
        if !kept.isEmpty && !lastKeptHadNewline {
            kept.append(contentsOf: defaultEnding)
        }
        return (TermsDocument(rawText: kept), true)
    }

    public func filtered(by query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return terms }
        return terms.filter { $0.localizedCaseInsensitiveContains(needle) }
    }

    private static func extractTerm(from line: Substring) -> String {
        let beforeComment = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return beforeComment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitize(_ raw: String) -> String {
        let singleLine = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let beforeComment = singleLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return beforeComment.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One in-memory dictation record (never written to disk).
public struct DictationRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let timestamp: Date
    public let durationSeconds: Double
    public var pasted: Bool

    public init(id: UUID = UUID(), text: String, timestamp: Date = Date(), durationSeconds: Double, pasted: Bool) {
        self.id = id
        self.text = text
        self.timestamp = timestamp
        self.durationSeconds = durationSeconds
        self.pasted = pasted
    }
}

/// Bounded in-memory recent dictation store (newest first).
public struct DictationHistory: Equatable, Sendable {
    public let capacity: Int
    public private(set) var items: [DictationRecord] = []

    public init(capacity: Int = 30) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    public mutating func append(_ record: DictationRecord) -> DictationRecord {
        items.insert(record, at: 0)
        if items.count > capacity {
            items.removeLast(items.count - capacity)
        }
        return record
    }

    public mutating func markPasted(id: UUID, pasted: Bool) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].pasted = pasted
        }
    }

    public mutating func remove(id: UUID) {
        items.removeAll { $0.id == id }
    }

    public mutating func clear() {
        items.removeAll()
    }

    public func filtered(by query: String) -> [DictationRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.filter { $0.text.localizedCaseInsensitiveContains(needle) }
    }
}

/// Streaming line splitter for `zh-voice-audio` stdout (`ARMED` and `L <float>`).
public struct AudioStreamParser: Sendable {
    private static let maxPartialLineBytes = 4096
    private var buffer = ""
    private var discardingOverlongLine = false

    public init() {}

    public enum Event: Equatable, Sendable {
        case armed
        case level(Double)
    }

    public mutating func push(_ chunk: String) -> [Event] {
        guard !chunk.isEmpty else { return [] }
        var events: [Event] = []
        var start = chunk.startIndex
        let end = chunk.endIndex

        while start < end {
            if let nl = chunk[start...].firstIndex(where: { $0.isNewline }) {
                let fragment = chunk[start..<nl]
                start = chunk.index(after: nl)
                if discardingOverlongLine {
                    discardingOverlongLine = false
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                let line: String
                if buffer.isEmpty {
                    line = String(fragment)
                } else {
                    buffer.append(contentsOf: fragment)
                    line = buffer
                    buffer.removeAll(keepingCapacity: true)
                }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "ARMED" {
                    events.append(.armed)
                } else if trimmed.hasPrefix("L "), let value = Double(trimmed.dropFirst(2)), value.isFinite {
                    events.append(.level(min(1, max(0, value))))
                }
            } else {
                let remaining = chunk[start..<end]
                if !discardingOverlongLine {
                    if buffer.utf8.count + remaining.utf8.count > Self.maxPartialLineBytes {
                        discardingOverlongLine = true
                        buffer.removeAll(keepingCapacity: false)
                    } else {
                        buffer.append(contentsOf: remaining)
                    }
                }
                break
            }
        }
        return events
    }
}

/// Structured progress update parsed from `Resources/provision.py` (`PROGRESS <fraction> <label>`).
public struct SetupProgressUpdate: Equatable, Sendable {
    public let fraction: Double
    public let detail: String

    public init(fraction: Double, detail: String) {
        self.fraction = min(1, max(0, fraction))
        self.detail = detail
    }

    public static func parse(line: String) -> SetupProgressUpdate? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("PROGRESS ") else { return nil }
        let rest = trimmed.dropFirst("PROGRESS ".count)
        let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2,
              let value = Double(parts[0]), value.isFinite else { return nil }
        let detail = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard !detail.isEmpty else { return nil }
        return SetupProgressUpdate(fraction: value, detail: detail)
    }
}

/// Summary statistics computed from `metrics.log` (numbers only; never contains audio or transcript text).
public struct MetricsSummary: Equatable, Sendable {
    public let totalTurns: Int
    public let okCount: Int
    public let gatedCount: Int
    public let emptyCount: Int
    public let echoDroppedCount: Int
    public let medianAsrMs: Int?
    public let p90AsrMs: Int?
    public let medianAudioMs: Int?
    public let totalChars: Int

    public static func parse(_ content: String) -> MetricsSummary {
        var total = 0
        var ok = 0
        var gated = 0
        var empty = 0
        var echoDropped = 0
        var asrValues: [Int] = []
        var audioValues: [Int] = []
        var totalChars = 0

        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            total += 1
            for token in trimmed.split(separator: " ") {
                guard let eq = token.firstIndex(of: "=") else { continue }
                let key = token[..<eq]
                let val = token[token.index(after: eq)...]
                switch key {
                case "ok" where val == "1": ok += 1
                case "gated" where val == "1": gated += 1
                case "empty" where val == "1": empty += 1
                case "echo_dropped" where val == "1": echoDropped += 1
                case "asr_ms": if let n = Int(val) { asrValues.append(n) }
                case "audio_ms": if let n = Int(val) { audioValues.append(n) }
                case "chars": if let n = Int(val) { totalChars += n }
                default: break
                }
            }
        }
        return MetricsSummary(
            totalTurns: total,
            okCount: ok,
            gatedCount: gated,
            emptyCount: empty,
            echoDroppedCount: echoDropped,
            medianAsrMs: percentile(asrValues, 0.50),
            p90AsrMs: percentile(asrValues, 0.90),
            medianAudioMs: percentile(audioValues, 0.50),
            totalChars: totalChars
        )
    }

    private static func percentile(_ values: [Int], _ p: Double) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count) * p)))
        return sorted[index]
    }
}

/// Formats recording elapsed time cleanly (`3.2s` under 1 minute, `1:05` at >= 1 minute).
public enum ElapsedFormatter {
    public static let warningSeconds: Double = 105.0

    public static func format(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return String(format: "%.1fs", clamped)
        }
        let whole = Int(clamped)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    public static func isNearLimit(_ seconds: Double) -> Bool {
        seconds >= warningSeconds
    }
}

/// Pure Carbon hotkey registration plan derived from monitor state and shortcut preferences.
public struct HotKeySlotSpec: Equatable, Hashable, Sendable {
    public let keyCode: UInt16
    public let modifiers: ModifierFlags

    public init(keyCode: UInt16, modifiers: ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

public enum HotKeySlotID: UInt32, CaseIterable, Sendable {
    case primary = 1
    case secondary = 2
    case escape = 3
}

public enum HotKeyPlanner {
    public static func desiredSlots(
        started: Bool,
        active: Bool,
        suspendedForRecorder: Bool,
        handlerInstalled: Bool,
        primary: ShortcutBinding,
        secondaryOptionSpace: Bool,
        canCancel: Bool
    ) -> [HotKeySlotID: HotKeySlotSpec] {
        guard started, active, !suspendedForRecorder, handlerInstalled else { return [:] }
        var desired: [HotKeySlotID: HotKeySlotSpec] = [:]
        switch primary {
        case .optionSpace:
            desired[.primary] = HotKeySlotSpec(keyCode: ShortcutBinding.spaceKeyCode, modifiers: .option)
        case .custom(let keyCode, let modifiers):
            desired[.primary] = HotKeySlotSpec(keyCode: keyCode, modifiers: modifiers.subtracting(.fn))
        case .fnControl, .rightOption, .rightCommand:
            break
        }
        if secondaryOptionSpace && primary != .optionSpace {
            desired[.secondary] = HotKeySlotSpec(keyCode: ShortcutBinding.spaceKeyCode, modifiers: .option)
        }
        if canCancel {
            desired[.escape] = HotKeySlotSpec(keyCode: ShortcutBinding.escapeKeyCode, modifiers: [])
        }
        return desired
    }

    /// Returns whether the primary shortcut is ready and which Carbon hotkey slots failed registration.
    public static func evaluateAvailability(
        started: Bool,
        active: Bool,
        suspendedForRecorder: Bool,
        handlerInstalled: Bool,
        hasGlobalFlagsMonitor: Bool,
        primary: ShortcutBinding,
        desired: [HotKeySlotID: HotKeySlotSpec],
        registered: Set<HotKeySlotID>
    ) -> (primaryAvailable: Bool, failedSlots: Set<HotKeySlotID>) {
        guard started else { return (false, []) }
        guard active, !suspendedForRecorder else { return (true, []) }
        let failed = Set(desired.keys).subtracting(registered)
        let primaryAvailable: Bool
        switch primary {
        case .optionSpace, .custom:
            primaryAvailable = handlerInstalled && registered.contains(.primary)
        case .fnControl, .rightOption, .rightCommand:
            primaryAvailable = hasGlobalFlagsMonitor
        }
        return (primaryAvailable, failed)
    }
}

/// Pure window-list filter for locating the frontmost app's active window without Accessibility APIs.
public struct WindowBoundsEntry: Equatable, Sendable {
    public let ownerPID: Int32
    public let layer: Int
    public let alpha: Double
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(ownerPID: Int32, layer: Int, alpha: Double, x: Double, y: Double, width: Double, height: Double) {
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum ActiveWindowLocator {
    /// Returns the center of the first visible normal window belonging to `targetPID` in Cocoa global coordinates.
    public static func focusedWindowCenter(
        targetPID: Int32,
        primaryHeight: Double,
        windows: [WindowBoundsEntry]
    ) -> (x: Double, y: Double)? {
        for entry in windows {
            guard entry.ownerPID == targetPID,
                  entry.layer == 0,
                  entry.alpha > 0,
                  entry.width > 1,
                  entry.height > 1 else {
                continue
            }
            let centerX = entry.x + entry.width / 2.0
            let centerY = primaryHeight - (entry.y + entry.height / 2.0)
            return (x: centerX, y: centerY)
        }
        return nil
    }
}
