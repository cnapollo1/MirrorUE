import CoreGraphics
import CoreVideo
import Foundation

/// Downsampled RGB snapshot of a captured screen frame plus lightweight
/// diff/blob analysis used to track the AssistiveTouch Bluetooth pointer.
struct PointerFrame: @unchecked Sendable {
    struct Blob {
        let center: CGPoint      // full-resolution frame pixels
        let area: Int            // downsampled pixel count
        let width: Int           // downsampled bbox width
        let height: Int          // downsampled bbox height
        let fill: Double
    }

    struct Diff {
        let blobs: [Blob]
        let changedPixels: Int
    }

    let width: Int
    let height: Int
    let scale: Int
    let sourceWidth: Int
    let sourceHeight: Int
    fileprivate let rgb: [UInt8]

    init?(pixelBuffer: CVPixelBuffer, scale requestedScale: Int? = nil) {
        let sw = CVPixelBufferGetWidth(pixelBuffer)
        let sh = CVPixelBufferGetHeight(pixelBuffer)
        guard sw > 0, sh > 0 else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        let scale = max(1, requestedScale ?? (sw > 720 ? 3 : 1))
        let w = (sw + scale - 1) / scale
        let h = (sh + scale - 1) / scale
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: w * h * 3)
        out.withUnsafeMutableBufferPointer { dst in
            for oy in 0..<h {
                let sy = min(oy * scale, sh - 1)
                let row = pixels + sy * stride
                let drow = oy * w * 3
                for ox in 0..<w {
                    let sx = min(ox * scale, sw - 1)
                    let q = row + sx * 4
                    let d = drow + ox * 3
                    dst[d] = q[2]     // R
                    dst[d + 1] = q[1] // G
                    dst[d + 2] = q[0] // B
                }
            }
        }
        self.width = w
        self.height = h
        self.scale = scale
        self.sourceWidth = sw
        self.sourceHeight = sh
        self.rgb = out
    }

    /// Finds circular pointer-sized blobs that changed against the pointer
    /// reference frame. Filters reject icon highlights, status-bar glyphs,
    /// clipped half-pointers at screen edges and the larger AssistiveTouch button.
    func diff(against base: PointerFrame, threshold: Int = 6) -> Diff? {
        guard base.width == width, base.height == height, base.scale == scale else { return nil }
        let w = width
        let h = height
        let n = w * h
        var mask = [UInt8](repeating: 0, count: n)
        var changed = 0
        rgb.withUnsafeBufferPointer { current in
            base.rgb.withUnsafeBufferPointer { old in
                mask.withUnsafeMutableBufferPointer { m in
                    for i in 0..<n {
                        let o = i * 3
                        let dr = abs(Int(current[o]) - Int(old[o]))
                        let dg = abs(Int(current[o + 1]) - Int(old[o + 1]))
                        let db = abs(Int(current[o + 2]) - Int(old[o + 2]))
                        if max(dr, max(dg, db)) > threshold {
                            m[i] = 1
                            changed += 1
                        }
                    }
                }
            }
        }

        // The pointer is ~5.1% of the screen width on iOS 16 (58 px on the
        // 1126 px-wide iPhone X frame). Allow ±35% for scaling/antialiasing.
        let expectedDiameter = 0.0515 * Double(sourceWidth) / Double(scale)
        let minSide = max(6, Int((0.72 * expectedDiameter).rounded()))
        let maxSide = max(minSide + 2, Int((1.35 * expectedDiameter).rounded()))
        let minArea = max(40, Int((0.45 * (.pi / 4.0) * expectedDiameter * expectedDiameter).rounded()))
        let maxArea = max(minArea + 10, Int((1.9 * (.pi / 4.0) * expectedDiameter * expectedDiameter).rounded()))

        var blobs: [Blob] = []
        var stack = [Int]()
        stack.reserveCapacity(2048)
        mask.withUnsafeMutableBufferPointer { m in
            for start in 0..<n where m[start] == 1 {
                stack.removeAll(keepingCapacity: true)
                m[start] = 0
                stack.append(start)
                var minX = start % w
                var maxX = minX
                var minY = start / w
                var maxY = minY
                var area = 0
                var sumX = 0
                var sumY = 0
                while let index = stack.popLast() {
                    let cx = index % w
                    let cy = index / w
                    area += 1
                    sumX += cx
                    sumY += cy
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }
                    if cx > 0 {
                        let j = index - 1
                        if m[j] == 1 { m[j] = 0; stack.append(j) }
                    }
                    if cx + 1 < w {
                        let j = index + 1
                        if m[j] == 1 { m[j] = 0; stack.append(j) }
                    }
                    if cy > 0 {
                        let j = index - w
                        if m[j] == 1 { m[j] = 0; stack.append(j) }
                    }
                    if cy + 1 < h {
                        let j = index + w
                        if m[j] == 1 { m[j] = 0; stack.append(j) }
                    }
                }
                let bw = maxX - minX + 1
                let bh = maxY - minY + 1
                let ratio = Double(bw) / Double(bh)
                let fill = Double(area) / Double(bw * bh)
                let px = (Double(sumX) / Double(area) + 0.5) * Double(scale)
                let py = (Double(sumY) / Double(area) + 0.5) * Double(scale)
                guard bw >= minSide, bh >= minSide, bw <= maxSide, bh <= maxSide else { continue }
                guard ratio >= 0.72, ratio <= 1.38 else { continue }
                guard fill >= 0.55, area >= minArea, area <= maxArea else { continue }
                blobs.append(Blob(center: CGPoint(x: px, y: py), area: area, width: bw, height: bh, fill: fill))
            }
        }
        return Diff(blobs: blobs, changedPixels: changed)
    }
}
