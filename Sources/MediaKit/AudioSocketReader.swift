import Darwin
import Foundation

/// AUSA/1 client — pairs with tools/engine/audio_socket.py.
///
/// The engine decodes the device's system audio (CoreDevice display service
/// AAC-ELD stream) and broadcasts chunks on a Unix socket:
///
///     [4-byte big-endian length][s16le 48 kHz stereo interleaved PCM]
///
/// Each chunk is ~1920 bytes (480-sample AAC-ELD frame, 10 ms). The caller
/// forwards PCM to `LocalAPIServer.pushAudio` (web `/v1/audio`) and
/// `AudioPlayback` (local Mac playback).
public final class AudioSocketReader: @unchecked Sendable {
    public let path: String
    public var onChunk: ((Data) -> Void)?
    public private(set) var chunksReceived: UInt64 = 0
    public private(set) var bytesReceived: UInt64 = 0

    private var thread: Thread?
    private var stopFlag = false
    private var fd: Int32 = -1
    private let lock = NSLock()

    private static let maxChunkBytes = 4 * 1024 * 1024

    public init(path: String = "/tmp/mirrorue_audio.sock") {
        self.path = path
    }

    public func start() {
        stop()
        stopFlag = false
        let t = Thread { [weak self] in self?.runLoop() }
        t.name = "mirrorue-ausa"
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
    }

    public func stop() {
        stopFlag = true
        lock.lock()
        let f = fd
        fd = -1
        lock.unlock()
        if f >= 0 { close(f) }
        thread = nil
    }

    private func runLoop() {
        while !stopFlag {
            let f = UnixSocketIO.connect(path: path)
            if f < 0 {
                usleep(500_000)
                continue
            }
            lock.lock()
            fd = f
            lock.unlock()
            readLoop(f)
            lock.lock()
            if fd == f { fd = -1 }
            lock.unlock()
            Darwin.close(f)
            if !stopFlag { usleep(200_000) }
        }
    }

    private func readLoop(_ f: Int32) {
        var header = [UInt8](repeating: 0, count: 4)
        while !stopFlag {
            let ok = header.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return readExactly(f, base, 4)
            }
            if !ok { return }
            let len = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            guard len > 0, len <= Self.maxChunkBytes else { return }
            var data = Data(count: len)
            let ok2 = data.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return readExactly(f, base, len)
            }
            if !ok2 { return }
            chunksReceived &+= 1
            bytesReceived &+= UInt64(len)
            onChunk?(data)
        }
    }

    private func readExactly(_ f: Int32, _ dst: UnsafeMutableRawPointer, _ n: Int) -> Bool {
        var got = 0
        while got < n {
            let r = read(f, dst.advanced(by: got), n - got)
            if r <= 0 {
                if r < 0 && errno == EINTR { continue }
                return false
            }
            got += r
        }
        return true
    }
}
