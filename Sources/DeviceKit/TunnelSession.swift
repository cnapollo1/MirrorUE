import Foundation

/// Spawns MirrorUEEngine (CoreDevice tunnel + DisplayService + HID) and waits
/// until the local control HTTP endpoint is ready.
public final class TunnelSession: @unchecked Sendable {
    public let device: DeviceInfo
    public let httpPort: Int
    public let controlBaseURL: URL
    public private(set) var rsdSession: RsdSession?
    /// Explicit link override ("usb" or "wifi"); nil = env MIRRORUE_TRANSPORT or device connection type.
    public var transportOverride: String?
    private var process: Process?
    private var logPipe: Pipe?
    private let logStateLock = NSLock()
    private var _sawUnsupportedTunnel = false
    private var engineLogTail = ""

    /// True when the engine reported that this device has no no-root
    /// CoreDevice tunnel (iOS < 17.4). Callers can fall back to a different
    /// HID transport instead of retrying the engine.
    public var sawUnsupportedTunnel: Bool {
        logStateLock.lock()
        defer { logStateLock.unlock() }
        return _sawUnsupportedTunnel
    }

    public init(device: DeviceInfo, httpPort: Int = 8080) {
        self.device = device
        self.httpPort = httpPort
        self.controlBaseURL = URL(string: "http://127.0.0.1:\(httpPort + 1)")!
    }

    /// A candidate may be the engine executable itself or a PyInstaller onedir
    /// bundle directory containing `MirrorUEEngine`.
    private static func resolveExecutable(_ url: URL) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }
        let candidate = isDir.boolValue ? url.appendingPathComponent("MirrorUEEngine") : url
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    public static func resolveEngine() -> URL? {
        if let p = ProcessInfo.processInfo.environment["MIRRORUE_ENGINE"],
           let exe = resolveExecutable(URL(fileURLWithPath: p)) {
            return exe
        }
        var candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MirrorUEEngine"),
        ]
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(exeDir.appendingPathComponent("MirrorUEEngine"))
            var dir = exeDir
            for _ in 0..<10 {
                candidates.append(dir.appendingPathComponent("bin/MirrorUEEngine"))
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("bin/MirrorUEEngine"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("bin/MirrorUEEngine"))
        for c in candidates {
            if let exe = resolveExecutable(c) { return exe }
        }
        return nil
    }

    public func start() throws {
        guard let engine = Self.resolveEngine() else {
            throw TunnelError.missingEngine
        }
        // Only kill orphan engine daemons on httpPort+1, never kill current app PID on httpPort
        _ = shell("lsof -tiTCP:\(httpPort + 1) -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null")

        let forcedTransport = transportOverride?.lowercased()
            ?? ProcessInfo.processInfo.environment["MIRRORUE_TRANSPORT"]?.lowercased()
        let transport: String
        if forcedTransport == "wifi" || forcedTransport == "usb" {
            transport = forcedTransport!
        } else {
            transport = device.connectionType == "USB" ? "usb" : "wifi"
        }
        let p = Process()
        let isScript = engine.pathExtension == "py" || engine.pathExtension == "sh" || isShebang(engine)
        if isScript {
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [engine.path,
                           "--udid", device.udid,
                           "--transport", transport,
                           "--http-port", "\(httpPort + 1)"]
        } else {
            p.executableURL = engine
            p.arguments = [
                "--udid", device.udid,
                "--transport", transport,
                "--http-port", "\(httpPort + 1)",
            ]
        }
        var env = ProcessInfo.processInfo.environment
        env["MIRRORUE_NATIVE"] = "1"
        env["MIRRORUE_VIDEO_TRANSPORT"] = "unix"
        env["MIRRORUE_PUSH"] = env["MIRRORUE_PUSH"] ?? "rgba"
        env["MIRRORUE_RCTL"] = env["MIRRORUE_RCTL"] ?? "1"
        env["MIRRORUE_HID_SOCK"] = InstancePaths.hidSocket(for: httpPort)
        env["MIRRORUE_VIDEO_SOCK"] = InstancePaths.videoSocket(for: httpPort)
        env["MIRRORUE_VIDEO_SHM"] = InstancePaths.videoSHM(for: httpPort)
        env["MIRRORUE_AUDIO_SOCK"] = InstancePaths.audioSocket(for: httpPort)
        env["MIRRORUE_RSD_META"] = InstancePaths.rsdMeta(for: httpPort)
        if transport == "wifi" {
            env["MIRRORUE_DISPLAY_STREAM"] = env["MIRRORUE_DISPLAY_STREAM"] ?? "1"
        }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        logPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                // EOF: the engine exited or closed the pipe. Without clearing
                // the handler, the readability source keeps firing with empty
                // data and spins a CPU core.
                h.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8) {
                fputs(s, stderr)
                self?.recordEngineLog(s)
            }
        }
        try p.run()
        process = p
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.async {
                self?.onProcessExit?(code)
            }
        }
        fputs("TunnelSession engine=\(engine.lastPathComponent) pid=\(p.processIdentifier) udid=\(device.udid)\n", stderr)
    }

    public func waitUntilReady(timeout: TimeInterval = 60) async throws {
        let url = controlBaseURL.appendingPathComponent("status")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let process, !process.isRunning {
                // Let the stderr readability handler receive the final lines
                // (e.g. unsupported-tunnel diagnostics) before callers inspect them.
                try? await Task.sleep(nanoseconds: 150_000_000)
                throw TunnelError.exited(process.terminationStatus)
            }
            do {
                let (_, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    rsdSession = await CoreDeviceBridge.waitForSession(
                        path: InstancePaths.rsdMeta(for: httpPort),
                        timeout: 10
                    )
                    return
                }
            } catch {}
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw TunnelError.timeout
    }

    public func stop() {
        onProcessExit = nil
        logPipe?.fileHandleForReading.readabilityHandler = nil
        if let process, process.isRunning {
            process.terminationHandler = nil
            process.terminate()
            process.waitUntilExit()
        }
        process = nil
    }

    public var isAlive: Bool {
        guard let process else { return false }
        return process.isRunning
    }

    /// Optional callback when the engine process exits unexpectedly.
    public var onProcessExit: ((Int32) -> Void)?

    private func recordEngineLog(_ chunk: String) {
        logStateLock.lock()
        if _sawUnsupportedTunnel {
            logStateLock.unlock()
            return
        }
        engineLogTail += chunk
        if engineLogTail.count > 4096 {
            engineLogTail = String(engineLogTail.suffix(2048))
        }
        let lower = engineLogTail.lowercased()
        if lower.contains("coredeviceproxy unavailable")
            || lower.contains("no-root userspace tunnel unavailable")
            || lower.contains("userspacetunnelunavailableerror")
            || lower.contains("needs ios 17.4") {
            _sawUnsupportedTunnel = true
        }
        logStateLock.unlock()
    }

    deinit { stop() }

    private func isShebang(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let data = fh.readData(ofLength: 2)
        return data == Data([0x23, 0x21])
    }

    @discardableResult
    private func shell(_ cmd: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", cmd]
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
}

public enum TunnelError: Error, CustomStringConvertible {
    case missingEngine
    case timeout
    case exited(Int32)

    public var description: String {
        switch self {
        case .missingEngine:
            return "MirrorUEEngine is missing from this app. Reinstall MirrorUE or rebuild with ./tools/build_engine.sh"
        case .timeout:
            return "tunnel status timeout"
        case .exited(let c):
            return "engine exited (\(c))"
        }
    }
}
