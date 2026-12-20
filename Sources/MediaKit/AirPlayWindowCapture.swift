import AVFoundation
import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures the macOS AirPlay receiver window (the "Screen Sharing" app window
/// that appears when an iPhone mirrors its screen wirelessly to this Mac) with
/// ScreenCaptureKit — video (BGRA) + system audio (48 kHz stereo).
///
/// This is the wireless-picture path for iPhones that don't support the
/// CoreDevice display service (iOS < 27): e.g. iPhone 13 Pro on iOS 18 mirrors
/// via Control Center → Screen Mirroring → this Mac, and we capture that window.
public final class AirPlayWindowCapture: NSObject, LiveCaptureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onAudio: ((Data) -> Void)?
    public var onActive: ((String) -> Void)?
    public var onStalled: (() -> Void)?
    public var onRecovered: ((String) -> Void)?
    public let deliveryLag = LatencyWindow()
    public private(set) var framesReceived: UInt64 = 0
    public private(set) var audioBuffersReceived: UInt64 = 0
    public private(set) var inboundFps: Double = 0
    public private(set) var isStalled: Bool = false

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stream != nil
    }

    private let videoQueue = DispatchQueue(label: "mirrorue-airplay.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "mirrorue-airplay.audio", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var streamWindowID: CGWindowID = 0
    private var discoveryTask: Task<Void, Never>?
    private var running = false
    private let frameClock = NSLock()
    private var fpsWindowStart: UInt64 = 0
    private var fpsWindowCount: UInt64 = 0
    private var contentRect: CGRect?

    public override init() {
        super.init()
    }

    public func start() {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        running = true
        stateLock.unlock()
        discoveryTask = Task { [weak self] in
            await self?.discoveryLoop()
        }
    }

    public func stop() {
        stateLock.lock()
        running = false
        let s = stream
        stream = nil
        streamWindowID = 0
        stateLock.unlock()
        discoveryTask?.cancel()
        discoveryTask = nil
        if let s {
            Task { try? await s.stopCapture() }
        }
    }

    private var isRunningFlag: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func needsStart(windowID: CGWindowID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stream == nil || streamWindowID != windowID
    }

    private func installStream(_ s: SCStream?, windowID: CGWindowID) {
        stateLock.lock()
        stream = s
        streamWindowID = windowID
        if s == nil { contentRect = nil }
        stateLock.unlock()
    }

    private func contentRectLocked() -> CGRect? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return contentRect
    }

    private func setContentRect(_ rect: CGRect) {
        stateLock.lock()
        contentRect = rect
        stateLock.unlock()
    }

    private func discoveryLoop() async {
        while isRunningFlag {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let window = Self.pickWindow(from: content) {
                    if needsStart(windowID: window.windowID) {
                        try await startStream(for: window)
                    }
                } else {
                    let hadStream = currentStream() != nil
                    await stopStream()
                    if hadStream {
                        stateLock.lock()
                        inboundFps = 0
                        fpsWindowStart = 0
                        fpsWindowCount = 0
                        stateLock.unlock()
                        onStalled?()
                    }
                }
            } catch {
                fputs("AirPlay: discovery error: \(error)\n", stderr)
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func stopStream() async {
        let s = currentStream()
        installStream(nil, windowID: 0)
        if let s {
            try? await s.stopCapture()
        }
    }

    private func currentStream() -> SCStream? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stream
    }

    private func startStream(for window: SCWindow) async throws {
        await stopStream()
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(max(1.0, filter.pointPixelScale))
        cfg.width = Int(window.frame.width * scale)
        cfg.height = Int(window.frame.height * scale)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.queueDepth = 5
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        installStream(s, windowID: window.windowID)
        let title = window.title ?? ""
        fputs("AirPlay: capturing window \"\(title)\" \(cfg.width)x\(cfg.height)\n", stderr)
        onActive?(title)
    }

    /// AirPlay receiver window candidates (macOS 15+ hosts the clicked-in
    /// full-screen mirror in Control Center; older versions used Screen Sharing).
    private static func pickWindow(from content: SCShareableContent) -> SCWindow? {
        let forcedTitle = ProcessInfo.processInfo.environment["MIRRORUE_AIRPLAY_WINDOW_TITLE"]
        func area(_ w: SCWindow) -> CGFloat { w.frame.width * w.frame.height }
        if let forcedTitle, !forcedTitle.isEmpty {
            let hit = content.windows.first { ($0.title ?? "") == forcedTitle && $0.frame.width >= 100 }
            return hit
        }
        // Control Center owns the AirPlay mirror surface while mirroring is active:
        // a ~2808x1920 layer -1 window plus the hosting layer-0 window. The
        // layer-0 window holds the actual mirrored pixels.
        let cc = content.windows.filter { w in
            guard w.owningApplication?.bundleIdentifier == "com.apple.controlcenter" else { return false }
            return w.frame.width >= 480 && w.frame.height >= 480
        }
        for w in cc {
            fputs("AirPlay: candidate id=\(w.windowID) layer=\(w.windowLayer) \(Int(w.frame.width))x\(Int(w.frame.height)) title=\"\(w.title ?? "")\"\n", stderr)
        }
        if let host = cc.first(where: { $0.windowLayer == 0 }) { return host }
        if let best = cc.max(by: { area($0) < area($1) }) { return best }
        return nil
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let att = attachments.first,
               let statusRaw = att[SCStreamFrameInfo.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            framesReceived &+= 1
            frameClock.lock()
            let now = monotonicNow()
            if fpsWindowStart == 0 { fpsWindowStart = now }
            fpsWindowCount &+= 1
            let elapsed = now &- fpsWindowStart
            if elapsed >= 1_000_000_000 {
                inboundFps = Double(fpsWindowCount) * 1_000_000_000.0 / Double(elapsed)
                fpsWindowStart = now
                fpsWindowCount = 0
            }
            frameClock.unlock()
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid {
                let delta = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts)
                let ms = CMTimeGetSeconds(delta) * 1000
                if ms > 0 && ms < 5000 { deliveryLag.add(ms) }
            }
            if contentRectLocked() == nil, let detected = Self.detectContentRect(in: pixels) {
                setContentRect(detected)
                fputs("AirPlay: content rect \(Int(detected.origin.x)),\(Int(detected.origin.y)) \(Int(detected.width))x\(Int(detected.height)) in \(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels))\n", stderr)
            }
            let deliver: CVPixelBuffer
            if let rect = contentRectLocked(), let cropped = Self.crop(pixels, to: rect) {
                deliver = cropped
            } else {
                deliver = pixels
            }
            onFrame?(deliver)
        case .audio:
            if let pcm = PCMConversion.s16Stereo(from: sampleBuffer) {
                audioBuffersReceived &+= 1
                onAudio?(pcm)
            }
        default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        fputs("AirPlay: stream stopped: \(error)\n", stderr)
        var wasCurrent = false
        stateLock.lock()
        if self.stream === stream {
            self.stream = nil
            self.streamWindowID = 0
            self.inboundFps = 0
            self.fpsWindowStart = 0
            self.fpsWindowCount = 0
            wasCurrent = true
        }
        stateLock.unlock()
        if wasCurrent { onStalled?() }
    }

    /// Detect the mirrored phone rectangle inside the Control Center host window
    /// (the window is 16:9; the phone content is letterboxed by black bars).
    private static func detectContentRect(in pixelBuffer: CVPixelBuffer) -> CGRect? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w > 0, h > 0 else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, w / 256)
        let stepY = max(1, h / 256)
        let cols = (w + stepX - 1) / stepX
        let rows = (h + stepY - 1) / stepY
        var colBright = [Int](repeating: 0, count: cols)
        var rowBright = [Int](repeating: 0, count: rows)
        var y = 0
        var rowIdx = 0
        while y < h {
            let rowBase = ptr.advanced(by: y * stride)
            var x = 0
            var colIdx = 0
            while x < w {
                let p = rowBase.advanced(by: x * 4)
                let luma = Int(p[0]) + Int(p[1]) + Int(p[2])
                if luma > 36 {
                    colBright[colIdx] += 1
                    rowBright[rowIdx] += 1
                }
                x += stepX
                colIdx += 1
            }
            y += stepY
            rowIdx += 1
        }
        let colThreshold = max(1, rows / 32)
        let rowThreshold = max(1, cols / 32)
        var minCol = -1, maxCol = -1
        for i in 0..<cols where colBright[i] > colThreshold {
            if minCol < 0 { minCol = i }
            maxCol = i
        }
        var minRow = -1, maxRow = -1
        for i in 0..<rows where rowBright[i] > rowThreshold {
            if minRow < 0 { minRow = i }
            maxRow = i
        }
        guard minCol >= 0, maxCol >= minCol, minRow >= 0, maxRow >= minRow else { return nil }
        let x0 = minCol * stepX
        let x1 = min(w, (maxCol + 1) * stepX)
        let y0 = minRow * stepY
        let y1 = min(h, (maxRow + 1) * stepY)
        let rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard rect.width >= CGFloat(w) / 5, rect.height >= CGFloat(h) / 5 else { return nil }
        return rect
    }

    private static func crop(_ pixelBuffer: CVPixelBuffer, to rect: CGRect) -> CVPixelBuffer? {
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let x0 = max(0, Int(rect.origin.x.rounded()))
        let y0 = max(0, Int(rect.origin.y.rounded()))
        let x1 = min(srcW, x0 + Int(rect.size.width.rounded()))
        let y1 = min(srcH, y0 + Int(rect.size.height.rounded()))
        let cw = x1 - x0
        let ch = y1 - y0
        guard cw > 0, ch > 0 else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        var out: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let st = CVPixelBufferCreate(kCFAllocatorDefault, cw, ch, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &out)
        guard st == kCVReturnSuccess, let dst = out else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer), let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = cw * 4
        for y in 0..<ch {
            memcpy(dstBase.advanced(by: y * dstStride), srcBase.advanced(by: (y0 + y) * srcStride + x0 * 4), rowBytes)
        }
        return dst
    }
}
