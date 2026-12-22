import ControlKit
import CoreGraphics
import CoreVideo
import Foundation

/// HID digitizer coordinates use the same 0…65535 space as the CoreDevice
/// engine. Portrait maps directly; landscape modes rotate into the captured
/// frame, matching the App's framebuffer conversion.
public enum PointerOrientation: Sendable {
    case portrait
    case buffer
    case landscapeRight
    case landscapeLeft
}

/// iOS 16 control fallback: Mac acts as a Bluetooth mouse + keyboard, while
/// the existing CoreMediaIO capture is used as closed-loop feedback to find
/// and steer the AssistiveTouch pointer.
///
/// iOS 16 only supports relative pointer HID reports, and its pointer
/// acceleration curve cannot be measured reliably by the linear calibration
/// used by other tools. Instead, a reference frame is captured with the
/// pointer parked away from the target; comparing live frames against it
/// shows the pointer as a full circular blob. Relative moves then steer the
/// pointer until it reaches the target, where a mouse click is sent.
/// Drags/Swipes use the same positioning to reach the start point, then hold
/// the mouse button while moving relative steps.
public final class BLEHIDBackend: ControlHIDBackend, @unchecked Sendable {
    public let peripheral: BLEHIDPeripheral
    private let frameProvider: () -> CVPixelBuffer?
    private let frameGenerationProvider: (() -> UInt64)?
    private let modeProvider: () -> PointerOrientation
    private let controlQueue = DispatchQueue(label: "mirrorue.ble-hid.control", qos: .userInteractive)
    private let dragLock = NSLock()

    // Drag state shared with AppKit/API threads; protected by dragLock.
    private var dragActive = false
    private var dragAnchor: (x: Int, y: Int)?
    private var dragTarget: (x: Int, y: Int)?
    private var dragShouldRelease = false
    private var dragGeneration: UInt64 = 0
    private var dragStartedAt: CFAbsoluteTime = 0

    // All fields below are owned by controlQueue.
    private var pressedKeys: [UInt8] = []
    private var keyboardModifiers: UInt8 = 0

    /// A captured frame with the pointer parked in a far screen corner. Live
    /// frames are diffed against it: the parked pointer is a known ghost blob
    /// near `referenceCorner`, and the live pointer (anywhere else) appears as
    /// a full circular blob — even for single-pixel corrections.
    private var referenceFrame: PointerFrame?
    private var referenceCorner: CGPoint?
    private var pointerCenter: CGPoint?
    private var pointerCenterFresh = false
    private var pointerNeedsSeed = false
    private var pxPerCount: Double = 2.8
    private var fastPxPerCount: Double = 4.6
    private let maximumMoveCounts = 96
    private var cachedSnapshot: (generation: UInt64, frame: PointerFrame)?

    private let pointerTolerance: CGFloat = 16
    private let referenceInvalidThreshold = 30_000
    private let ghostIgnoreRadius: CGFloat = 170
    private let minimumReferenceDistance: CGFloat = 180
    private let verbose: Bool
    private var didLogPairingHint = false
    private var didLogPointerFailure = false

    public init(
        frameProvider: @escaping () -> CVPixelBuffer?,
        frameGenerationProvider: (() -> UInt64)? = nil,
        modeProvider: @escaping () -> PointerOrientation = { .portrait },
        name: String? = nil
    ) {
        self.frameProvider = frameProvider
        self.frameGenerationProvider = frameGenerationProvider
        self.modeProvider = modeProvider
        self.peripheral = BLEHIDPeripheral(name: name)
        self.verbose = ProcessInfo.processInfo.environment["MIRRORUE_BLE_TRACE"] == "1"
    }

    public func start() {
        peripheral.start()
        fputs(
            "BLEHID: starting Bluetooth HID peripheral \"\(peripheral.localName)\" — "
                + "on iPhone: Settings → Accessibility → Touch → AssistiveTouch → enable, "
                + "then Devices → Bluetooth Devices → select \"\(peripheral.localName)\"\n",
            stderr
        )
    }

    public func stop() {
        peripheral.stop()
    }

    public var statusPayload: [String: Any] {
        let status = peripheral.status
        return [
            "name": status.name,
            "state": status.state,
            "advertising": status.advertising,
            "subscribed": status.subscribed,
            "reports": status.reports,
            "pairing": "Settings → Accessibility → Touch → AssistiveTouch → Devices → Bluetooth Devices → \(status.name)",
            "pointer": "relative HID + CoreMediaIO closed-loop",
        ]
    }

    // MARK: ControlHIDBackend

    public func button(_ name: String, state: String) {
        guard state == "press" else { return }
        controlQueue.async { [weak self] in self?.performButton(name) }
    }

    public func key(down: Bool, usage: UInt16, character: String, mods: UInt8) {
        controlQueue.async { [weak self] in
            self?.performKey(down: down, usage: usage, character: character, mods: mods)
        }
    }

    public func touch(type: String, x: Int, y: Int) {
        switch type {
        case "contact": updateDragContact(x: x, y: y)
        case "release": updateDragRelease(x: x, y: y)
        default: break
        }
    }

    public func tap(x: Int, y: Int) {
        controlQueue.async { [weak self] in self?.performTap(hidX: x, hidY: y) }
    }

    public func releaseTouch(x: Int, y: Int, minHoldUs: UInt32, pressedAt: UInt64) {
        updateDragRelease(x: x, y: y)
    }

    public func instant(hard: Bool) {}
    public func musicSafe(_ on: Bool) {}

    public func keyboardReset() {
        controlQueue.async { [weak self] in self?.resetKeyboard() }
    }

    public func pasteText(_ text: String) async {
        await withCheckedContinuation { continuation in
            controlQueue.async { [weak self] in
                self?.typeUnicode(text)
                continuation.resume()
            }
        }
    }

    // MARK: Bluetooth subscription gating

    private func hostSubscribed() -> Bool {
        peripheral.status.subscribed
    }

    private func logPairingHintIfNeeded() {
        guard !didLogPairingHint else { return }
        didLogPairingHint = true
        fputs(
            "BLEHID: no phone subscribed yet — on iPhone enable AssistiveTouch and pair "
                + "\"\(peripheral.localName)\" under Settings → Accessibility → Touch → "
                + "AssistiveTouch → Devices → Bluetooth Devices\n",
            stderr
        )
    }

    // MARK: Tap / pointer closed-loop positioning

    private func performTap(hidX: Int, hidY: Int) {
        guard hostSubscribed() else {
            logPairingHintIfNeeded()
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        guard positionPointer(hidX: hidX, hidY: hidY) else { return }
        let positioned = CFAbsoluteTimeGetCurrent()
        performClick()
        if verbose {
            fputs(
                String(
                    format: "BLEHID: tap done — position %.0fms, click %.0fms\n",
                    (positioned - started) * 1000,
                    (CFAbsoluteTimeGetCurrent() - positioned) * 1000
                ),
                stderr
            )
        }
    }

    private func performClick(holdMicroseconds: useconds_t = 60_000) {
        peripheral.sendMouse(buttons: 1, dx: 0, dy: 0)
        usleep(holdMicroseconds)
        peripheral.sendMouse(buttons: 0, dx: 0, dy: 0)
        usleep(30_000)
    }

    private func snapshot() -> PointerFrame? {
        if let generationProvider = frameGenerationProvider {
            let generation = generationProvider()
            if let cached = cachedSnapshot, cached.generation == generation {
                return cached.frame
            }
            guard let pixelBuffer = frameProvider(),
                  let frame = PointerFrame(pixelBuffer: pixelBuffer) else { return nil }
            cachedSnapshot = (generation, frame)
            return frame
        }
        guard let pixelBuffer = frameProvider() else { return nil }
        return PointerFrame(pixelBuffer: pixelBuffer)
    }

    private func targetPoint(hidX: Int, hidY: Int, frame: PointerFrame) -> CGPoint {
        let hx = min(1.0, max(0.0, Double(hidX) / 65_535.0))
        let hy = min(1.0, max(0.0, Double(hidY) / 65_535.0))
        let uv: (Double, Double)
        switch modeProvider() {
        case .portrait, .buffer:
            uv = (hx, hy)
        case .landscapeRight:
            uv = (hy, 1 - hx)
        case .landscapeLeft:
            uv = (1 - hy, hx)
        }
        return CGPoint(x: uv.0 * Double(frame.sourceWidth), y: uv.1 * Double(frame.sourceHeight))
    }

    /// Locates the current pointer against the reference frame, ignoring the
    /// ghost blob of the pointer parked at `referenceCorner`.
    private func locateAgainstReference(_ frame: PointerFrame, predicted: CGPoint?) -> CGPoint? {
        guard let reference = referenceFrame, let corner = referenceCorner else { return nil }
        guard let diff = frame.diff(against: reference) else { return nil }
        var blobs = diff.blobs
        blobs.removeAll {
            hypot($0.center.x - corner.x, $0.center.y - corner.y) <= ghostIgnoreRadius
        }
        if verbose {
            let summary = blobs.map {
                "(\(Int($0.center.x)),\(Int($0.center.y))) a\($0.area) \($0.width)x\($0.height) f\(String(format: "%.2f", $0.fill))"
            }.joined(separator: " ")
            fputs("BLEHID trace: poll blobs=\(blobs.count) changed=\(diff.changedPixels) [\(summary)]\n", stderr)
        }
        if blobs.isEmpty { return nil }
        if let predicted {
            return blobs.min {
                hypot($0.center.x - predicted.x, $0.center.y - predicted.y)
                    < hypot($1.center.x - predicted.x, $1.center.y - predicted.y)
            }?.center
        }
        return blobs.max { (Double($0.area) * $0.fill) < (Double($1.area) * $1.fill) }?.center
    }

    /// Parks the pointer in the screen corner farthest from the target by
    /// sending large relative moves until it clamps, then captures that frame
    /// as the reference. No pointer detection is needed to build the reference.
    private func ensureReference(target: CGPoint) -> Bool {
        guard let current = snapshot() else { return false }
        if let reference = referenceFrame, let corner = referenceCorner,
           reference.sourceWidth == current.sourceWidth,
           reference.sourceHeight == current.sourceHeight,
           let diff = current.diff(against: reference),
           diff.changedPixels <= referenceInvalidThreshold,
           hypot(corner.x - target.x, corner.y - target.y) >= minimumReferenceDistance {
            return true
        }
        // The screen changed (for example, a tap opened a page), but the
        // pointer stayed at the last closed-loop position. When that known
        // position is far from the new target, reuse the current frame as the
        // reference and treat the known position as the ghost — no corner
        // parking round-trip needed.
        let reuseDistance = max(minimumReferenceDistance, ghostIgnoreRadius + 50)
        if pointerCenterFresh, let center = pointerCenter,
           hypot(center.x - target.x, center.y - target.y) >= reuseDistance {
            referenceFrame = current
            referenceCorner = center
            pointerNeedsSeed = true
            if verbose {
                fputs(
                    "BLEHID trace: reused screen frame as reference at pointer "
                        + "(\(Int(center.x)),\(Int(center.y)))\n",
                    stderr
                )
            }
            return true
        }
        let sw = CGFloat(current.sourceWidth)
        let sh = CGFloat(current.sourceHeight)
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: sw, y: 0),
            CGPoint(x: 0, y: sh),
            CGPoint(x: sw, y: sh),
        ]
        guard let corner = corners.max(by: {
            hypot($0.x - target.x, $0.y - target.y) < hypot($1.x - target.x, $1.y - target.y)
        }) else { return false }
        let sx: Int = corner.x <= 0 ? -1 : 1
        let sy: Int = corner.y <= 0 ? -1 : 1
        for _ in 0..<10 {
            peripheral.sendMouse(buttons: 0, dx: sx * 127, dy: sy * 127)
            usleep(10_000)
        }
        usleep(140_000)
        guard let fresh = snapshot() else { return false }
        referenceFrame = fresh
        referenceCorner = corner
        pointerCenter = corner
        pointerCenterFresh = true
        pointerNeedsSeed = true
        if verbose {
            fputs("BLEHID trace: pointer parked at corner (\(Int(corner.x)),\(Int(corner.y)))\n", stderr)
        }
        return true
    }

    /// Sends a large nudge away from a corner (or toward the target) until the
    /// live pointer blob shows up against the reference.
    private func seedPointer(toward target: CGPoint, fromCorner: Bool) -> (PointerFrame, CGPoint)? {
        let sx: Int
        let sy: Int
        if fromCorner, let corner = referenceCorner {
            // Move away from the nearest screen edges so the pointer clears
            // the ghost-ignore radius, even when the reference was taken at
            // an arbitrary on-screen position instead of a corner.
            let sw = referenceFrame.map { CGFloat($0.sourceWidth) } ?? 0
            let sh = referenceFrame.map { CGFloat($0.sourceHeight) } ?? 0
            sx = corner.x < sw / 2 ? 1 : -1
            sy = corner.y < sh / 2 ? 1 : -1
        } else {
            let base = pointerCenter ?? target
            sx = target.x >= base.x ? 1 : -1
            sy = target.y >= base.y ? 1 : -1
        }
        // A seeded move must clear ghostIgnoreRadius so the live pointer blob
        // is not filtered out as the parked ghost.
        let seedDistance = ghostIgnoreRadius + 60
        let counts = fromCorner
            ? min(127, max(58, Int((seedDistance / max(pxPerCount, 1.1)).rounded(.up))))
            : 22
        let attempts: [(Int, Int)] = fromCorner
            ? [(sx * counts, sy * counts), (sx * (counts + 25), sy * (counts + 20))]
            : [(sx * 22, sy * 22), (sx * 40, sy * 40), (-sx * 22, -sy * 22), (sx * 22, -sy * 22)]
        for (dx, dy) in attempts {
            guard dx != 0 || dy != 0 else { continue }
            let base = fromCorner ? (referenceCorner ?? target) : (pointerCenter ?? target)
            peripheral.sendMouse(buttons: 0, dx: dx, dy: dy)
            let predicted = CGPoint(
                x: base.x + Double(dx) * fastPxPerCount,
                y: base.y + Double(dy) * fastPxPerCount
            )
            if let moved = pollAgainstReference(predicted: predicted, previous: nil, timeoutSeconds: 0.55) {
                pointerCenter = moved.1
                pointerCenterFresh = true
                if verbose {
                    fputs("BLEHID trace: seeded pointer at (\(Int(moved.1.x)),\(Int(moved.1.y)))\n",
                          stderr)
                }
                return moved
            }
        }
        return nil
    }

    private func pollAgainstReference(
        predicted: CGPoint?,
        previous: CGPoint?,
        timeoutSeconds: Double = 0.45
    ) -> (PointerFrame, CGPoint)? {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        var fallback: (PointerFrame, CGPoint)?
        var movedFallback: (PointerFrame, CGPoint)?
        var lastGeneration: UInt64?
        while CFAbsoluteTimeGetCurrent() < deadline {
            if let generationProvider = frameGenerationProvider {
                let generation = generationProvider()
                if generation == lastGeneration {
                    usleep(3_000)
                    continue
                }
                lastGeneration = generation
            }
            guard let frame = snapshot() else { usleep(4_000); continue }
            guard let center = locateAgainstReference(frame, predicted: predicted ?? fallback?.1) else {
                usleep(6_000)
                continue
            }
            if let previous {
                let mx = center.x - previous.x
                let my = center.y - previous.y
                let distance = hypot(mx, my)
                if distance < 1.2 {
                    usleep(6_000)
                    continue
                }
                if let predicted {
                    let wx = predicted.x - previous.x
                    let wy = predicted.y - previous.y
                    let wantLength = hypot(wx, wy)
                    if wantLength > 0.5 {
                        // Reject blobs that moved opposite to the commanded
                        // direction (icon hover animations, transient art).
                        if mx * wx + my * wy < 0 {
                            usleep(6_000)
                            continue
                        }
                        // Pointer acceleration can exceed the linear estimate.
                        // Prefer a plausible blob, but keep the moved blob as a
                        // fallback in case acceleration is extreme.
                        if distance > wantLength * 3.5 + 60 {
                            movedFallback = (frame, center)
                            usleep(6_000)
                            continue
                        }
                    }
                }
                // First plausible observation is enough; CMIO frames are
                // already 30 fps, so waiting for a second identical frame just
                // adds latency to every pointer step.
                return (frame, center)
            }
            fallback = (frame, center)
            // A seed move needs one settled frame; check once more shortly.
            usleep(20_000)
            if let frame2 = snapshot(),
               let center2 = locateAgainstReference(frame2, predicted: center),
               hypot(center2.x - center.x, center2.y - center.y) <= 3 {
                return (frame2, center2)
            }
            return fallback
        }
        return movedFallback ?? fallback
    }

    private func positionPointer(hidX: Int, hidY: Int) -> Bool {
        guard let initial = snapshot() else {
            if !didLogPointerFailure {
                didLogPointerFailure = true
                fputs("BLEHID: no captured frame available for pointer tracking\n", stderr)
            }
            return false
        }
        let initialTarget = targetPoint(hidX: hidX, hidY: hidY, frame: initial)
        guard ensureReference(target: initialTarget) else {
            if !didLogPointerFailure {
                didLogPointerFailure = true
                fputs("BLEHID: could not establish a pointer reference frame\n", stderr)
            }
            return false
        }
        let frame0 = snapshot() ?? initial
        var frame = frame0
        let target0 = targetPoint(hidX: hidX, hidY: hidY, frame: frame)
        var center: CGPoint
        if !pointerNeedsSeed, let located = locateAgainstReference(frame, predicted: pointerCenter) {
            center = located
            pointerCenter = located
            pointerCenterFresh = true
        } else {
            guard let seeded = seedPointer(toward: target0, fromCorner: pointerNeedsSeed) else {
                if !didLogPointerFailure {
                    didLogPointerFailure = true
                    fputs("BLEHID: pointer not visible — enable AssistiveTouch and keep the iPhone unlocked\n", stderr)
                }
                return false
            }
            frame = seeded.0
            center = seeded.1
            pointerNeedsSeed = false
        }

        var iterations = 0
        if verbose {
            let target = targetPoint(hidX: hidX, hidY: hidY, frame: frame)
            fputs(
                "BLEHID trace: start center=(\(Int(center.x)),\(Int(center.y))) "
                    + "frame=\(frame.sourceWidth)x\(frame.sourceHeight) "
                    + "target=\(Int(target.x)),\(Int(target.y))\n",
                stderr
            )
        }
        while iterations < 24 {
            let target = targetPoint(hidX: hidX, hidY: hidY, frame: frame)
            let dx = target.x - center.x
            let dy = target.y - center.y
            if hypot(dx, dy) <= pointerTolerance {
                pointerCenter = center
                if verbose {
                    fputs("BLEHID: pointer at target in \(iterations) step(s) (\(Int(center.x)),\(Int(center.y)))\n", stderr)
                }
                return true
            }
            // iOS pointer acceleration is non-linear: small corrections move
            // ~2.5 px per count while large flicks reach ~5 px per count. Keep
            // two gains so fine steps and long moves both converge in one try.
            let useFast = hypot(dx, dy) / fastPxPerCount >= 24
            let gain = useFast ? fastPxPerCount : pxPerCount
            var cx = Int((dx / gain).rounded())
            var cy = Int((dy / gain).rounded())
            if abs(dx) > 5 && cx == 0 { cx = dx > 0 ? 1 : -1 }
            if abs(dy) > 5 && cy == 0 { cy = dy > 0 ? 1 : -1 }
            cx = max(-maximumMoveCounts, min(maximumMoveCounts, cx))
            cy = max(-maximumMoveCounts, min(maximumMoveCounts, cy))
            if cx == 0 && cy == 0 { break }

            let previous = center
            peripheral.sendMouse(buttons: 0, dx: cx, dy: cy)
            let predicted = CGPoint(
                x: previous.x + Double(cx) * gain,
                y: previous.y + Double(cy) * gain
            )
            guard let moved = pollAgainstReference(predicted: predicted, previous: previous) else {
                // Hovering over a Home Screen icon animates the icon and can
                // merge with the pointer blob. When the last correction was
                // small, the dead-reckoned position is accurate enough to click.
                let miss = hypot(target.x - predicted.x, target.y - predicted.y)
                if miss <= max(pointerTolerance * 2.0, 30) {
                    pointerCenter = predicted
                    if verbose {
                        fputs(
                            "BLEHID trace: using predicted pointer (\(Int(predicted.x)),\(Int(predicted.y))) "
                                + "for final click (miss \(Int(miss))px)\n",
                            stderr
                        )
                    }
                    return true
                }
                if verbose {
                    fputs("BLEHID: pointer lost after move \(cx),\(cy)\n", stderr)
                }
                return false
            }
            let obsDx = moved.1.x - previous.x
            let obsDy = moved.1.y - previous.y
            let denom = Double(cx * cx + cy * cy)
            if denom > 0 {
                let measured = (obsDx * Double(cx) + obsDy * Double(cy)) / denom
                if measured > 0.4 {
                    let clamped = min(12.0, max(1.1, measured))
                    if hypot(Double(cx), Double(cy)) >= 24 {
                        fastPxPerCount = fastPxPerCount * 0.3 + clamped * 0.7
                    } else {
                        pxPerCount = pxPerCount * 0.3 + clamped * 0.7
                    }
                }
            }
            if verbose {
                fputs(
                    "BLEHID trace: i=\(iterations) c=(\(Int(previous.x)),\(Int(previous.y))) "
                        + "t=(\(Int(target.x)),\(Int(target.y))) d=(\(Int(dx)),\(Int(dy))) "
                        + "cmd=(\(cx),\(cy)) est=\(String(format: "%.2f", gain)) "
                        + "-> (\(Int(moved.1.x)),\(Int(moved.1.y)))\n",
                    stderr
                )
            }
            frame = moved.0
            center = moved.1
            pointerCenter = moved.1
            pointerCenterFresh = true
            iterations += 1
        }
        let finalTarget = targetPoint(hidX: hidX, hidY: hidY, frame: frame)
        if hypot(finalTarget.x - center.x, finalTarget.y - center.y) <= pointerTolerance * 1.6 {
            return true
        }
        if !didLogPointerFailure {
            didLogPointerFailure = true
            fputs("BLEHID: pointer positioning did not converge (last \(Int(center.x)),\(Int(center.y)))\n", stderr)
        } else if verbose {
            fputs("BLEHID: pointer positioning did not converge (last \(Int(center.x)),\(Int(center.y)))\n", stderr)
        }
        return false
    }

    // MARK: Drag / swipe (coalesced touch stream)

    private func updateDragContact(x: Int, y: Int) {
        var start = false
        var generation: UInt64 = 0
        dragLock.lock()
        dragTarget = (x, y)
        if !dragActive {
            dragActive = true
            dragAnchor = (x, y)
            dragShouldRelease = false
            dragGeneration &+= 1
            dragStartedAt = CFAbsoluteTimeGetCurrent()
            generation = dragGeneration
            start = true
        }
        dragLock.unlock()
        if start {
            controlQueue.async { [weak self] in self?.runDrag(generation: generation) }
        }
    }

    private func updateDragRelease(x: Int, y: Int) {
        dragLock.lock()
        dragTarget = (x, y)
        dragShouldRelease = true
        dragLock.unlock()
    }

    private func finishDrag(generation: UInt64) {
        dragLock.lock()
        if dragGeneration == generation {
            dragActive = false
            dragAnchor = nil
            dragShouldRelease = false
        }
        dragLock.unlock()
    }

    private func runDrag(generation: UInt64) {
        dragLock.lock()
        guard dragActive, dragGeneration == generation, let anchor = dragAnchor else {
            dragLock.unlock()
            return
        }
        let started = dragStartedAt
        dragLock.unlock()

        guard hostSubscribed() else {
            logPairingHintIfNeeded()
            finishDrag(generation: generation)
            return
        }
        guard positionPointer(hidX: anchor.x, hidY: anchor.y) else {
            finishDrag(generation: generation)
            return
        }
        // The pointer is now at the gesture start point; hold left button and
        // chase the latest target. Scrolling changes the screen under the
        // pointer, so dragging uses open-loop relative steps at the measured
        // slow speed.
        peripheral.sendMouse(buttons: 1, dx: 0, dy: 0)
        usleep(50_000)
        var estimated = pointerCenter ?? CGPoint.zero
        let dragEstimate = max(2.2, min(fastPxPerCount, 6.0))
        var frame: PointerFrame? = nil
        let maxDuration: CFTimeInterval = 10.0

        while true {
            dragLock.lock()
            let active = dragActive && dragGeneration == generation
            let target = dragTarget
            let shouldRelease = dragShouldRelease
            let currentStarted = dragStartedAt
            dragLock.unlock()
            if !active || currentStarted - started > maxDuration { break }
            guard let target else { break }
            if frame == nil { frame = snapshot() }
            guard let currentFrame = frame else { break }
            let targetPx = targetPoint(hidX: target.x, hidY: target.y, frame: currentFrame)
            let dx = targetPx.x - estimated.x
            let dy = targetPx.y - estimated.y
            let distance = hypot(dx, dy)
            if shouldRelease && distance <= 8 { break }
            if !shouldRelease && distance <= 2 {
                usleep(10_000)
                continue
            }
            if distance < 0.8 {
                usleep(8_000)
                continue
            }
            var cx = Int((dx / dragEstimate).rounded())
            var cy = Int((dy / dragEstimate).rounded())
            if abs(dx) > 3 && cx == 0 { cx = dx > 0 ? 1 : -1 }
            if abs(dy) > 3 && cy == 0 { cy = dy > 0 ? 1 : -1 }
            cx = max(-24, min(24, cx))
            cy = max(-24, min(24, cy))
            if cx == 0 && cy == 0 {
                usleep(6_000)
                continue
            }
            peripheral.sendMouse(buttons: 1, dx: cx, dy: cy)
            estimated.x += Double(cx) * dragEstimate
            estimated.y += Double(cy) * dragEstimate
            usleep(14_000)
        }
        peripheral.sendMouse(buttons: 0, dx: 0, dy: 0)
        usleep(30_000)
        pointerCenter = estimated
        pointerCenterFresh = false
        finishDrag(generation: generation)
        if verbose {
            fputs("BLEHID: drag finished at estimated \(Int(estimated.x)),\(Int(estimated.y))\n", stderr)
        }
    }

    // MARK: Buttons

    private func performButton(_ name: String) {
        guard hostSubscribed() else {
            logPairingHintIfNeeded()
            return
        }
        switch name.lowercased() {
        case "home":
            // iOS 16 AssistiveTouch ignores the consumer AC Home usage from a
            // BLE peripheral; the hardware-keyboard Cmd+H shortcut works.
            sendKeyChord(usage: 0x0B, modifiers: 0x08)
        case "lock", "power", "sleep":
            sendKeyChord(usage: 0x0F, modifiers: 0x08) // Cmd+L
        case "volume-up", "volume_up":
            sendConsumerClick(0x00E9)
        case "volume-down", "volume_down":
            sendConsumerClick(0x00EA)
        case "mute":
            sendConsumerClick(0x00E2)
        default:
            if verbose { fputs("BLEHID: unknown button \"\(name)\"\n", stderr) }
        }
    }

    private func sendKeyChord(usage: UInt8, modifiers: UInt8) {
        peripheral.sendKeyboard(modifiers: modifiers, keys: [usage])
        usleep(70_000)
        peripheral.sendKeyboard(modifiers: 0, keys: [])
        usleep(45_000)
    }

    private func sendConsumerClick(_ usage: UInt16) {
        peripheral.sendConsumer(usage)
        usleep(70_000)
        peripheral.sendConsumer(0)
        usleep(45_000)
    }

    // MARK: Keyboard

    /// Converts ControlKit modifier bits (shift 0x01, ctrl 0x02, option 0x04,
    /// command 0x08) to the USB HID boot-keyboard modifier byte.
    private func hidModifiers(from mods: UInt8) -> UInt8 {
        var out: UInt8 = 0
        if mods & 0x01 != 0 { out |= 0x02 } // Left Shift
        if mods & 0x02 != 0 { out |= 0x01 } // Left Control
        if mods & 0x04 != 0 { out |= 0x04 } // Left Option/Alt
        if mods & 0x08 != 0 { out |= 0x08 } // Left GUI/Command
        return out
    }

    private func performKey(down: Bool, usage: UInt16, character: String, mods: UInt8) {
        var hidUsage = UInt8(truncatingIfNeeded: usage)
        var hidMods = hidModifiers(from: mods)
        if usage == 0, let ch = character.first,
           let chord = KeyboardTranslator.resolve(String(ch), hostMods: 0) {
            hidUsage = UInt8(truncatingIfNeeded: chord.usage)
            hidMods = hidModifiers(from: chord.mods)
        }
        if down {
            keyboardModifiers = hidMods
            if hidUsage != 0 && !pressedKeys.contains(hidUsage) {
                pressedKeys.append(hidUsage)
                if pressedKeys.count > 6 {
                    pressedKeys.removeFirst(pressedKeys.count - 6)
                }
            }
        } else {
            pressedKeys.removeAll { $0 == hidUsage }
            keyboardModifiers = 0
        }
        peripheral.sendKeyboard(modifiers: keyboardModifiers, keys: pressedKeys)
    }

    private func resetKeyboard() {
        pressedKeys.removeAll()
        keyboardModifiers = 0
        peripheral.sendKeyboard(modifiers: 0, keys: [])
    }

    private func tapUsage(_ usage: UInt8, mods: UInt8) {
        peripheral.sendKeyboard(modifiers: mods, keys: [usage])
        usleep(12_000)
        peripheral.sendKeyboard(modifiers: 0, keys: [])
        usleep(12_000)
    }

    private func typeUnicode(_ text: String) {
        var hanBuffer = ""
        func flushHan() {
            guard !hanBuffer.isEmpty else { return }
            let pinyin = Self.pinyin(for: hanBuffer)
            hanBuffer = ""
            guard let pinyin else {
                fputs("BLEHID: cannot transliterate Han text for BLE keyboard\n", stderr)
                return
            }
            for ch in pinyin {
                if let chord = KeyboardTranslator.resolve(String(ch), hostMods: 0) {
                    tapUsage(UInt8(truncatingIfNeeded: chord.usage), mods: hidModifiers(from: chord.mods))
                }
            }
            // Space selects the first candidate of a Pinyin IME.
            tapUsage(0x2C, mods: 0)
        }
        for character in text {
            let glyph = String(character)
            let isASCII = glyph.unicodeScalars.allSatisfy { $0.value < 0x80 }
            if isASCII {
                flushHan()
                if let chord = KeyboardTranslator.resolve(glyph, hostMods: 0) {
                    tapUsage(UInt8(truncatingIfNeeded: chord.usage), mods: hidModifiers(from: chord.mods))
                }
            } else if Self.isHan(character) {
                hanBuffer.append(character)
            } else {
                flushHan()
                fputs("BLEHID: skipping unsupported non-ASCII character for BLE keyboard\n", stderr)
            }
        }
        flushHan()
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
    }

    /// Best-effort Han → Pinyin conversion for BLE keyboard input. Requires the
    /// iPhone's Pinyin keyboard to select the first candidate on space.
    private static func pinyin(for han: String) -> String? {
        guard let toned = han.applyingTransform(.toLatin, reverse: false),
              let stripped = toned.precomposedStringWithCanonicalMapping
                  .applyingTransform(.stripCombiningMarks, reverse: false) else { return nil }
        let latin = stripped.lowercased()
            .replacingOccurrences(of: "ü", with: "v")
            .filter { !$0.isWhitespace }
        let letters = latin.filter { $0 >= "a" && $0 <= "z" }
        return letters.isEmpty ? nil : letters
    }
}
