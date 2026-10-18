import AVFoundation
import Darwin
import Foundation
import Testing
@testable import YapcamCapture

@Test func automaticGainSelectsARealVoiceProcessingBackendOnlyWhenEnabled() {
    #expect(AutomaticMicrophoneGainPolicy.backend(enabled: false) == .standardCapture)
    #expect(AutomaticMicrophoneGainPolicy.backend(enabled: true) == .voiceProcessing)
}

@Test func automaticGainMetadataIsBackwardCompatibleAndOnlyEmittedWhenActive() throws {
    let active = AudioMetadata(deviceName: "Studio Mic", sampleRate: 48_000, channels: 1,
                               automaticGain: true)
    let activeData = try JSONEncoder().encode(active)
    let activeJSON = try #require(JSONSerialization.jsonObject(with: activeData) as? [String: Any])
    #expect(activeJSON["automatic_gain"] as? Bool == true)
    #expect(try JSONDecoder().decode(AudioMetadata.self, from: activeData).automaticGain)

    var legacy = activeJSON
    legacy.removeValue(forKey: "automatic_gain")
    let legacyData = try JSONSerialization.data(withJSONObject: legacy)
    let decodedLegacy = try JSONDecoder().decode(AudioMetadata.self, from: legacyData)
    #expect(!decodedLegacy.automaticGain)
    let inactiveData = try JSONEncoder().encode(
        AudioMetadata(deviceName: "Studio Mic", sampleRate: 48_000, channels: 1))
    let inactiveJSON = try #require(JSONSerialization.jsonObject(with: inactiveData) as? [String: Any])
    #expect(inactiveJSON["automatic_gain"] == nil)
}

@Test func voiceProcessingPCMBecomesHostTimedCaptureSample() throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                            channels: 2, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
    buffer.frameLength = 128
    for channel in 0..<Int(format.channelCount) {
        let values = try #require(buffer.floatChannelData?[channel])
        for frame in 0..<Int(buffer.frameLength) { values[frame] = Float(frame) / 128 }
    }
    let sample = try VoiceProcessingAudioSample.make(
        buffer: buffer, time: AVAudioTime(hostTime: mach_absolute_time()))
    #expect(sample.numSamples == 128)
    #expect(sample.presentationTimeStamp.isNumeric)
    #expect(CaptureClock.nanoseconds(sample.presentationTimeStamp) > 0)
    let stream = try #require(sample.formatDescription.flatMap {
        CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
    })
    #expect(stream.mSampleRate == 48_000)
    #expect(stream.mChannelsPerFrame == 2)
}

@Test func voiceProcessingPCMRejectsNonHostTiming() throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                            channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16))
    buffer.frameLength = 16
    #expect(throws: CaptureError.self) {
        try VoiceProcessingAudioSample.make(buffer: buffer,
            time: AVAudioTime(sampleTime: 0, atRate: 48_000))
    }
}
