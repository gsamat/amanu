import AVFoundation
import Foundation

enum AudioFormats {
    static func pcmSettings(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }
}

enum AudioLevel {
    static let speechThreshold: Float = 0.01

    static func peak(of buffer: AVAudioPCMBuffer) -> Float? {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        let channels = Int(buffer.format.channelCount)
        let stride = max(1, buffer.stride)

        if let data = buffer.floatChannelData {
            var peak: Float = 0
            for channel in 0..<channels {
                let samples = data[channel]
                for i in 0..<frames { peak = max(peak, abs(samples[i * stride])) }
            }
            return peak
        }
        if let data = buffer.int16ChannelData {
            var peak: UInt16 = 0
            for channel in 0..<channels {
                let samples = data[channel]
                for i in 0..<frames { peak = max(peak, samples[i * stride].magnitude) }
            }
            return min(1, Float(peak) / Float(Int16.max))
        }
        return nil
    }

    static func silence(like buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let silent = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        silent.frameLength = buffer.frameLength
        guard silent.floatChannelData != nil || silent.int16ChannelData != nil || silent.int32ChannelData != nil else { return nil }
        for audioBuffer in UnsafeMutableAudioBufferListPointer(silent.mutableAudioBufferList) {
            guard let data = audioBuffer.mData else { return nil }
            memset(data, 0, Int(audioBuffer.mDataByteSize))
        }
        return silent
    }
}
