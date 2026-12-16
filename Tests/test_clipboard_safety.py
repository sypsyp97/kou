"""Run native clipboard code against a named pasteboard and fake UI boundaries."""

import json
from pathlib import Path
import re
import subprocess
import sys

import pytest


SOURCE_ROOT = Path(__file__).absolute().parents[1] / "Sources" / "Kou"

HARNESS = r'''
import AppKit
import CoreGraphics
import Foundation

func L(_ chinese: String, _ english: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
}

@MainActor final class HarnessBoard {
    typealias PasteboardType = NSPasteboard.PasteboardType
    static let general = HarnessBoard()
    let real = NSPasteboard(name: NSPasteboard.Name("KouTests." + UUID().uuidString))
    var hijackWrite = false
    var failWrite = false
    var brokenProvider = false
    var unreadableItems = false
    enum AccessBehavior { case alwaysAllow, alwaysDeny }
    var accessBehavior: AccessBehavior = .alwaysAllow
    var types: [PasteboardType]? { real.types }
    var changeCount: Int { real.changeCount }
    var pasteboardItems: [NSPasteboardItem]? {
        if unreadableItems { return nil }
        return brokenProvider ? [BrokenProviderItem()] : real.pasteboardItems
    }
    @discardableResult func clearContents() -> Int { real.clearContents() }
    @discardableResult func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        let failed = failWrite
        failWrite = false
        let result = failed ? false : real.writeObjects(objects)
        if hijackWrite {
            hijackWrite = false
            external("external clipboard")
        }
        return result
    }
    func external(_ value: String) {
        real.clearContents()
        real.setString(value, forType: .string)
    }
    var text: String { real.string(forType: .string) ?? "" }
    func data(forType type: PasteboardType) -> Data? { real.data(forType: type) }
}

final class BrokenProviderItem: NSPasteboardItem {
    override var types: [NSPasteboard.PasteboardType] { [.string] }
    override func data(forType type: NSPasteboard.PasteboardType) -> Data? { nil }
}

@MainActor final class HarnessWorkspace {
    static let shared = HarnessWorkspace()
    struct Application { let processIdentifier: pid_t }
    var frontmostApplication: Application? = Application(processIdentifier: 4242)
}

@MainActor final class HarnessRunningApplication {
    let processIdentifier: pid_t
    var bundleIdentifier: String?
    var isTerminated = false
    init?(processIdentifier: pid_t) { self.processIdentifier = processIdentifier }
}

@MainActor final class HarnessEvent {
    static var events: [[String: Any]] = []
    static var createdCount = 0
    static var failCreation = false
    var flags: CGEventFlags = []
    let down: Bool
    init?(keyboardEventSource: CGEventSource?, virtualKey: CGKeyCode, keyDown: Bool) {
        Self.createdCount += 1
        if Self.failCreation { return nil }
        down = keyDown
    }
    func post(tap: CGEventTapLocation) {
        Self.events.append(["down": down, "pid": -1])
    }
    func postToPid(_ pid: pid_t) {
        Self.events.append(["down": down, "pid": Int(pid)])
    }
}

@MainActor final class HarnessClock {
    static let shared = HarnessClock()
    private var entries: [(DispatchTime, () -> Void)] = []
    func asyncAfter(deadline: DispatchTime, execute action: @escaping () -> Void) {
        entries.append((deadline, action))
    }
    func runNext() {
        entries.sort { $0.0.uptimeNanoseconds < $1.0.uptimeNanoseconds }
        if !entries.isEmpty { entries.removeFirst().1() }
    }
    func runAll() {
        var budget = 100
        while !entries.isEmpty && budget > 0 { runNext(); budget -= 1 }
    }
}

// CONTROLLER_SEAM

@main struct ClipboardHarness {
    @MainActor static func main() {
        let scenario = CommandLine.arguments[1]
        let board = HarnessBoard.general
        defer { board.real.releaseGlobally() }
        board.external("original clipboard")
        let paster = ClipboardPaster(trustCheck: { _ in true })
        var completions: [[String: Any]] = []
        func paste(_ operation: String) {
            paster.paste("retained transcript " + operation, targetPID: 4242, valid: { true }) { ok, message in
                completions.append(["operation": operation, "success": ok, "message": message])
            }
        }
        var extra: [String: Any] = [:]
        extra["copyMessage"] = L("已拷贝，按 ⌘V 粘贴", "Copied. Press ⌘V to paste")
        if #available(macOS 15.4, *) {
            extra["supportsAccessBehavior"] = true
        } else {
            extra["supportsAccessBehavior"] = false
        }
        switch scenario {
        case "trust-none", "trust-all", "trust-selected", "missing-key", "missing-all", "legacy":
            let trusted = scenario != "trust-none"
            let key: CFString? = ["missing-key", "legacy"].contains(scenario) ? nil : "target" as CFString
            let all: CFString? = ["missing-all", "legacy"].contains(scenario) ? nil : "all" as CFString
            var queries: [[String: String]] = []
            func check(_ options: CFDictionary) -> Bool {
                let query = options as! [String: String]
                queries.append(query)
                return scenario == "trust-all" || query["target"] == "com.allowed.app"
            }
            let level = ClipboardPaster.resolveTrustLevel(
                isTrusted: { trusted }, isTrustedWithOptions: check, targetBundleKey: key, allAppsValue: all
            )
            extra["level"] = String(describing: level)
            func target(_ bundle: String?) -> Bool {
                ClipboardPaster.resolveTargetTrust(
                    bundleID: bundle, isTrusted: { trusted }, isTrustedWithOptions: check,
                    targetBundleKey: key, allAppsValue: all
                )
            }
            extra["unknown"] = target("")
            extra["general"] = target(nil)
            extra["queries"] = queries
            queries.removeAll()
            extra["allowed"] = target("com.allowed.app")
            extra["denied"] = target("com.denied.app")
            extra["targetQueries"] = queries
        case "controller-bundle", "controller-nil":
            var checked: [String] = []
            let controller = HarnessController(ClipboardPaster(trustCheck: { bundle in
                checked.append(bundle ?? "<nil>")
                return false
            }))
            controller.deliver("handoff", bundleID: scenario == "controller-nil" ? nil : "com.target.app")
            HarnessClock.shared.runAll()
            extra["checked"] = checked
        case "global-denied", "app-denied", "app-allowed", "revoked", "lost-focus", "copy-denied", "copy-hijack":
            let bundle = scenario == "app-denied" ? "com.denied.app" : "com.allowed.app"
            var authorized = ["app-allowed", "app-denied", "revoked"].contains(scenario)
            let scoped = ClipboardPaster(trustCheck: { bundleID in
                ClipboardPaster.resolveTargetTrust(
                    bundleID: bundleID, isTrusted: { authorized },
                    isTrustedWithOptions: { ($0 as! [String: String]) == ["target": "com.allowed.app"] },
                    targetBundleKey: "target" as CFString, allAppsValue: "all" as CFString
                )
            })
            if scenario == "lost-focus" { HarnessWorkspace.shared.frontmostApplication = nil }
            if scenario == "copy-denied" { board.accessBehavior = .alwaysDeny }
            if scenario == "copy-hijack" { board.hijackWrite = true }
            extra["before"] = board.changeCount
            scoped.paste("plain transcript", targetPID: 4242, targetBundleID: bundle, valid: { true }) { ok, message in
                completions.append(["success": ok, "message": message])
            }
            extra["staged"] = board.text
            extra["stagedCount"] = board.changeCount
            extra["transient"] = board.types?.contains(.init("org.nspasteboard.TransientType")) == true
            extra["itemTypes"] = board.real.pasteboardItems?.map { $0.types.map(\.rawValue) } ?? []
            extra["stringType"] = NSPasteboard.PasteboardType.string.rawValue
            if scenario == "revoked" { authorized = false }
            withExtendedLifetime(scoped) { HarnessClock.shared.runAll() }
            if scenario == "copy-hijack" {
                scoped.restore()
                extra["busyMessage"] = L("剪贴板被占用，转写已保留", "Clipboard is busy. Text kept.")
            }
            extra["after"] = board.changeCount
        case "native-counts":
            extra["before"] = board.real.changeCount
            extra["cleared"] = board.real.clearContents()
            let item = NSPasteboardItem()
            item.setString("native write", forType: .string)
            extra["wrote"] = board.real.writeObjects([item])
            extra["afterWrite"] = board.real.changeCount
            extra["readBack"] = board.real.string(forType: .string) ?? ""
            extra["afterRead"] = board.real.changeCount
        case "ownership-during-write":
            board.hijackWrite = true
            paste("first")
            HarnessClock.shared.runAll()
            paster.restore()
        case "ownership-before-paste":
            paste("first")
            board.external("external clipboard")
            HarnessClock.shared.runAll()
        case "ownership-before-restore":
            paste("first")
            HarnessClock.shared.runNext()
            HarnessClock.shared.runNext()
            board.external("external clipboard")
            paster.restore()
            HarnessClock.shared.runAll()
        case "targeted-events":
            paste("first")
            HarnessClock.shared.runAll()
        case "cancel-before-down":
            paste("first")
            paster.cancel()
            paste("replacement")
            HarnessClock.shared.runAll()
        case "cancel-after-down":
            paste("first")
            HarnessClock.shared.runNext()
            paster.cancel()
            paste("replacement")
            let before = HarnessEvent.events.count
            HarnessClock.shared.runNext()
            extra["staleEvents"] = HarnessEvent.events.count - before
            extra["staleSuccess"] = completions.contains { ($0["operation"] as? String) == "first" && ($0["success"] as? Bool) == true }
            HarnessClock.shared.runAll()
        case "write-failure":
            board.failWrite = true
            paste("first")
            HarnessClock.shared.runAll()
        case "write-failure-with-new-owner":
            board.failWrite = true
            board.hijackWrite = true
            paste("first")
            HarnessClock.shared.runAll()
        case "provider-failure":
            board.brokenProvider = true
            paste("first")
            HarnessClock.shared.runAll()
        case "event-creation-failure":
            HarnessEvent.failCreation = true
            paste("first")
            HarnessClock.shared.runAll()
        case "unreadable-items":
            board.unreadableItems = true
            paste("first")
            HarnessClock.shared.runAll()
        case "access-denied":
            board.accessBehavior = .alwaysDeny
            paste("first")
            HarnessClock.shared.runAll()
        case "retained-write", "retained-provider", "retained-event":
            board.failWrite = scenario == "retained-write"
            board.brokenProvider = scenario == "retained-provider"
            HarnessEvent.failCreation = scenario == "retained-event"
            let controller = HarnessController(paster)
            controller.deliver("manual copy transcript")
            HarnessClock.shared.runAll()
            extra["retainedTranscript"] = controller.lastTranscript
            extra["activity"] = controller.activity
            extra["expectedError"] = [
                "retained-write": L("剪贴板写入失败，转写已保留", "Couldn’t write to the clipboard. Text kept."),
                "retained-provider": L("无法保存原剪贴板，转写已保留", "Couldn’t save the clipboard. Text kept."),
                "retained-event": L("无法发送粘贴按键", "Couldn’t send the paste keystroke"),
            ][scenario]!
        default:
            fatalError("Unknown test scenario")
        }
        var result: [String: Any] = ["clipboard": board.text, "events": HarnessEvent.events, "completions": completions]
        result["createdCount"] = HarnessEvent.createdCount
        for (key, value) in extra { result[key] = value }
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
    }
}
'''


def matching_delimiter(source, start, opening, closing):
    depth = 0
    quoted = False
    escaped = False
    for index in range(start, len(source)):
        char = source[index]
        if quoted:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quoted = False
            continue
        if char == '"':
            quoted = True
        elif char == opening:
            depth += 1
        elif char == closing:
            depth -= 1
            if depth == 0:
                return index
    raise AssertionError("Cannot isolate native source boundary")


def controller_handoff_source():
    source = (SOURCE_ROOT / "CaptureController.swift").read_text()
    start = source.index("self.lastTranscript = text")
    call = source.index("self.paster.paste(", start)
    call_open = source.index("(", call)
    call_end = matching_delimiter(source, call_open, "(", ")")
    completion_open = source.index("{", call_end)
    completion_end = matching_delimiter(source, completion_open, "{", "}")
    handoff = source[start:completion_end + 1]
    target = ("let target = HarnessRunningApplication(processIdentifier: 4242)\n        target?.bundleIdentifier = bundleID"
              if "target?." in handoff else "let target: pid_t = 4242")
    return r'''
@MainActor final class HarnessIsland {
    func message(_ value: String) {}
}
@MainActor final class HarnessController {
    let paster: ClipboardPaster
    let island = HarnessIsland()
    var lastTranscript = ""
    var pasteGeneration = 1
    var enabled = true
    var suspended = false
    var activity = ""
    init(_ paster: ClipboardPaster) { self.paster = paster }
    func deliver(_ text: String, bundleID: String? = nil) {
''' + target + "\n        let pasteToken = 1\n" + handoff + "\n    }\n}\n"


@pytest.fixture(scope="session")
def clipboard_harness(tmp_path_factory):
    root = tmp_path_factory.mktemp("clipboard-native-tests")
    source = (SOURCE_ROOT / "ClipboardPaster.swift").read_text()
    # Replace external boundaries only. The production control flow is compiled.
    source = re.sub(r"\bNSPasteboard\b", "HarnessBoard", source)
    source = source.replace("NSWorkspace.", "HarnessWorkspace.")
    source = source.replace("DispatchQueue.main", "HarnessClock.shared")
    source = re.sub(r"\bCGEvent\b", "HarnessEvent", source)
    source = re.sub(r"\bNSRunningApplication\b", "HarnessRunningApplication", source)
    instrumented = root / "ClipboardPaster.swift"
    instrumented.write_text(source)
    harness = root / "Harness.swift"
    harness.write_text(HARNESS.replace("// CONTROLLER_SEAM", controller_handoff_source()))
    executable = root / "clipboard-tests"
    result = subprocess.run(
        ["swiftc", "-swift-version", "5", str(instrumented), str(harness), "-o", str(executable)],
        capture_output=True, text=True, timeout=60,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return executable


def run_scenario(executable, scenario):
    result = subprocess.run([str(executable), scenario], capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stdout + result.stderr
    return json.loads(result.stdout)


def test_native_named_pasteboard_ownership_counts(clipboard_harness):
    result = run_scenario(clipboard_harness, "native-counts")
    print("Named pasteboard counts:", json.dumps(result, sort_keys=True))
    assert result["wrote"] is True
    assert result["readBack"] == "native write"
    assert result["cleared"] == result["afterWrite"] == result["afterRead"]


@pytest.mark.parametrize("scenario", ["ownership-during-write", "ownership-before-paste", "write-failure-with-new-owner"])
def test_new_clipboard_owner_is_never_adopted_or_overwritten(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    assert result["clipboard"] == "external clipboard", "Paster restored over another owner's clipboard"
    assert result["events"] == [], "Paster sent a paste after losing clipboard ownership"
    assert result["completions"] and not any(item["success"] for item in result["completions"])


def test_ownership_is_checked_again_before_restore(clipboard_harness):
    result = run_scenario(clipboard_harness, "ownership-before-restore")
    assert result["clipboard"] == "external clipboard"


def test_both_paste_events_target_captured_pid(clipboard_harness):
    result = run_scenario(clipboard_harness, "targeted-events")
    assert result["events"] == [{"down": True, "pid": 4242}, {"down": False, "pid": 4242}], "Paste used a global or wrong destination"


def test_cancel_before_keydown_does_not_complete_old_operation(clipboard_harness):
    result = run_scenario(clipboard_harness, "cancel-before-down")
    assert len(result["events"]) == 2, "Cancelled operation sent delayed key events"
    successful = [item["operation"] for item in result["completions"] if item["success"]]
    assert successful == ["replacement"]


def test_cancel_after_keydown_invalidates_old_keyup_and_success(clipboard_harness):
    result = run_scenario(clipboard_harness, "cancel-after-down")
    assert result["staleEvents"] == 0, "Cancelled key-up callback sent a stale event"
    assert result["staleSuccess"] is False, "Cancelled operation reported success during replacement"
    assert [item["operation"] for item in result["completions"] if item["success"]] == ["replacement"]


@pytest.mark.parametrize("scenario", ["write-failure", "provider-failure", "event-creation-failure", "unreadable-items", "access-denied"])
def test_clipboard_errors_return_failure_without_pasting(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    if scenario == "access-denied" and not result["supportsAccessBehavior"]:
        assert result["events"] == [{"down": True, "pid": 4242}, {"down": False, "pid": 4242}]
        assert [item["success"] for item in result["completions"]] == [True]
        assert result["clipboard"] == "original clipboard"
        return
    assert result["createdCount"] == (1 if scenario == "event-creation-failure" else 0)
    assert result["events"] == []
    assert result["clipboard"] == "original clipboard"
    assert result["completions"] and all(not item["success"] for item in result["completions"])


@pytest.mark.parametrize("scenario", ["retained-write", "retained-provider", "retained-event"])
def test_controller_preserves_manual_copy_transcript_after_paste_errors(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    assert result["retainedTranscript"] == "manual copy transcript"
    assert result["activity"] == result["expectedError"] != result["copyMessage"]
    assert result["createdCount"] == (1 if scenario == "retained-event" else 0)
    assert result["clipboard"] == "original clipboard"
    assert result["events"] == []


@pytest.mark.parametrize("scenario", ["global-denied", "app-denied"])
def test_untrusted_target_keeps_plain_copy(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    assert result["staged"] == result["clipboard"] == "plain transcript"
    assert result["transient"] is False
    assert result["itemTypes"] == [[result["stringType"]]]
    assert result["stagedCount"] == result["after"]
    assert result["createdCount"] == 0
    assert result["events"] == []
    assert result["completions"] == [{"success": False, "message": result["copyMessage"]}]


def test_untrusted_copy_reports_contention_when_another_owner_writes(clipboard_harness):
    result = run_scenario(clipboard_harness, "copy-hijack")
    assert result["createdCount"] == 0
    assert result["events"] == []
    assert result["completions"] == [{"success": False, "message": result["busyMessage"]}]
    assert result["busyMessage"] != result["copyMessage"]
    assert result["staged"] == result["clipboard"] == "external clipboard"
    assert result["stagedCount"] == result["after"]


def test_allowed_app_receives_paste_and_clipboard_is_restored(clipboard_harness):
    result = run_scenario(clipboard_harness, "app-allowed")
    assert result["staged"] == "plain transcript"
    assert result["events"] == [{"down": True, "pid": 4242}, {"down": False, "pid": 4242}]
    assert [item["success"] for item in result["completions"]] == [True]
    assert result["clipboard"] == "original clipboard"


@pytest.mark.parametrize("scenario", ["revoked", "lost-focus", "copy-denied"])
def test_permission_failure_protects_original_clipboard(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    assert result["createdCount"] == 0
    if scenario == "copy-denied" and not result["supportsAccessBehavior"]:
        assert result["clipboard"] == "plain transcript"
        assert result["events"] == []
        assert result["completions"] == [{"success": False, "message": result["copyMessage"]}]
        return
    if scenario == "revoked":
        assert result["staged"] == "plain transcript"
    else:
        assert result["before"] == result["after"]
    assert result["clipboard"] == "original clipboard"
    assert result["events"] == []
    assert [item["success"] for item in result["completions"]] == [False]


@pytest.mark.parametrize("scenario,expected", [("controller-bundle", "com.target.app"), ("controller-nil", "")])
def test_controller_forwards_target_bundle_to_trust_check(clipboard_harness, scenario, expected):
    result = run_scenario(clipboard_harness, scenario)
    assert result["checked"] == [expected]
    assert result["createdCount"] == 0
    assert result["events"] == []


def test_global_denial_short_circuits_all_option_checks(clipboard_harness):
    result = run_scenario(clipboard_harness, "trust-none")
    assert result["level"] == "none"
    assert result["general"] is result["unknown"] is result["allowed"] is result["denied"] is False
    assert result["queries"] == result["targetQueries"] == []
    assert result["createdCount"] == 0


@pytest.mark.parametrize("scenario,level,all_apps", [
    ("trust-all", "allApps", True),
    ("trust-selected", "selectedApps", False),
])
def test_scoped_trust_checks_exact_bundle_and_all_apps_options(clipboard_harness, scenario, level, all_apps):
    result = run_scenario(clipboard_harness, scenario)
    assert result["level"] == level
    assert result["general"] is True
    assert result["unknown"] is all_apps
    assert result["queries"] == [{"target": "all"}, {"target": "all"}]
    assert result["allowed"] is True
    assert result["denied"] is all_apps
    assert result["targetQueries"] == [{"target": "com.allowed.app"}, {"target": "com.denied.app"}]
    assert result["createdCount"] == 0


@pytest.mark.parametrize("scenario", ["legacy", "missing-key", "missing-all"])
def test_missing_symbols_fall_back_to_global_trust(clipboard_harness, scenario):
    result = run_scenario(clipboard_harness, scenario)
    assert result["level"] == "allApps"
    assert result["general"] is result["unknown"] is True
    assert result["queries"] == []
    if scenario != "missing-all":
        assert result["allowed"] is result["denied"] is True
        assert result["targetQueries"] == []


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, *sys.argv[1:]]))
