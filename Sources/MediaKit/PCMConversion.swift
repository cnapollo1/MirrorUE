import AVFoundation
import CoreMedia
import Foundation

/// Converts CMSampleBuffer LPCM audio (from CoreMediaIO or ScreenCaptureKit)
/// into interleaved s16le 48 kHz stereo PCM (the format the web/app audio
/// path expects).
public enum PCMConversion {
    public static func s16Stereo(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return nil }
        let format = asbd.pointee
        let channels = Int(format.mChannelsPerFrame)
        guard channels > 0 else { return nil }

        // Two-step AudioBufferList read: CoreMedia expects bufferListSize to
        // equal the needed size exactly (a larger buffer returns ArrayTooSmall).
        var needed = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &needed,
            bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil)
        guard needed > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(needed, 64), alignment: 16)
        defer { raw.deallocate() }
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil,
            bufferListOut: raw.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: needed,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &block)
        guard st == noErr else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        guard abl.count >= 1, abl[0].mData != nil else { return nil }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (format.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let sampleBytes = isFloat ? 4 : 2
        let frames: Int
        if isNonInterleaved {
            let byteL = Int(abl[0].mDataByteSize)
            let byteR = abl.count > 1 ? Int(abl[1].mDataByteSize) : byteL
            frames = min(byteL, byteR) / sampleBytes
        } else {
            frames = Int(abl[0].mDataByteSize) / (sampleBytes * channels)
        }
        guard frames > 0 else { return nil }

        func ptr(_ index: Int) -> UnsafeRawPointer {
            let i = min(index, abl.count - 1)
            guard let p = abl[i].mData else { return UnsafeRawPointer(raw) }
            return UnsafeRawPointer(p)
        }
        let useTwoBuffers = isNonInterleaved && abl.count > 1 && channels > 1
        var out = [Int16](repeating: 0, count: frames * 2)
        if isFloat {
            let lp = ptr(0).assumingMemoryBound(to: Float.self)
            let rp = (useTwoBuffers ? ptr(1) : ptr(0)).assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let l = useTwoBuffers ? lp[i] : lp[i * channels]
                let r = channels > 1 ? (useTwoBuffers ? rp[i] : lp[i * channels + 1]) : l
                out[i * 2] = Int16(max(-1, min(1, l)) * 32767)
                out[i * 2 + 1] = Int16(max(-1, min(1, r)) * 32767)
            }
        } else {
            let lp = ptr(0).assumingMemoryBound(to: Int16.self)
            let rp = (useTwoBuffers ? ptr(1) : ptr(0)).assumingMemoryBound(to: Int16.self)
            for i in 0..<frames {
                var l = useTwoBuffers ? lp[i] : lp[i * channels]
                var r = channels > 1 ? (useTwoBuffers ? rp[i] : lp[i * channels + 1]) : l
                if isBigEndian {
                    l = Int16(bigEndian: l)
                    r = Int16(bigEndian: r)
                }
                out[i * 2] = l
                out[i * 2 + 1] = r
            }
        }

        return out.withUnsafeBytes { Data($0) }
    }
}
