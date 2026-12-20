import Foundation

/// Per-instance IPC paths so several MirrorUE instances can run side by side
/// (multi-device). The default instance (web port 8090) keeps the original
/// unsuffixed `/tmp/mirrorue_*` names; additional instances get a `-<port>`
/// suffix so engines never share HID/video sockets, shm, or the RSD meta file.
public enum InstancePaths {
    public static func suffix(for httpPort: Int) -> String {
        httpPort == 8090 ? "" : "-\(httpPort)"
    }

    public static func rsdMeta(for httpPort: Int) -> String {
        "/tmp/mirrorue_rsd\(suffix(for: httpPort)).json"
    }

    public static func hidSocket(for httpPort: Int) -> String {
        "/tmp/mirrorue_hid\(suffix(for: httpPort)).sock"
    }

    public static func videoSocket(for httpPort: Int) -> String {
        "/tmp/mirrorue_video\(suffix(for: httpPort)).sock"
    }

    public static func videoSHM(for httpPort: Int) -> String {
        "/tmp/mirrorue_video\(suffix(for: httpPort)).shm"
    }

    public static func audioSocket(for httpPort: Int) -> String {
        "/tmp/mirrorue_audio\(suffix(for: httpPort)).sock"
    }
}
