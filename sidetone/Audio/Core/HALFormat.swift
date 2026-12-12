import CoreAudio
#if SWIFT_PACKAGE
import SidetoneRealtime
#endif

nonisolated enum HALFormat {
    static func accepts(_ format: AudioStreamBasicDescription, rate: Double) -> Bool {
        guard (1...256).contains(format.mChannelsPerFrame) else { return false }
        let allowed = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved |
                      kAudioFormatFlagIsNonMixable
        let bytes: UInt32 = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            ? 4 : format.mChannelsPerFrame * 4
        return format.mFormatID == kAudioFormatLinearPCM &&
            (format.mFormatFlags & kAudioFormatFlagsNativeFloatPacked) == kAudioFormatFlagsNativeFloatPacked &&
            (format.mFormatFlags & ~allowed) == 0 && format.mBitsPerChannel == 32 &&
            abs(format.mSampleRate - rate) < 0.5 &&
            format.mBytesPerFrame == bytes && format.mBytesPerPacket == bytes &&
            format.mFramesPerPacket == 1
    }

    static func channel(_ index: Int, in layout: [UInt32]) -> STChannel? {
        guard index >= 0 else { return nil }
        var offset = index
        for (buffer, channels) in layout.enumerated() {
            if offset < channels {
                return STChannel(buffer: UInt32(buffer), channel: UInt32(offset), channels: channels)
            }
            offset -= Int(channels)
        }
        return nil
    }
}
