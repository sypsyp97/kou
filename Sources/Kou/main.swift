import AppKit
import AVFoundation
import Foundation
import KouCore

let usage = L("""
用法：kou [命令]

  （无命令）             打开 Kou
  status                显示听写、模型、快捷键与识别服务状态
  doctor                检查权限、音频设备、模型与服务健康状态
  stats                 显示本机听写速度与次数统计（不含任何文本）
  terms [子命令]         打开词汇表，或 list / add <词>… / remove <词>
  transcribe <音频>      转写一个音频文件并输出文字
  log                   显示最近的日志
  restart               重启本机识别服务
  corpus on|off         是否在本机保留录音和转写文本
  version               显示版本号

""", """
usage: kou [command]

  (no command)          Open Kou
  status                Show dictation, model, shortcut, and service status
  doctor                Check permissions, audio devices, model, and daemon health
  stats                 Show local dictation speed and count statistics (no text)
  terms [subcommand]    Open vocabulary, or list / add <term>... / remove <term>
  transcribe <audio>    Transcribe an audio file and print the text
  log                   Show recent log entries
  restart               Restart the local recognition service
  corpus on|off         Keep recordings and transcripts on this Mac
  version               Show the app version

""")

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("kou: \(message)\n".utf8)); exit(code)
}

func loadConfig(_ paths: KouPaths) -> RuntimeConfig? {
    (try? Data(contentsOf: paths.runtime)).flatMap { try? JSONDecoder().decode(RuntimeConfig.self, from: $0) }
}

func appDefaults(_ identifier: String) -> UserDefaults {
    (appBundle === Bundle.main ? UserDefaults.standard : UserDefaults(suiteName: identifier)) ?? .standard
}

/// Runs a bundled script with the app's environment, forwards its output, and exits with its status.
@MainActor func runScript(_ paths: KouPaths, _ config: RuntimeConfig?, _ arguments: [String],
                          extra: [String: String] = [:], prefix: String = "") -> Never {
    var env = paths.environment(config)
    env.merge(extra) { $1 }
    do {
        try ManagedTask().start(paths: paths, executable: URL(fileURLWithPath: "/bin/bash"),
                                arguments: [paths.resource("zh-voice").path] + arguments, environment: env) { result in
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let error = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
            if !output.isEmpty { print(prefix + output) }
            if !error.isEmpty { FileHandle.standardError.write(Data(((output.isEmpty ? prefix : "") + error + "\n").utf8)) }
            exit(result.code)
        }
    } catch { fail(error.localizedDescription) }
    RunLoop.main.run()
    exit(1)
}

MainActor.assumeIsolated {

let args = Array(CommandLine.arguments.dropFirst())
let identifier = appBundle.bundleIdentifier ?? "io.github.sypsyp97.Kou"

// LaunchServices and debuggers may pass flags such as -psn_… or -NSDocumentRevisionsDebugMode.
let command = args.first.flatMap { $0.hasPrefix("-") && !["--transcribe", "-h", "--help", "-v", "--version"].contains($0) ? nil : $0 }

switch command {
case nil:
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        .filter { $0.processIdentifier != getpid() }
    if !others.isEmpty {
        DistributedNotificationCenter.default().postNotificationName(NSNotification.Name("KouShowSettings"), object: nil)
        exit(0)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()

case "version", "-v", "--version":
    let version = appBundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    let build = appBundle.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    print("Kou \(version) (\(build))")
    exit(0)

case "transcribe", "--transcribe":
    guard args.count == 2 else { fail(L("用法：kou transcribe <音频文件>", "usage: kou transcribe <audio-file>"), code: 64) }
    do {
        let paths = try KouPaths()
        guard let config = loadConfig(paths) else { fail(L("尚未下载语音识别模型，请先打开 Kou 完成设置。", "Speech model not downloaded. Open Kou to finish setup.")) }
        runScript(paths, config, [args[1]])
    } catch { fail(error.localizedDescription) }

case "status":
    do {
        let paths = try KouPaths()
        let config = loadConfig(paths)
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != getpid() }.isEmpty
        let defaults = appDefaults(identifier)
        let prefs = ShortcutPreferences.load(from: defaults)
        let micUID = defaults.string(forKey: "inputDeviceUID") ?? ""
        let micName: String = {
            if micUID.isEmpty { return L("跟随系统（\(AudioInputCatalog.defaultInputDeviceName())）", "System Default (\(AudioInputCatalog.defaultInputDeviceName()))") }
            return AudioInputCatalog.availableDevices().first(where: { $0.uid == micUID })?.name ?? micUID
        }()
        let modeLabel: String = {
            switch prefs.triggerMode {
            case .smart: return L("智能", "smart")
            case .toggle: return L("切换", "toggle")
            case .hold: return L("按住", "hold")
            }
        }()
        let terms = (try? String(contentsOf: paths.terms, encoding: .utf8)).map(countTerms) ?? 0
        print(L("Kou     ", "Kou        ") + (running ? L("运行中", "running") : L("未运行", "not running")))
        print(L("听写    ", "Dictation  ") + (defaults.bool(forKey: "enabled") ? L("已启用", "on") : L("已关闭", "off")))
        print(L("快捷键  ", "Shortcut   ") + "\(prefs.primaryDisplayString) (\(modeLabel))")
        print(L("麦克风  ", "Microphone ") + micName)
        print(L("模型    ", "Model      ") + (config.flatMap { ModelOption(rawValue: $0.profile)?.name } ?? L("尚未下载", "not downloaded")))
        print(L("词汇    \(terms) 个词", "Vocabulary \(terms) terms"))
        guard config != nil, running else { exit(0) }
        if let pong = probeHealthSocket(baseSocketPath: paths.socket.path, timeoutSeconds: 2.0) {
            print(L("服务    ", "Service    ") + "healthy: \(pong)")
            exit(0)
        } else {
            FileHandle.standardError.write(Data((L("服务    unhealthy: 未收到 PONG", "Service    unhealthy: no PONG response") + "\n").utf8))
            exit(1)
        }
    } catch { fail(error.localizedDescription) }

case "doctor":
    do {
        let paths = try KouPaths()
        let config = loadConfig(paths)
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != getpid() }.isEmpty
        let devices = AudioInputCatalog.availableDevices()
        func statusLine(_ tag: String, _ label: String, _ detail: String) -> String {
            let t = tag.padding(toLength: 5, withPad: " ", startingAt: 0)
            let l = label.padding(toLength: 14, withPad: " ", startingAt: 0)
            return "\(t) \(l) \(detail)"
        }
        print(statusLine(running ? "ok" : "warn", "app",
                         running ? L("Kou 正在运行", "Kou is running") : L("Kou 未运行", "Kou is not running")))
        print(statusLine(devices.isEmpty ? "FAIL" : "ok", "microphone",
                         devices.isEmpty ? L("未检测到输入设备", "No audio input device found") : AudioInputCatalog.defaultInputDeviceName()))
        guard let config else {
            print(statusLine("FAIL", "runtime", L("尚未配置模型（请先打开 Kou）", "Model not configured (open Kou first)")))
            exit(1)
        }
        runScript(paths, config, ["--doctor"])
    } catch { fail(error.localizedDescription) }

case "stats":
    do {
        let paths = try KouPaths()
        guard let raw = try? String(contentsOf: paths.metrics, encoding: .utf8), !raw.isEmpty else {
            print(L("暂无统计记录。", "No metrics recorded yet."))
            exit(0)
        }
        let s = MetricsSummary.parse(raw)
        print(L("记录轮次  ", "Turns      ") + "\(s.totalTurns) (ok \(s.okCount), gated \(s.gatedCount), empty \(s.emptyCount), echo \(s.echoDroppedCount))")
        if let med = s.medianAsrMs, let p90 = s.p90AsrMs {
            print(L("识别耗时  ", "ASR speed  ") + "p50 \(med) ms · p90 \(p90) ms")
        }
        if let aud = s.medianAudioMs {
            print(L("语音时长  ", "Audio len  ") + String(format: "p50 %.1f s", Double(aud) / 1000.0))
        }
        print(L("累计输出  ", "Total text ") + L("\(s.totalChars) 字", "\(s.totalChars) chars"))
        exit(0)
    } catch { fail(error.localizedDescription) }

case "terms":
    do {
        let paths = try KouPaths()
        let raw = (try? String(contentsOf: paths.terms, encoding: .utf8)) ?? ""
        if args.count == 1 {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-t", paths.terms.path]
            try open.run(); open.waitUntilExit()
            print(paths.terms.path)
            exit(0)
        }
        switch args[1] {
        case "list":
            let doc = TermsDocument(rawText: raw)
            for term in doc.terms { print(term) }
            FileHandle.standardError.write(Data((L("共 \(doc.count) 个词", "\(doc.count) terms") + "\n").utf8))
            exit(0)
        case "add":
            guard args.count >= 3 else { fail(L("用法：kou terms add <词>…", "usage: kou terms add <term>..."), code: 64) }
            var doc = TermsDocument(rawText: raw)
            var added: [String] = []
            for item in args.dropFirst(2) {
                let res = doc.adding(item)
                doc = res.document
                if let term = res.added { added.append(term) }
            }
            if !added.isEmpty {
                try Data(doc.rawText.utf8).write(to: paths.terms, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.terms.path)
                try? FileManager.default.removeItem(at: paths.cache.appendingPathComponent("terms.cache"))
                print(L("已添加 \(added.count) 个词：\(added.joined(separator: ", "))", "Added \(added.count): \(added.joined(separator: ", "))"))
            } else {
                print(L("未新增（词条已存在或为空）。", "Nothing added (already present or empty)."))
            }
            exit(0)
        case "remove", "rm":
            guard args.count == 3 else { fail(L("用法：kou terms remove <词>", "usage: kou terms remove <term>"), code: 64) }
            let res = TermsDocument(rawText: raw).removing(args[2])
            if res.removed {
                try Data(res.document.rawText.utf8).write(to: paths.terms, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.terms.path)
                try? FileManager.default.removeItem(at: paths.cache.appendingPathComponent("terms.cache"))
                print(L("已移除：\(args[2])", "Removed: \(args[2])"))
            } else {
                fail(L("词汇表中未找到「\(args[2])」", "Term not found: \(args[2])"))
            }
            exit(0)
        default:
            fail(L("用法：kou terms [list | add <词>… | remove <词>]", "usage: kou terms [list | add <term>... | remove <term>]"), code: 64)
        }
    } catch { fail(error.localizedDescription) }

case "restart":
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        .filter { $0.processIdentifier != getpid() }.isEmpty
    guard running else { fail(L("Kou 未在运行。", "Kou is not running.")) }
    DistributedNotificationCenter.default().postNotificationName(NSNotification.Name("KouRecoverDaemon"), object: nil)
    print(L("已通知 Kou 重启本地识别服务。", "Requested Kou to restart the local recognition service."))
    exit(0)

case "log":
    do {
        let paths = try KouPaths()
        let text = (try? String(contentsOf: paths.log, encoding: .utf8)) ?? ""
        print(text.split(separator: "\n", omittingEmptySubsequences: false).suffix(40).joined(separator: "\n"))
    } catch { fail(error.localizedDescription) }

case "corpus":
    guard args.count == 2, ["on", "off"].contains(args[1]) else { fail(L("用法：kou corpus on|off", "usage: kou corpus on|off"), code: 64) }
    do {
        let paths = try KouPaths()
        let flag = paths.support.appendingPathComponent("corpus")
        if args[1] == "on" {
            try Data().write(to: flag)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: flag.path)
            let folder = paths.support.appendingPathComponent("corpus-data").path
            print(L("已开启：录音和转写文本保存在 \(folder)", "On. Kou saves recordings and transcripts in \(folder)"))
        } else {
            if FileManager.default.fileExists(atPath: flag.path) { try FileManager.default.removeItem(at: flag) }
            print(L("已关闭：新录音在转写后删除。已保存的内容不会自动删除。", "Off. New recordings are deleted after transcription. Kou keeps saved data until you delete it."))
        }
    } catch { fail(error.localizedDescription) }

case "help", "-h", "--help":
    print(usage, terminator: "")

default:
    FileHandle.standardError.write(Data(usage.utf8)); exit(64)
}
}
