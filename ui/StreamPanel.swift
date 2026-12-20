// Goggles Stream — minimal control panel for the Mac → DJI Goggles 3 mirror.
//
// Start / stop the stream with one button, watch the live sender numbers, edit
// the few knobs that matter.  All the real work stays in mirror.sh and
// maccap_vt; this window only runs them and reads their state back.
//
// Build:  ./build.sh   (creates ../GogglesStream.app)

import SwiftUI
import AppKit
import Combine

// MARK: - process helpers

struct ProcResult {
    let code: Int32
    let out: String
    let timedOut: Bool
}

enum Shell {
    static let pathEnv = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static func run(_ command: String, cwd: URL, env extra: [String: String] = [:],
                    timeout: TimeInterval = 60) async -> ProcResult {
        await withCheckedContinuation { (cont: CheckedContinuation<ProcResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = ["-c", command]
                process.currentDirectoryURL = cwd
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = Shell.pathEnv
                for (key, value) in extra { env[key] = value }
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    cont.resume(returning: ProcResult(code: -1,
                                                      out: "не удалось запустить: \(error.localizedDescription)",
                                                      timedOut: false))
                    return
                }
                var data = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    data = pipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let deadline = Date().addingTimeInterval(timeout)
                while process.isRunning && Date() < deadline { usleep(15_000) }
                var timedOut = false
                if process.isRunning {
                    timedOut = true
                    process.terminate()
                    usleep(150_000)
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                process.waitUntilExit()
                group.wait()
                cont.resume(returning: ProcResult(code: process.terminationStatus,
                                                  out: String(decoding: data, as: UTF8.self),
                                                  timedOut: timedOut))
            }
        }
    }

    static func tail(_ url: URL, bytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil else { return nil }
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func lastSenderLine(_ url: URL) -> String? {
        guard let text = tail(url, bytes: 32_768) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if let line = lines.last(where: { $0.hasPrefix("maccap_vt:") }) { return String(line) }
        return lines.last.map(String.init)
    }
}

// MARK: - locations

enum Locations {
    static var home: URL { URL(fileURLWithPath: NSHomeDirectory()) }

    static var logDir: URL {
        home.appendingPathComponent("Library/Logs/GogglesStream", isDirectory: true)
    }

    static var projectDir: URL {
        let saved = UserDefaults.standard.string(forKey: "projectDir") ?? ""
        if !saved.isEmpty { return URL(fileURLWithPath: saved, isDirectory: true) }
        let besideBundle = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: besideBundle.appendingPathComponent("mirror.sh").path) {
            return besideBundle
        }
        // Default clone location (git clone ... ~/SIMG3). Pick another folder
        // in the app (saved as projectDir) if it lives elsewhere.
        return home.appendingPathComponent("SIMG3", isDirectory: true)
    }

    static var logCandidates: [URL] {
        var list: [URL] = [logDir.appendingPathComponent("maccap.log")]
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
        list.append(URL(fileURLWithPath: tmp).appendingPathComponent("g3mirror/maccap.log"))
        list.append(URL(fileURLWithPath: "/tmp/g3mirror/maccap.log"))
        return list
    }

    static var activeLog: URL? {
        let fm = FileManager.default
        let existing = logCandidates.filter { fm.fileExists(atPath: $0.path) }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return existing.max(by: { modified($0) < modified($1) })
    }
}

// MARK: - metrics

struct StreamMetrics {
    var elapsed = 0
    var cap = 0.0
    var enc = 0.0
    var uniq = 0.0
    var latency = 0.0
    var mbps = 0.0
    var paceHits = 0
    var paceTicks = 0
    var repeats = 0
    var fallbacks = 0
    var dropped = 0

    static func groups(_ pattern: String, in string: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = string as NSString
        guard let match = regex.firstMatch(in: string, range: NSRange(location: 0, length: ns.length)) else {
            return []
        }
        var out: [String] = []
        for index in 1..<match.numberOfRanges {
            if let range = Range(match.range(at: index), in: string) {
                out.append(String(string[range]))
            } else {
                out.append("")
            }
        }
        return out
    }

    static func parse(_ line: String) -> StreamMetrics? {
        guard line.contains("maccap_vt:") else { return nil }
        var metrics = StreamMetrics()
        if let value = groups("t=(\\d+)s", in: line).first, let number = Int(value) { metrics.elapsed = number }
        if let value = groups("cap=([\\d.]+)fps", in: line).first, let number = Double(value) { metrics.cap = number }
        if let value = groups("enc=([\\d.]+)fps", in: line).first, let number = Double(value) { metrics.enc = number }
        if let value = groups("uniq=([\\d.]+)fps", in: line).first, let number = Double(value) { metrics.uniq = number }
        if let value = groups("lat=([\\d.]+)/", in: line).first, let number = Double(value) { metrics.latency = number }
        if let value = groups("bitrate=([\\d.]+)Mbps", in: line).first, let number = Double(value) { metrics.mbps = number }
        let pace = groups("pace=(\\d+)/(\\d+)", in: line)
        if pace.count == 2 {
            metrics.paceHits = Int(pace[0]) ?? 0
            metrics.paceTicks = Int(pace[1]) ?? 0
        }
        if let value = groups(" rep=(\\d+)", in: line).first, let number = Int(value) { metrics.repeats = number }
        if let value = groups(" fb=(\\d+)", in: line).first, let number = Int(value) { metrics.fallbacks = number }
        let drops = groups("dropped\\[pace=(\\d+) busy=(\\d+) enc=(\\d+) err=(\\d+) io=(\\d+)\\]", in: line)
        if drops.count == 5 {
            metrics.dropped = drops.compactMap { Int($0) }.reduce(0, +)
        }
        return metrics
    }
}

// MARK: - model

enum CaptureSource: String, CaseIterable, Identifiable {
    case display
    case window

    var id: String { rawValue }
    var title: String { self == .display ? "Экран" : "Окно" }
}

/// Wire codec for the stream.  H.264 is the long-tested default; H.265 gives
/// the same picture at a lower bitrate (or a cleaner one at the same bitrate)
/// and uses less CPU in the goggles, but needs the HEVC-capable receiver and
/// macOS hardware HEVC encoder (both present here).
enum StreamCodec: String, CaseIterable, Identifiable {
    case h264 = "avc"
    case h265 = "hevc"

    var id: String { rawValue }
    var title: String { self == .h264 ? "H.264" : "H.265" }
}

@MainActor
final class StreamModel: ObservableObject {
    private let defaults = UserDefaults.standard
    private var tick = 0
    private var refreshing = false

    @Published var senderRunning = false
    @Published var senderPID = 0
    @Published var screenPermission = CGPreflightScreenCaptureAccess()
    @Published var goggles = false
    /// Serial number of the connected DJI Goggles 3, read from the USB product
    /// string ("Goggles3-<serial>").  The adb serial is a different value
    /// (987654321ABCDEF), so it is not a substitute.
    @Published var gogglesSerial: String?
    @Published var receiver = false
    /// Codec the sender actually runs with (read from its start line), which can
    /// differ from the saved preference after a CLI start.
    @Published var runningCodec: StreamCodec?
    @Published var metrics: StreamMetrics?

    /// macOS Game Mode (on while a game runs full screen) throttles the
    /// sender's pacer timer: it wakes ~10 times a second instead of `fps`, the
    /// stream falls back to the capture rate and the picture judders.  The
    /// panel says what to do instead of leaving the numbers unexplained.
    var pacerThrottled: Bool {
        guard senderRunning, fps > 60, let metrics = metrics, metrics.paceTicks > 0 else { return false }
        return Double(metrics.paceTicks) < Double(fps) * 0.5
    }

    /// The source produces fewer new pictures per second than the selected rate:
    /// macOS draws a windowed application 60 times a second even when the game
    /// asks for more, so a higher `fps` only repeats frames and changes nothing
    /// the user can see.  Worth saying out loud instead of leaving the numbers.
    var sourcePacesLower: Bool {
        guard senderRunning, let metrics = metrics, metrics.uniq > 20 else { return false }
        return Double(fps) - metrics.uniq >= 10
    }
    @Published var busy = false
    @Published var busyLabel = ""
    @Published var errorText: String?
    @Published var infoText: String?
    @Published var showLog = false
    @Published var commandLog = ""

    @Published var fps: Int = 100 { didSet { defaults.set(fps, forKey: "fps") } }
    @Published var mbps: Int = 30 { didSet { defaults.set(mbps, forKey: "mbps") } }
    @Published var source: CaptureSource = .display {
        didSet { defaults.set(source.rawValue, forKey: "source") }
    }
    @Published var windowName: String = "Uncrashed" {
        didSet { defaults.set(windowName, forKey: "windowName") }
    }
    @Published var keyframe: Int = 30 { didSet { defaults.set(keyframe, forKey: "keyframe") } }
    @Published var codec: StreamCodec = .h264 {
        didSet { defaults.set(codec.rawValue, forKey: "codec") }
    }
    @Published var projectPath: String = "" {
        didSet { defaults.set(projectPath, forKey: "projectDir") }
    }

    init() {
        let defaults = UserDefaults.standard
        _fps = Published(initialValue: defaults.object(forKey: "fps") as? Int ?? 100)
        _mbps = Published(initialValue: defaults.object(forKey: "mbps") as? Int ?? 30)
        _source = Published(initialValue: CaptureSource(rawValue: defaults.string(forKey: "source") ?? "") ?? .display)
        _windowName = Published(initialValue: defaults.string(forKey: "windowName") ?? "Uncrashed")
        _keyframe = Published(initialValue: defaults.object(forKey: "keyframe") as? Int ?? 30)
        _codec = Published(initialValue: StreamCodec(rawValue: defaults.string(forKey: "codec") ?? "") ?? .h264)
        _projectPath = Published(initialValue: defaults.string(forKey: "projectDir") ?? "")
    }

    var projectURL: URL {
        projectPath.isEmpty ? Locations.projectDir : URL(fileURLWithPath: projectPath, isDirectory: true)
    }

    var logURL: URL? { Locations.activeLog }

    // MARK: actions

    func start() async {
        guard !busy else { return }
        screenPermission = CGPreflightScreenCaptureAccess()
        guard screenPermission else {
            requestScreenPermission()
            return
        }
        busy = true
        busyLabel = "Запускаю…"
        errorText = nil
        let command = "./mirror.sh up \(fps) \(mbps)"
        record("$ " + command)
        let result = await Shell.run(command, cwd: projectURL, env: startEnvironment(), timeout: 120)
        record(result.out)
        busy = false
        busyLabel = ""
        if result.timedOut {
            errorText = "Команда не ответила вовремя. Проверь, что очки подключены и разблокированы."
        } else if result.code != 0 || result.out.contains("is not answering") {
            errorText = result.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Команда завершилась с кодом \(result.code)."
                : result.out
        }
        await refresh(force: true)
    }

    func stop() async {
        guard !busy else { return }
        busy = true
        busyLabel = "Останавливаю…"
        errorText = nil
        record("$ ./mirror.sh stop")
        let result = await Shell.run("./mirror.sh stop", cwd: projectURL, timeout: 40)
        record(result.out)
        busy = false
        busyLabel = ""
        if result.code != 0 {
            errorText = result.out.isEmpty ? "Не удалось остановить стрим." : result.out
        }
        await refresh(force: true)
    }

    func restart() async {
        guard !busy else { return }
        busy = true
        busyLabel = "Перезапускаю…"
        errorText = nil
        record("$ ./mirror.sh stop && ./mirror.sh up \(fps) \(mbps)")
        _ = await Shell.run("./mirror.sh stop", cwd: projectURL, timeout: 40)
        let command = "./mirror.sh up \(fps) \(mbps)"
        let result = await Shell.run(command, cwd: projectURL, env: startEnvironment(), timeout: 120)
        record(result.out)
        busy = false
        busyLabel = ""
        if result.code != 0 {
            errorText = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        await refresh(force: true)
    }

    /// Switch the stream to another frame rate and bring it up again, keeping
    /// the panel's one-click flow (used by the Game Mode hint).
    func applyFPS(_ value: Int) async {
        guard !busy, value != fps else { return }
        fps = value
        if senderRunning {
            await restart()
        } else {
            await start()
        }
    }

    func restoreVideo() async {
        guard !busy else { return }
        busy = true
        busyLabel = "Возвращаю картинку…"
        record("$ ./mirror.sh video")
        let result = await Shell.run("./mirror.sh video", cwd: projectURL, timeout: 60)
        record(result.out)
        busy = false
        busyLabel = ""
        if result.code != 0 { errorText = result.out }
        await refresh(force: true)
    }

    // MARK: screen-recording permission

    func checkPermissionOnLaunch() {
        screenPermission = CGPreflightScreenCaptureAccess()
        if !screenPermission {
            // Registers the app in System Settings → Privacy → Screen Recording
            // and shows the one-time system prompt.
            _ = CGRequestScreenCaptureAccess()
        }
    }

    func requestScreenPermission() {
        screenPermission = CGPreflightScreenCaptureAccess()
        if !screenPermission {
            _ = CGRequestScreenCaptureAccess()
        }
        openScreenSettings()
    }

    func openScreenSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    func relaunch() {
        let bundle = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open -n \"\(bundle)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    func copyDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(diagnostics, forType: .string)
        infoText = "Диагностика скопирована в буфер обмена."
    }

    var diagnostics: String {
        var lines: [String] = []
        lines.append("Goggles Stream 1.0")
        lines.append("проект: \(projectURL.path)")
        lines.append("лог: \(logURL?.path ?? "—")")
        lines.append("отправитель: \(senderRunning ? "pid \(senderPID)" : "остановлен")")
        lines.append("очки: \(goggles ? "adb на связи" : "нет adb"), приёмник: \(receiver ? "работает" : "не запущен")")
        lines.append("серийный номер: \(gogglesSerial ?? "не определён")")
        lines.append("кодек в работе: \((runningCodec ?? .h264).rawValue)")
        lines.append("настройки: fps=\(fps) bitrate=\(mbps)Mbps codec=\(codec.rawValue) keyframe=\(keyframe)s " +
                     "source=\(source.rawValue) window=\(windowName)")
        if let metrics {
            let line = String(format: "метрики: enc=%.1f new=%.1f cap=%.1f lat=%.1fms %.1fMbps " +
                              "pace=%d/%d rep=%d fb=%d dropped=%d",
                              metrics.enc, metrics.uniq, metrics.cap, metrics.latency, metrics.mbps,
                              metrics.paceHits, metrics.paceTicks, metrics.repeats,
                              metrics.fallbacks, metrics.dropped)
            lines.append(line)
        }
        if !commandLog.isEmpty {
            lines.append("--- последние команды ---")
            lines.append(String(commandLog.suffix(4000)))
        }
        return lines.joined(separator: "\n")
    }

    private func startEnvironment() -> [String: String] {
        var env = ["MIRROR_LOGDIR": Locations.logDir.path, "MIRROR_KEYFRAME": "\(keyframe)",
                   "MIRROR_CODEC": codec.rawValue]
        if source == .window {
            let name = windowName.trimmingCharacters(in: .whitespacesAndNewlines)
            env["MIRROR_WINDOW"] = name.isEmpty ? "Uncrashed" : name
        }
        return env
    }

    private func record(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        commandLog += "[\(stamp)] \(trimmed)\n"
        if commandLog.count > 24_000 { commandLog = String(commandLog.suffix(12_000)) }
    }

    // MARK: polling

    func refresh(force: Bool = false) async {
        if refreshing { return }
        refreshing = true
        defer { refreshing = false }
        tick += 1

        let cwd = projectURL
        screenPermission = CGPreflightScreenCaptureAccess()
        let pgrep = await Shell.run("pgrep -f '[m]accap_vt' | head -1", cwd: cwd, timeout: 5)
        let pidText = pgrep.out.trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = Int(pidText) ?? 0
        senderRunning = pid > 0
        senderPID = pid

        if let url = logURL, let line = Shell.lastSenderLine(url) {
            metrics = StreamMetrics.parse(line)
        } else if !senderRunning {
            metrics = nil
        }

        if let url = logURL, let tail = Shell.tail(url, bytes: 65_536),
           let range = tail.range(of: "codec=", options: .backwards) {
            let raw = tail[range.upperBound...].prefix(while: { $0.isASCII && $0.isLetter })
            runningCodec = StreamCodec(rawValue: String(raw))
        } else if !senderRunning {
            runningCodec = nil
        }

        if tick % 4 == 0 || force {
            let adb = await Shell.run("adb -s 987654321ABCDEF shell 'echo ok; pidof g3live' 2>/dev/null",
                                      cwd: cwd, timeout: 8)
            goggles = adb.out.contains("ok")
            let lines = adb.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            receiver = lines.dropFirst().contains { Int($0) != nil }

            // The goggles' own serial number, from the USB product string
            // ("Goggles3_<serial>").  Over adb, getprop ro.serialno is
            // empty on this firmware, so the USB descriptor is the source.
            let usb = await Shell.run(
                "ioreg -p IOUSB -w0 -l 2>/dev/null | grep -m1 -o 'Goggles3[-_][A-Za-z0-9]*' | sed 's/^Goggles3[-_]//'",
                cwd: cwd, timeout: 5)
            let serial = usb.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !serial.isEmpty { gogglesSerial = serial }
        }
    }
}

// MARK: - app

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct GogglesStreamApp: App {
    @StateObject private var model = StreamModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Goggles Stream") {
            ContentView(model: model)
                .frame(minWidth: 980, minHeight: 620)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1060, height: 700)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

// MARK: - main view

struct ContentView: View {
    @ObservedObject var model: StreamModel
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            StreamCard(model: model)
                .frame(maxWidth: 470)
            SettingsPane(model: model)
        }
        .padding(EdgeInsets(top: 34, leading: 18, bottom: 18, trailing: 18))
        .onAppear {
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
            Task { await model.refresh(force: true) }
            model.checkPermissionOnLaunch()
        }
        .onReceive(timer) { _ in Task { await model.refresh() } }
        .sheet(isPresented: $model.showLog) { LogSheet(url: model.logURL) }
        .alert("Не получилось", isPresented: Binding(get: { model.errorText != nil },
                                                    set: { if !$0 { model.errorText = nil } })) {
            Button("OK", role: .cancel) { model.errorText = nil }
        } message: {
            Text(model.errorText ?? "")
        }
        .alert("Готово", isPresented: Binding(get: { model.infoText != nil },
                                             set: { if !$0 { model.infoText = nil } })) {
            Button("OK", role: .cancel) { model.infoText = nil }
        } message: {
            Text(model.infoText ?? "")
        }
    }
}

// MARK: - left card

struct StreamCard: View {
    @ObservedObject var model: StreamModel
    @State private var showHelp = false
    @State private var serialCopied = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 16)
            Illustration(running: model.senderRunning)
            Spacer(minLength: 18)
            statusBlock
            Spacer(minLength: 18)
            actionBlock
            Spacer(minLength: 14)
            Divider().opacity(0.5)
            chipsRow
                .padding(.top, 12)
        }
        .padding(22)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07))
        )
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "eyeglasses")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: 1) {
                Text("Goggles Stream")
                    .font(.system(size: 14, weight: .semibold))
                if let serial = model.gogglesSerial {
                    HStack(spacing: 4) {
                        Text("DJI Goggles 3 · SN \(serial)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(serial, forType: .string)
                            serialCopied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                serialCopied = false
                            }
                        } label: {
                            Image(systemName: serialCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(serialCopied ? Color.green : Color.secondary)
                        .help(serialCopied ? "Скопировано" : "Скопировать серийный номер")
                        .accessibilityLabel("Скопировать серийный номер")
                    }
                }
            }
            Spacer()
            Button { showHelp.toggle() } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                helpContent
            }
        }
    }

    private var helpContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Что делает кнопка").font(.headline)
            Text("1. Проверяет связь с очками по USB (adb).").font(.callout)
            Text("2. Запускает приёмник в очках и проброс порта.").font(.callout)
            Text("3. Поднимает отправитель: захват экрана → H.264/H.265 → USB.").font(.callout)
            Text("4. Держит UI-слой очков прозрачным — виден только стрим.").font(.callout)
            Text("«Остановить стрим» гасит всё это.").font(.callout).foregroundStyle(.secondary)
            Divider().padding(.vertical, 2)
            Text("Почему кадры ниже 100").font(.headline)
            Text("Панель очков обновляется 100.079 раза в секунду, и ровный ритм выходит, когда частота кадров её делит: 100 fps — один кадр на развёртку (1:1), 50 fps — один на две (2:1). 60 fps на такой панели ложится как 5:3: кадры держатся то одну развёртку, то две, и в панораме виден лёгкий ритм.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("Окно macOS обновляет 60 раз в секунду, поэтому в оконном режиме поток повторяет те же 60 картинок, и 100 fps ничего не добавляют. Строка «новых ~60» в состоянии показывает именно это; больше 60 новых кадров приходит только из игры на весь экран (но там ресемпл 2704×1756 → 1920×1080).")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("Если хочется ровнее при меньшей нагрузке — 50 fps и в панели, и в игре: ровно две развёртки на кадр.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("Ещё 100 fps доезжают до глаз на ~9 мс быстрее, чем 60: очередь кадров в очках считается в кадрах, а кадр на 100 fps короче. Плавность при этом та же — новых картинок столько, сколько отдаёт игра.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 2)
            Text("Game Mode").font(.headline)
            Text("Игра на весь экран включает Game Mode, и macOS душит таймеры фоновых программ: пейсер просыпается реже, картинка дёргается. Оранжевая плашка появляется, когда панель замечает задушенный пейсер; в оконном режиме Game Mode не включается.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 320)
    }

    private var statusBlock: some View {
        VStack(spacing: 7) {
            Text(model.senderRunning ? "Стрим в DJI Goggles 3" : "Стрим остановлен")
                .font(.system(size: 25, weight: .bold, design: .rounded))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if model.senderRunning, let metrics = model.metrics {
                Text(metricsLine(metrics))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                if model.sourcePacesLower {
                    Text("на экране ~\(Int(metrics.uniq.rounded())) новых кадров/с — \(model.fps) fps только повторяют их")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 1)
                }
                if model.pacerThrottled {
                    HStack(spacing: 5) {
                        Text("macOS Game Mode душит кадры —")
                        Button("60 fps и перезапустить") { Task { await model.applyFPS(60) } }
                            .buttonStyle(.plain)
                            .underline()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                }
            } else if !model.senderRunning {
                Text("Кнопка поднимет приёмник в очках и отправитель на Mac")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var subtitle: String {
        let source = model.source == .display ? "весь экран" : "окно \(model.windowName)"
        let codec = (model.senderRunning ? model.runningCodec : nil) ?? model.codec
        return "1920 × 1080 · \(codec.title) · \(model.fps) fps · \(model.mbps) Мбит/с · \(source)"
    }

    private func metricsLine(_ metrics: StreamMetrics) -> String {
        String(format: "enc %.1f fps · новых %.1f · %.0f мс · %.1f Мбит/с",
               metrics.enc, metrics.uniq, metrics.latency, metrics.mbps)
    }

    private var permissionBanner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("Нужно разрешение «Запись экрана»")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.orange)
            Text("Включи Goggles Stream в списке «Запись экрана» и нажми «Перезапустить приложение»")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button("Открыть настройки") { model.requestScreenPermission() }
                    .controlSize(.small)
                Button("Перезапустить приложение") { model.relaunch() }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var actionBlock: some View {
        VStack(spacing: 10) {
            if !model.screenPermission && !model.senderRunning {
                permissionBanner
            }
            Button {
                if !model.screenPermission && !model.senderRunning {
                    model.requestScreenPermission()
                } else {
                    Task { model.senderRunning ? await model.stop() : await model.start() }
                }
            } label: {
                HStack(spacing: 8) {
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(buttonTitle)
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 20)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(model.senderRunning ? .red : .accentColor)
            .disabled(model.busy)
            .frame(width: 280)

            HStack(spacing: 12) {
                if model.senderRunning && !model.busy {
                    Button("Перезапустить") { Task { await model.restart() } }
                        .controlSize(.small)
                    Button("Вернуть картинку") { Task { await model.restoreVideo() } }
                        .controlSize(.small)
                }
            }
            .frame(height: 18)
        }
    }

    private var buttonTitle: String {
        if model.busy { return model.busyLabel.isEmpty ? "…" : model.busyLabel }
        if model.senderRunning { return "Остановить стрим" }
        return model.screenPermission ? "Запустить стрим" : "Разрешить запись экрана"
    }

    private var chipsRow: some View {
        HStack(spacing: 0) {
            StatusChip(ok: model.goggles,
                       title: "DJI Goggles 3",
                       detail: model.goggles ? "на связи" : "нет adb")
            Divider().frame(height: 28)
            StatusChip(ok: model.receiver,
                       title: "Приёмник",
                       detail: model.receiver ? "работает" : "остановлен")
            Divider().frame(height: 28)
            StatusChip(ok: model.senderRunning,
                       title: "Отправитель",
                       detail: model.senderRunning ? "pid \(model.senderPID)" : "остановлен")
        }
    }
}

struct StatusChip: View {
    let ok: Bool
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11, weight: .medium))
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }
}

struct Illustration: View {
    let running: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 46, weight: .ultraLight))
            Capsule()
                .fill(running ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.3))
                .frame(width: 56, height: 3)
            Image(systemName: "eyeglasses")
                .font(.system(size: 50, weight: .ultraLight))
        }
        .foregroundStyle(running ? Color.accentColor : Color.secondary.opacity(0.85))
        .frame(height: 92)
    }
}

// MARK: - settings pane

struct SettingsPane: View {
    @ObservedObject var model: StreamModel

    private var locked: Bool { model.senderRunning || model.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Настройки")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if model.senderRunning {
                    Label("чтобы изменить — останови стрим", systemImage: "lock.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Text("Параметры применяются при запуске стрима.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(title: "Изображение") {
                        SettingRow(title: "Частота кадров") {
                            Picker("", selection: $model.fps) {
                                Text("100").tag(100)
                                Text("60").tag(60)
                                Text("50").tag(50)
                                Text("30").tag(30)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        RowDivider()
                        SettingRow(title: "Битрейт") {
                            Picker("", selection: $model.mbps) {
                                Text("16").tag(16)
                                Text("30").tag(30)
                                Text("50").tag(50)
                                Text("80").tag(80)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        RowDivider()
                        HintRow(text: "Панель очков — 100.079 Гц: ровно ложатся 100 fps (1:1) и 50 fps (2:1). " +
                                      "60 ложится как 5:3 — меньше нагрузки, но в панораме заметен ритм.")
                    }

                    SettingsSection(title: "Захват") {
                        SettingRow(title: "Источник") {
                            Picker("", selection: $model.source) {
                                ForEach(CaptureSource.allCases) { source in
                                    Text(source.title).tag(source)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        if model.source == .window {
                            RowDivider()
                            SettingRow(title: "Имя окна") {
                                TextField("Uncrashed", text: $model.windowName)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 190)
                            }
                        }
                        RowDivider()
                        HintRow(text: model.source == .display
                                ? "Экран целиком: стабильно в полноэкранном режиме игры."
                                : "Только окно игры: нет полей, но окно не должно быть прикрыто.")
                    }

                    SettingsSection(title: "Кодирование") {
                        SettingRow(title: "Кодек") {
                            Picker("", selection: $model.codec) {
                                ForEach(StreamCodec.allCases) { codec in
                                    Text(codec.title).tag(codec)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        RowDivider()
                        SettingRow(title: "Ключевой кадр") {
                            Picker("", selection: $model.keyframe) {
                                Text("30 с").tag(30)
                                Text("10 с").tag(10)
                                Text("3 с").tag(3)
                                Text("1 с").tag(1)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 230)
                        }
                        RowDivider()
                        HintRow(text: "H.265 чище в движении при том же битрейте и меньше грузит " +
                                      "декодер очков; H.264 — проверенный запасной путь. " +
                                      "Реже ключевые кадры — меньше рывков, чаще — быстрее " +
                                      "восстановление после сбоя канала.")
                    }
                }
                .disabled(locked)
                .padding(.bottom, 6)
            }

            Divider()

            HStack(spacing: 14) {
                Button("Открыть лог") { model.showLog = true }
                Button("Скопировать диагностику") { model.copyDiagnostics() }
                Spacer()
                Text("1.0 · панель 100.079 Гц")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .controlSize(.small)
        }
    }

}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            VStack(spacing: 0) { content }
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07)))
        }
    }
}

struct SettingRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13))
            Spacer(minLength: 8)
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

struct HintRow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
    }
}

struct RowDivider: View {
    var body: some View {
        Divider().padding(.leading, 14)
    }
}

// MARK: - log sheet

struct LogSheet: View {
    let url: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var text = "…"
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Журнал отправителя").font(.headline)
                Spacer()
                Button("Копировать") { copy() }
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .id("bottom")
                }
                .onChange(of: text) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .frame(width: 760, height: 540)
        .onAppear { load() }
        .onReceive(timer) { _ in load() }
    }

    private func load() {
        guard let url, let tail = Shell.tail(url, bytes: 120_000) else {
            text = "лог не найден"
            return
        }
        text = tail
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
