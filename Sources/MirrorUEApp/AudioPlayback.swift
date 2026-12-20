import AVFoundation
import Foundation

/// Plays the phone's system audio on this Mac.
/// Input: interleaved s16le 48 kHz stereo PCM (as produced by DeviceScreenCapture).
final class AudioPlayback {
    private let queue = DispatchQueue(label: "mirrorue.audio.playback", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var configured = false

    func enqueue(_ pcm: Data) {
        queue.async { [weak self] in self?.enqueueOnQueue(pcm) }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.player.stop()
            if self.engine.isRunning { self.engine.stop() }
        }
    }

    private func enqueueOnQueue(_ pcm: Data) {
        let frames = pcm.count / 4
        guard frames > 0 else { return }

        if !configured {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            configured = true
        }
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                fputs("Audio: engine start failed: \(error)\n", stderr)
                return
            }
            player.play()
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let channels = buffer.floatChannelData else { return }
        let left = channels[0]
        let right = channels[1]
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames {
                left[i] = Float(samples[i * 2]) / 32768.0
                right[i] = Float(samples[i * 2 + 1]) / 32768.0
            }
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }
}
