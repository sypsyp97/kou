import AppKit
import CoreAudio
import Darwin
import Foundation
import KouCore

/// Chinese when the user's first preferred language is Chinese, English otherwise.
let prefersChinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
func L(_ chinese: String, _ english: String) -> String { prefersChinese ? chinese : english }

/// The app bundle, also when the binary runs through the `kou` symlink that the cask installs.
let appBundle: Bundle = {
    guard Bundle.main.bundleIdentifier == nil, let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return .main }
    return Bundle(url: executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) ?? .main
}()

/// Sends `PING\n\n` directly over a Unix domain socket without spawning shell or nc processes.
/// Returns the trimmed `PONG ...` payload on success, or nil if unreachable/unhealthy/timed out.
func probeHealthSocket(baseSocketPath: String, timeoutSeconds: Double = 2.0) -> String? {
    let fm = FileManager.default
    let healthPath = baseSocketPath + ".health"
    let targetPath = fm.fileExists(atPath: healthPath) ? healthPath : baseSocketPath
    guard fm.fileExists(atPath: targetPath) else { return nil }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let clamped = max(0.1, timeoutSeconds)
    var tv = timeval(tv_sec: Int(clamped), tv_usec: __darwin_suseconds_t((clamped - floor(clamped)) * 1_000_000))
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(targetPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard pathBytes.count <= maxLen else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, byte) in pathBytes.enumerated() { raw[i] = byte }
        raw[pathBytes.count] = 0
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, addrLen)
        }
    }
    guard connected == 0 else { return nil }

    let request = Array("PING\n\n".utf8)
    let sent = request.withUnsafeBytes { buf in
        Darwin.send(fd, buf.baseAddress, buf.count, 0)
    }
    guard sent == request.count else { return nil }

    var response = Data()
    var chunk = [UInt8](repeating: 0, count: 1024)
    while response.count < 4096 {
        let count = Darwin.recv(fd, &chunk, chunk.count, 0)
        if count <= 0 { break }
        response.append(contentsOf: chunk[0..<count])
        if chunk[0..<count].contains(0x0A) { break }
    }
    let text = String(decoding: response, as: UTF8.self)
    let lastLine = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    guard lastLine.hasPrefix("PONG") else { return nil }
    return lastLine
}

// MARK: - Audio Input Devices

struct AudioInputDevice: Identifiable, Hashable {
    let uid: String
    let name: String
    var id: String { uid }
}

enum AudioInputCatalog {
    static func availableDevices() -> [AudioInputDevice] {
        var propertySize: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propertySize) == noErr,
              propertySize > 0 else { return [] }
        let count = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propertySize, &ids) == noErr else {
            return []
        }
        var results: [AudioInputDevice] = []
        for id in ids {
            guard inputChannelCount(for: id) > 0,
                  let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName) else { continue }
            results.append(AudioInputDevice(uid: uid, name: name))
        }
        return results
    }

    static func defaultInputDeviceName() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0,
              let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) else {
            return L("系统默认", "System Default")
        }
        return name
    }

    private static func inputChannelCount(for device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &cfString) == noErr else { return nil }
        return cfString?.takeRetainedValue() as String?
    }
}

@MainActor final class AudioDeviceMonitor: ObservableObject {
    @Published private(set) var devices: [AudioInputDevice] = []
    @Published private(set) var defaultDeviceName = ""
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var defaultListener: AudioObjectPropertyListenerBlock?

    init() {
        refresh()
        installListeners()
    }

    func refresh() {
        let nextDevices = AudioInputCatalog.availableDevices()
        let nextDefault = AudioInputCatalog.defaultInputDeviceName()
        if devices != nextDevices { devices = nextDevices }
        if defaultDeviceName != nextDefault { defaultDeviceName = nextDefault }
    }

    private func installListeners() {
        let queue = DispatchQueue.main
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        devicesListener = block
        defaultListener = block
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, queue, block)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddr, queue, block)
    }

    deinit {
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if let devicesListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, DispatchQueue.main, devicesListener)
        }
        if let defaultListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddr, DispatchQueue.main, defaultListener)
        }
    }
}

// MARK: - Paths & Config

struct KouPaths {
    let support: URL
    let cache: URL
    let resources: URL
    var recordings: URL { cache.appendingPathComponent("recordings") }
    var socket: URL { cache.appendingPathComponent("asr.sock") }
    var metrics: URL { cache.appendingPathComponent("metrics.log") }
    var terms: URL { support.appendingPathComponent("terms.txt") }
    var runtime: URL { support.appendingPathComponent("runtime.json") }
    var venv: URL { support.appendingPathComponent("python-0.4.4") }
    var python: URL { venv.appendingPathComponent("bin/python3") }
    var log: URL { support.appendingPathComponent("kou.log") }

    init() throws {
        let fm = FileManager.default
        support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true).appendingPathComponent("Kou")
        cache = try fm.url(for: .cachesDirectory, in: .userDomainMask,
                           appropriateFor: nil, create: true).appendingPathComponent("Kou")
        guard let root = appBundle.resourceURL else { throw KouError.message("App resources are missing") }
        resources = root
        try ensureDirectories()
        if !fm.fileExists(atPath: terms.path) {
            try Data("# One term per line. Terms can contain spaces.\n".utf8).write(to: terms)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: terms.path)
        }
    }

    /// Cache cleaners can delete ~/Library/Caches while Kou runs, so capture calls this again.
    func ensureDirectories() throws {
        let fm = FileManager.default
        for url in [support, cache, recordings] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    func resource(_ name: String) -> URL { resources.appendingPathComponent(name) }

    func environment(_ config: RuntimeConfig?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(venv.path)/bin:\(resources.path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HUB_OFFLINE"] = "1"
        env["ZH_VOICE_SOCKET"] = socket.path
        env["ZH_VOICE_MANAGED_DAEMON"] = "1"
        env["ZH_VOICE_IDLE"] = "0"
        env["ZH_VOICE_TERMS"] = terms.path
        env["ZH_VOICE_TERMS_CACHE"] = cache.appendingPathComponent("terms.cache").path
        env["ZH_VOICE_METRICS"] = metrics.path
        env["ZH_VOICE_VAD_BIN"] = resource("zh-voice-audio").path
        env["ZH_VOICE_CORPUS_FLAG"] = support.appendingPathComponent("corpus").path
        env["ZH_VOICE_CORPUS_DIR"] = support.appendingPathComponent("corpus-data").path
        env["TMPDIR"] = recordings.path + "/"
        if let config {
            env["ZH_VOICE_MODEL"] = config.model
            env["ZH_VOICE_MODEL_PATH"] = config.modelPath
            env["ZH_VOICE_ASR_REVISION"] = config.revision
            env["ZH_VOICE_VAD_MODEL_PATH"] = config.vadPath
            env["ZH_VOICE_HANG_CEIL"] = config.profile == "small" ? "150" : "180"
            env["ZH_VOICE_HANG_FACTOR"] = config.profile == "small" ? "2" : "4"
            env["ZH_VOICE_DAEMON_WAIT"] = config.profile == "small" ? "165" : "195"
        }
        return env
    }

    func recordLog(_ message: String) {
        let fm = FileManager.default
        if let size = try? fm.attributesOfItem(atPath: log.path)[.size] as? Int, size > 524288 {
            try? fm.removeItem(at: log.appendingPathExtension("old"))
            try? fm.moveItem(at: log, to: log.appendingPathExtension("old"))
        }
        if !fm.fileExists(atPath: log.path) { fm.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8))
        } catch { NSLog("Kou log write failed: %@", error.localizedDescription) }
    }

    func sweepRecordings() {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil) else { return }
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

enum KouError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

struct RuntimeConfig: Codable {
    let profile: String
    let model: String
    let revision: String
    let modelPath: String
    let vadPath: String
}

struct CommandResult {
    let code: Int32
    let output: String
    let error: String
}

// The C supervisor forwards cancellation to the complete child process group.
final class ManagedTask {
    private static let registryLock = NSLock()
    private static var running: [UUID: ManagedTask] = [:]
    private let id = UUID()
    static var activeCount: Int { registryLock.lock(); defer { registryLock.unlock() }; return running.count }
    let process = Process()
    private let output = Pipe()
    private let error = Pipe()
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    var isRunning: Bool { process.isRunning }

    func start(paths: KouPaths, executable: URL, arguments: [String],
               environment: [String: String], stream: ((String) -> Void)? = nil,
               completion: @escaping (CommandResult) -> Void) throws {
        process.executableURL = paths.resource("kou-run")
        process.arguments = [executable.path] + arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = error
        let readers = DispatchGroup()
        for (pipe, isOutput) in [(output, true), (error, false)] {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { readers.leave() }
                // read(2) returns when any bytes arrive. FileHandle.read(upToCount:) waits for
                // the full count or end of file, which holds back the 30 Hz level lines.
                let descriptor = pipe.fileHandleForReading.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    let data = Data(buffer[0..<count])
                    lock.lock()
                    if isOutput { stdout.append(data); if stdout.count > 1048576 { stdout.removeFirst(stdout.count - 1048576) } }
                    else { stderr.append(data); if stderr.count > 65536 { stderr.removeFirst(stderr.count - 65536) } }
                    lock.unlock()
                    if let stream { DispatchQueue.main.async { stream(String(decoding: data, as: UTF8.self)) } }
                }
            }
        }
        do { try process.run() }
        catch let launchError {
            try? output.fileHandleForWriting.close()
            try? error.fileHandleForWriting.close()
            throw launchError
        }
        Self.registryLock.lock(); Self.running[id] = self; Self.registryLock.unlock()
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            process.waitUntilExit()
            readers.wait()
            lock.lock()
            let result = CommandResult(code: process.terminationStatus,
                                       output: String(decoding: stdout, as: UTF8.self),
                                       error: String(decoding: stderr, as: UTF8.self))
            lock.unlock()
            Self.registryLock.lock(); Self.running[self.id] = nil; Self.registryLock.unlock()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cancel() { if process.isRunning { process.terminate() } }
    func beginCapture() { if process.isRunning { kill(process.processIdentifier, SIGUSR1) } }
}

@MainActor final class RuntimeManager: ObservableObject {
    static let notDownloaded = L("尚未下载语音识别模型", "Speech model not downloaded")
    @Published var status = notDownloaded
    @Published var ready = false
    /// True while a setup step runs. `setupTask` is the only source; publish real changes only.
    @Published private(set) var installing = false
    @Published var installProgress: Double?
    @Published var installPhaseDetail = ""
    @Published var missingBrewCommand: String?
    @Published var detail = ""
    let paths: KouPaths
    private(set) var config: RuntimeConfig?
    private var daemon: ManagedTask?
    /// Kou asked the current daemon to stop. Its health replies and exit are not service failures.
    private var daemonRetiring = false
    private var setupTask: ManagedTask? {
        didSet {
            let active = setupTask != nil
            if installing != active { installing = active }
            if !active {
                if installProgress != nil { installProgress = nil }
                if !installPhaseDetail.isEmpty { installPhaseDetail = "" }
            }
        }
    }
    /// Identity of the in-flight AF_UNIX health probe. Cleared on retire/exit/shutdown/recover
    /// so a stale probe reply from an older daemon can never mark its successor ready (Runtime.tla).
    private var healthProbeID: UUID?
    private let healthQueue = DispatchQueue(label: "io.github.sypsyp97.Kou.health", qos: .utility)
    private var healthPollWork: DispatchWorkItem?
    private var stopped = false
    private var startedAt = Date.distantPast
    private var failures = 0
    private var restartAt = Date.distantPast
    private var setupLineBuffer = ""

    init(paths: KouPaths) { self.paths = paths }

    static var recommendedProfile: String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
        return String(cString: bytes).hasPrefix("Apple M1") ? "small" : "large"
    }

    func load() {
        stopped = false
        missingBrewCommand = nil
        do {
            let data = try Data(contentsOf: paths.runtime)
            let loaded = try JSONDecoder().decode(RuntimeConfig.self, from: data)
            guard ["small", "large"].contains(loaded.profile),
                  FileManager.default.isExecutableFile(atPath: paths.python.path),
                  FileManager.default.fileExists(atPath: loaded.modelPath + "/config.json"),
                  FileManager.default.fileExists(atPath: loaded.vadPath + "/model.mil") else {
                throw KouError.message(L("运行环境不完整，请重新下载模型", "Setup is incomplete. Download the model again."))
            }
            config = loaded
            startDaemon()
        } catch { config = nil; ready = false; status = Self.notDownloaded }
        scheduleNextHealthCheck(delay: 0.25)
    }

    private func scheduleNextHealthCheck(delay: TimeInterval) {
        healthPollWork?.cancel()
        guard !stopped else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.checkHealth()
            // Fast 0.25s checks while warming up or recovering; quiet 5s checks once ready.
            let nextDelay: TimeInterval = (self.ready && self.daemon != nil) ? 5.0 : 0.25
            self.scheduleNextHealthCheck(delay: nextDelay)
        }
        healthPollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func install(profile: String) {
        guard !installing else { return }
        missingBrewCommand = nil
        guard let uv = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv"].first(where: FileManager.default.isExecutableFile) else {
            missingBrewCommand = "brew install uv opencc"
            status = L("缺少组件 uv，请在终端运行：brew install uv opencc", "Missing uv. In Terminal, run: brew install uv opencc")
            return
        }
        guard ["/opt/homebrew/bin/opencc", "/usr/local/bin/opencc"].contains(where: FileManager.default.isExecutableFile) else {
            missingBrewCommand = "brew install opencc"
            status = L("缺少组件 OpenCC，请在终端运行：brew install opencc", "Missing OpenCC. In Terminal, run: brew install opencc")
            return
        }
        shutdown()
        stopped = false
        setupLineBuffer = ""
        installProgress = 0.04
        installPhaseDetail = L("正在创建 Python 环境…", "Creating Python environment…")
        status = L("正在准备运行环境（1/3）…", "Preparing the runtime (1/3)…")
        detail = L("首次使用需要联网下载运行环境和模型。之后听写完全离线。", "The first setup downloads the runtime and model. After that, dictation works offline.")
        var env = paths.environment(nil)
        env["HF_HUB_OFFLINE"] = "0"
        runSetup(URL(fileURLWithPath: uv), ["venv", "--python", "3.13", "--managed-python", "--allow-existing", paths.venv.path], env: env, baseProgress: 0.04, spanProgress: 0.11) { [weak self] in
            guard let self else { return }
            self.installProgress = 0.15
            self.installPhaseDetail = L("正在安装 MLX 推理组件…", "Installing MLX components…")
            self.status = L("正在安装识别组件（2/3）…", "Installing components (2/3)…")
            self.runSetup(URL(fileURLWithPath: uv), ["pip", "sync", "--python", self.paths.python.path, self.paths.resource("requirements.txt").path], env: env, baseProgress: 0.15, spanProgress: 0.20) {
                self.installProgress = 0.35
                self.installPhaseDetail = L("正在连接模型仓库…", "Connecting to model hub…")
                self.status = L("正在下载语音识别模型（3/3）…", "Downloading the speech model (3/3)…")
                self.runSetup(self.paths.python, [self.paths.resource("provision.py").path,
                                                 self.paths.resource("models.json").path, profile,
                                                 self.paths.runtime.path], env: env, baseProgress: 0.35, spanProgress: 0.65) {
                    self.installProgress = 1.0
                    self.setupTask = nil
                    self.load()
                }
            }
        }
    }

    private func runSetup(_ executable: URL, _ args: [String], env: [String: String],
                          baseProgress: Double, spanProgress: Double, next: @escaping () -> Void) {
        let task = ManagedTask()
        setupTask = task
        setupLineBuffer = ""
        do {
            try task.start(paths: paths, executable: executable, arguments: args, environment: env,
                           stream: { [weak self] text in
                guard let self, self.setupTask === task else { return }
                self.detail = String((self.detail + text).suffix(6000))
                self.consumeSetupStream(text, base: baseProgress, span: spanProgress)
            }) { [weak self, weak task] result in
                guard let self, let task, self.setupTask === task else { return }
                // On success the next step replaces setupTask, so `installing` stays true between steps.
                if result.code == 0 { next() }
                else {
                    self.setupTask = nil
                    self.status = L("下载失败，请检查网络后重试", "Download failed. Check your connection and try again.")
                    self.detail = String((result.error + result.output).suffix(6000))
                    self.paths.recordLog("Setup failed: \(result.code)")
                }
            }
        } catch { setupTask = nil; status = L("下载失败：\(error.localizedDescription)", "Download failed: \(error.localizedDescription)") }
    }

    private func consumeSetupStream(_ chunk: String, base: Double, span: Double) {
        setupLineBuffer += chunk
        if setupLineBuffer.count > 4096 { setupLineBuffer = String(setupLineBuffer.suffix(512)) }
        while let nl = setupLineBuffer.firstIndex(of: "\n") {
            let line = String(setupLineBuffer[..<nl])
            setupLineBuffer.removeSubrange(...nl)
            if let update = SetupProgressUpdate.parse(line: line) {
                let mapped = min(1.0, max(base, base + span * update.fraction))
                if installProgress == nil || mapped >= (installProgress ?? 0) {
                    installProgress = mapped
                }
                if !update.detail.isEmpty && update.detail != "ready" {
                    installPhaseDetail = update.detail
                }
            }
        }
    }

    private func startDaemon() {
        guard !stopped, !installing, let config, daemon == nil, Date() >= restartAt else { return }
        ready = false
        status = L("正在加载模型…", "Loading the model…")
        startedAt = Date()
        let task = ManagedTask()
        daemon = task
        daemonRetiring = false
        do {
            try task.start(paths: paths, executable: paths.python,
                           arguments: [paths.resource("zh-voice-daemon").path], environment: paths.environment(config)) { [weak self, weak task] result in
                guard let self, let task, self.daemon === task else { return }
                self.daemon = nil
                self.ready = false
                // A probe that this instance answered must not mark its successor ready.
                self.healthProbeID = nil
                let requested = self.daemonRetiring
                self.daemonRetiring = false
                guard !self.stopped else { return }
                if requested {
                    self.restartAt = .distantPast
                    self.startDaemon()
                    self.scheduleNextHealthCheck(delay: 0.25)
                    return
                }
                self.failures += 1
                self.restartAt = Date().addingTimeInterval(min(30, pow(2, Double(min(self.failures, 5)))))
                self.status = L("识别服务已停止，正在重启…", "Recognition service stopped. Restarting…")
                self.detail = String(result.error.suffix(2000))
                self.paths.recordLog("Daemon exited: \(result.code); \(String(result.error.suffix(500)))")
                self.scheduleNextHealthCheck(delay: 0.5)
            }
        } catch {
            daemon = nil; status = L("无法启动识别服务：\(error.localizedDescription)", "Couldn’t start the recognition service: \(error.localizedDescription)")
            restartAt = Date().addingTimeInterval(10)
        }
    }

    func checkHealth() {
        guard !stopped, !installing, let config else { return }
        guard daemon != nil else { startDaemon(); return }
        guard healthProbeID == nil, !daemonRetiring else { return }
        let probeID = UUID()
        healthProbeID = probeID
        let socketPath = paths.socket.path
        let expectedRevision = config.revision
        let expectedModel = config.model
        let profileName = config.profile == "small" ? "0.6B" : "1.7B"
        healthQueue.async { [weak self] in
            let reply = probeHealthSocket(baseSocketPath: socketPath, timeoutSeconds: 2.0)
            Task { @MainActor [weak self] in
                guard let self, self.healthProbeID == probeID else { return }
                self.healthProbeID = nil
                guard !self.stopped, !self.installing, self.daemon != nil, !self.daemonRetiring else { return }
                let valid = reply.map {
                    $0.contains("rev=\(expectedRevision)") && $0.contains("tok=pinned") && $0.contains(expectedModel)
                } ?? false
                let wasReady = self.ready
                if self.ready != valid { self.ready = valid }
                if valid {
                    let nextStatus = L("已就绪 · Qwen3-ASR \(profileName)", "Ready · Qwen3-ASR \(profileName)")
                    if self.status != nextStatus { self.status = nextStatus }
                    self.failures = 0
                } else if wasReady && !FileManager.default.fileExists(atPath: socketPath) {
                    // Cache cleaner wiped ~/Library/Caches/Kou while daemon was healthy: recover promptly.
                    self.status = L("识别服务连接丢失，正在重启…", "Recognition service disconnected. Restarting…")
                    self.daemon?.cancel()
                } else if Date().timeIntervalSince(self.startedAt) > 190 {
                    self.status = L("识别服务无响应，正在重启…", "Recognition service isn’t responding. Restarting…")
                    self.daemon?.cancel()  // An unresponsive service is a failure; keep the backoff.
                }
            }
        }
    }

    func shutdown() {
        stopped = true; ready = false
        healthPollWork?.cancel(); healthPollWork = nil
        setupTask?.cancel(); setupTask = nil
        healthProbeID = nil
        stopDaemon()
    }

    private func stopDaemon() {
        guard let daemon else { return }
        daemonRetiring = true
        daemon.cancel()
    }

    func recover() {
        ready = false
        status = L("正在重启识别服务…", "Restarting the recognition service…")
        healthProbeID = nil
        if daemon != nil { stopDaemon() }
        else { restartAt = .distantPast; startDaemon() }
        scheduleNextHealthCheck(delay: 0.25)
    }
}
