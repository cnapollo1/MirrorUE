import AVFoundation
import CoreMediaIO
import Foundation

/// iPhone screen via CoreMediaIO (QuickTime's capture source).
///
/// Session control and the sample-buffer callback must not share a queue:
/// `startRunning()` can wait on the delegate queue and deadlocks if called from it.
public final class DeviceScreenCapture: NSObject, @unchecked Sendable {
    public var onFrame: ((CVPixelBuffer) -> Void)?
    /// Interleaved s16le 48 kHz stereo PCM from the device's audio output.
    public var onAudio: ((Data) -> Void)?
    public var onActive: ((String) -> Void)?
    /// Fired when inbound frames stall (~3s) and the capture reattaches.
    public var onStalled: (() -> Void)?
    /// Fired after a successful reattach following a stall.
    public var onRecovered: ((String) -> Void)?
    public let deliveryLag = LatencyWindow()
    public private(set) var framesReceived: UInt64 = 0
    public private(set) var audioBuffersReceived: UInt64 = 0
    public private(set) var deviceName = "-"
    public private(set) var isStalled = false

    private let session = AVCaptureSession()
    private let frameQueue = DispatchQueue(label: "mirrorue-capture.frames", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "mirrorue-capture.audio", qos: .userInteractive)
    private let controlQueue = DispatchQueue(label: "mirrorue-capture.control", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var currentInput: AVCaptureDeviceInput?
    private var stopped = false
    private var attaching = false
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private let frameClock = NSLock()
    private var lastFrameNs: UInt64 = 0
    private var inboundWindowStart: UInt64 = 0
    private var inboundWindowCount: UInt64 = 0
    /// Rolling inbound rate from CoreMediaIO, updated about once a second.
    public private(set) var inboundFps: Double = 0
    /// iPhone UDID to bind (multi-device); nil picks the first screen device.
    private let targetUDID: String?

    public init(deviceUDID: String? = nil) {
        self.targetUDID = deviceUDID
        super.init()
        Self.allowScreenCaptureDevices()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        // Keep every frame the DAL produces. The UI copies into its own ring, so
        // holding them briefly here is fine and avoids gaps when the consumer
        // hiccups for a few milliseconds.
        output.alwaysDiscardsLateVideoFrames = false
        output.setSampleBufferDelegate(self, queue: frameQueue)
        // The CMIO screen-capture device (muxed) also exposes the phone's
        // system audio output; its format is LPCM float32 non-interleaved.
        audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
    }

    public var isRunning: Bool { session.isRunning }

    /// Target CoreMediaIO frame rate (default 120). Clamped to 1…240.
    public static var captureFPS: Int {
        if let env = ProcessInfo.processInfo.environment["MIRRORUE_CAPTURE_FPS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let n = Int(env), n > 0 {
            return min(240, max(1, n))
        }
        let stored = UserDefaults.standard.object(forKey: "mirrorue.captureFPS") as? Int
        switch stored {
        case 60: return 60
        case 120: return 120
        default: return 120 // automatic
        }
    }

    public static var isAvailable: Bool {
        allowScreenCaptureDevices()
        return findScreenDevice(attempts: 5) != nil
    }

    public func start() {
        stopped = false
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification,
                     AVCaptureDevice.wasDisconnectedNotification,
                     AVCaptureSession.runtimeErrorNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] note in
                if name == AVCaptureDevice.wasConnectedNotification {
                    // Only attach when we are not already capturing from the
                    // connected device; a restart resets the fresh stream.
                    self?.attach(force: false, reason: "wasConnected")
                } else if name == AVCaptureDevice.wasDisconnectedNotification {
                    self?.attach(force: true, reason: "wasDisconnected")
                } else {
                    self?.attach(force: true, reason: "runtimeError")
                }
                _ = note
            })
        }

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.attaching else { return }
            if self.session.isRunning {
                self.frameClock.lock()
                let last = self.lastFrameNs
                self.frameClock.unlock()
                if last != 0 && monotonicNow() &- last > 3_000_000_000 {
                    fputs("MediaKit: screen capture stalled, reattaching\n", stderr)
                    if !self.isStalled {
                        self.isStalled = true
                        DispatchQueue.main.async { self.onStalled?() }
                    }
                    self.attach(force: true, reason: "stalled")
                }
            } else {
                // Still waiting for the device — keep poking; the phone may have
                // unlocked without a connection notification we care about.
                self.attach(force: true, reason: "waiting")
            }
        }
        timer.resume()
        watchdog = timer

        let finish: (Bool) -> Void = { [weak self] granted in
            fputs("MediaKit: camera access \(granted ? "granted" : "denied")\n", stderr)
            Self.allowScreenCaptureDevices()
            guard let self else { return }
            // Run the very first attach inline when we are already on the main
            // thread (app init / launch): the main run loop is free right now,
            // so discovery and startRunning() can begin ~0.5 s earlier than a
            // controlQueue hop that has to wait for AppKit to finish launching.
            if Thread.isMainThread {
                self.performAttach(force: true, reason: "start")
            } else {
                self.attach(force: true, reason: "start")
            }
        }
        // Never re-prompt here — PermissionsGateView owns the one-time ask.
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            finish(true)
        case .denied, .restricted:
            finish(false)
        case .notDetermined:
            // Gate should have run first; try attach without prompting.
            fputs("MediaKit: camera notDetermined — skipping prompt, trying attach\n", stderr)
            finish(false)
        @unknown default:
            finish(false)
        }
    }

    public func stop() {
        stopped = true
        watchdog?.cancel()
        watchdog = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        // Never sync-wait on controlQueue here: attach may be sleeping on it,
        // and a sync from the main thread would deadlock the UI.
        controlQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    deinit {
        stopped = true
        watchdog?.cancel()
    }

    private func attach(force: Bool, reason: String = "manual") {
        controlQueue.async { [weak self] in
            self?.performAttach(force: force, reason: reason)
        }
    }

    /// Runs on controlQueue (or inline on main for the first launch attach).
    private func performAttach(force: Bool, reason: String) {
        guard !self.stopped, !self.attaching else { return }
        if !force, self.session.isRunning,
           self.currentInput?.device.isConnected == true { return }
        self.attaching = true
        defer { self.attaching = false }
        let attachStarted = Date().timeIntervalSince1970
        fputs(String(format: "MediaKit: attach(%@) force=%d running=%d t=%.3f\n", reason, force ? 1 : 0, self.session.isRunning ? 1 : 0, attachStarted), stderr)

        if self.session.isRunning { self.session.stopRunning() }
        Self.allowScreenCaptureDevices()

        // One short poll only — the watchdog re-enters every 2s. Blocking
        // here for minutes made the control queue look wedged and delayed
        // every reconnect.
        guard let device = Self.findScreenDevice(attempts: 15, udid: targetUDID) else {
            Self.debugDevices("waiting")
            return
        }
        fputs(String(format: "MediaKit: device found +%.3fs\n", Date().timeIntervalSince1970 - attachStarted), stderr)

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            fputs("MediaKit: screen device open failed: \(error)\n", stderr)
            return
        }

        self.session.beginConfiguration()
        // `.inputPriority` is iOS-only; on macOS keep `.high` and drive
        // rate via the connection frame-duration knobs below.
        self.session.sessionPreset = .high
        if let old = self.currentInput { self.session.removeInput(old) }
        guard self.session.canAddInput(input) else {
            self.session.commitConfiguration()
            fputs("MediaKit: screen device input refused\n", stderr)
            return
        }
        self.session.addInput(input)
        self.currentInput = input
        if self.session.canAddOutput(self.output), !self.session.outputs.contains(self.output) {
            self.session.addOutput(self.output)
        }
        if self.session.canAddOutput(self.audioOutput), !self.session.outputs.contains(self.audioOutput) {
            self.session.addOutput(self.audioOutput)
        }
        // Request ProMotion-class capture (default 120). Device-level
        // activeVideoMinFrameDuration throws on this CMIO plugin — set the
        // connection instead. Override with MIRRORUE_CAPTURE_FPS.
        let targetFps = Self.captureFPS
        if let connection = self.output.connection(with: .video) {
            let frame = CMTime(value: 1, timescale: CMTimeScale(targetFps))
            if connection.isVideoMinFrameDurationSupported {
                connection.videoMinFrameDuration = frame
            }
            if connection.isVideoMaxFrameDurationSupported {
                connection.videoMaxFrameDuration = frame
            }
            fputs("MediaKit: capture request \(targetFps) fps\n", stderr)
        }
        self.session.commitConfiguration()
        let tRun = Date().timeIntervalSince1970
        fputs(String(format: "MediaKit: startRunning begin +%.3fs\n", tRun - attachStarted), stderr)
        self.session.startRunning()
        fputs(String(format: "MediaKit: startRunning done +%.3fs\n", Date().timeIntervalSince1970 - attachStarted), stderr)

        self.frameClock.lock()
        self.lastFrameNs = 0
        self.inboundWindowStart = monotonicNow()
        self.inboundWindowCount = 0
        self.frameClock.unlock()
        self.deviceName = device.localizedName
        fputs("MediaKit: screen capture via \(device.localizedName)\n", stderr)
        let name = device.localizedName
        let wasStalled = self.isStalled
        self.isStalled = false
        DispatchQueue.main.async {
            self.onActive?(name)
            if wasStalled { self.onRecovered?(name) }
        }
    }

    private static func debugDevices(_ tag: String) {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: nil, position: .unspecified
        )
        let names = discovery.devices.map {
            "\($0.localizedName)[v=\($0.hasMediaType(.video)) m=\($0.hasMediaType(.muxed))]"
        }.joined(separator: ", ")
        fputs("MediaKit: \(tag) external=[\(names)] auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)\n", stderr)
    }

    /// Must run on the main thread. The CMIO DAL publishes screen devices onto
    /// the main run loop; setting this from a background queue is why a `swift`
    /// probe saw `iPhone [muxed]` while MirrorUE only ever saw Continuity Camera.
    private static func allowScreenCaptureDevices() {
        let apply = {
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            var allow: UInt32 = 1
            _ = CMIOObjectSetPropertyData(
                CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &allow
            )
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.sync(execute: apply)
        }
    }

    private static func findScreenDevice(attempts: Int, udid: String? = nil) -> AVCaptureDevice? {
        allowScreenCaptureDevices()
        for _ in 0..<attempts {
            // Give the main run loop a turn so the DAL can publish. Without this
            // the DiscoverySession keeps returning Continuity Camera only.
            // Never main.sync from the main thread — that deadlocks.
            let pump = {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            if Thread.isMainThread {
                pump()
            } else {
                DispatchQueue.main.sync(execute: pump)
            }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external], mediaType: nil, position: .unspecified
            )
            if let udid, !udid.isEmpty {
                if let found = discovery.devices.first(where: {
                    $0.hasMediaType(.muxed) && $0.uniqueID == udid
                }) {
                    return found
                }
            } else if let found = discovery.devices.first(where: { $0.hasMediaType(.muxed) }) {
                return found
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }
}

extension DeviceScreenCapture: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureAudioDataOutput {
            handleAudioSampleBuffer(sampleBuffer)
            return
        }
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        framesReceived &+= 1
        if framesReceived == 1 {
            fputs(String(format: "MediaKit: first frame t=%.3f\n", Date().timeIntervalSince1970), stderr)
        }
        frameClock.lock()
        lastFrameNs = monotonicNow()
        if inboundWindowStart == 0 { inboundWindowStart = lastFrameNs }
        inboundWindowCount &+= 1
        let elapsed = lastFrameNs &- inboundWindowStart
        if elapsed >= 1_000_000_000 {
            inboundFps = Double(inboundWindowCount) * 1_000_000_000.0 / Double(elapsed)
            fputs(String(format: "MediaKit: capture inbound %.1f fps\n", inboundFps), stderr)
            inboundWindowStart = lastFrameNs
            inboundWindowCount = 0
        }
        frameClock.unlock()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if pts.isValid {
            let delta = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts)
            let ms = CMTimeGetSeconds(delta) * 1000
            if ms > 0 && ms < 5000 { deliveryLag.add(ms) }
        }

        onFrame?(pixels)
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pcm = PCMConversion.s16Stereo(from: sampleBuffer) else { return }
        audioBuffersReceived &+= 1
        onAudio?(pcm)
    }
}
