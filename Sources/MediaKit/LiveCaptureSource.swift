import CoreMedia
import Foundation

/// Common interface for live phone-screen sources (CoreMediaIO screen capture
/// device, or the macOS AirPlay receiver window captured by ScreenCaptureKit).
public protocol LiveCaptureSource: AnyObject {
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    /// Interleaved s16le 48 kHz stereo PCM from the phone's audio output.
    var onAudio: ((Data) -> Void)? { get set }
    var onActive: ((String) -> Void)? { get set }
    var onStalled: (() -> Void)? { get set }
    var onRecovered: ((String) -> Void)? { get set }
    var deliveryLag: LatencyWindow { get }
    var inboundFps: Double { get }
    var isStalled: Bool { get }
    var isRunning: Bool { get }
    var audioBuffersReceived: UInt64 { get }
    func start()
    func stop()
}

extension DeviceScreenCapture: LiveCaptureSource {}
