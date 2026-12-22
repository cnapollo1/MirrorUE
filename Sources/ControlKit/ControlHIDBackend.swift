import Foundation

/// Alternative HID delivery path used when the CoreDevice control tunnel is
/// unavailable (for example iOS 16, which has no CoreDeviceProxy service).
///
/// Implementations must be safe to call from any thread and should return
/// quickly: `ControlClient` methods are invoked from AppKit, workflow playback
/// and the local HTTP API, none of which may block on device I/O.
public protocol ControlHIDBackend: AnyObject, Sendable {
    func button(_ name: String, state: String)
    func key(down: Bool, usage: UInt16, character: String, mods: UInt8)
    func touch(type: String, x: Int, y: Int)
    func tap(x: Int, y: Int)
    func releaseTouch(x: Int, y: Int, minHoldUs: UInt32, pressedAt: UInt64)
    func instant(hard: Bool)
    func musicSafe(_ on: Bool)
    func keyboardReset()
    /// Types Unicode text that has no direct HID usage (or legacy single-write
    /// paste); implementations may fall back to keyboard input.
    func pasteText(_ text: String) async
}
