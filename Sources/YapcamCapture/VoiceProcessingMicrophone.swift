@preconcurrency import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

protocol VoiceProcessingMicrophoneCapturing: AnyObject, Sendable {
    func start(deviceUID: String, deviceName: String, requestedChannels: Int) throws -> AudioMetadata
    func stop()
}

/// A separate input backend is required for real automatic gain control:
/// AVCaptureAudioDataOutput exposes PCM format selection but no voice-processing
/// controls. AVAudioEngine's input node owns Apple's AGC and echo-cancellation path.
final class VoiceProcessingMicrophoneCapture: VoiceProcessingMicrophoneCapturing, @unchecked Sendable {
    private let writer: SegmentWriter
    private var engine: AVAudioEngine?
    private var tapNode: AVAudioNode?

    init(writer: SegmentWriter) { self.writer = writer }

    func start(deviceUID: String, deviceName: String, requestedChannels: Int) throws -> AudioMetadata {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        try input.auAudioUnit.setDeviceID(try Self.audioDeviceID(forUID: deviceUID))
        input.isVoiceProcessingBypassed = false
        input.isVoiceProcessingAGCEnabled = true

        let native = input.outputFormat(forBus: 0)
        guard native.sampleRate.isFinite, native.sampleRate > 0, native.channelCount > 0 else {
            throw CaptureError.writerFailed("The selected microphone has no usable voice-processing format")
        }
        // Voice processing may expose fewer channels than the physical device.
        // Publish and write the actual format instead of claiming requested stereo.
        let channels = min(Int(native.channelCount), max(1, requestedChannels))
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: native.sampleRate,
                                         channels: AVAudioChannelCount(channels),
                                         interleaved: false) else {
            throw CaptureError.writerFailed("Cannot configure the voice-processing microphone format")
        }
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(input, to: mixer, format: native)
        engine.connect(mixer, to: engine.mainMixerNode, format: format)
        // Keep the processing graph rendering without playing the microphone back.
        // The tap is upstream of this muted main-mixer output.
        engine.mainMixerNode.outputVolume = 0
        mixer.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak writer] buffer, time in
            guard let writer else { return }
            do {
                let sample = VoiceProcessingSendableSample(
                    try VoiceProcessingAudioSample.make(buffer: buffer, time: time))
                writer.queue.async { writer.append(sample.value, track: AuxiliaryTrack.microphone.rawValue) }
            } catch {
                writer.deviceUnavailable(.microphone,
                    reason: "Automatic microphone gain stopped; screen recording continues. \(error.localizedDescription)")
            }
        }
        engine.prepare()
        do { try engine.start() }
        catch {
            mixer.removeTap(onBus: 0)
            throw error
        }
        guard engine.isRunning, input.isVoiceProcessingEnabled, input.isVoiceProcessingAGCEnabled else {
            mixer.removeTap(onBus: 0)
            engine.stop()
            throw CaptureError.writerFailed("Automatic microphone gain could not be enabled")
        }
        self.engine = engine
        tapNode = mixer
        return AudioMetadata(deviceName: deviceName, sampleRate: Int(format.sampleRate.rounded()),
                             channels: Int(format.channelCount), automaticGain: true)
    }

    func stop() {
        guard let engine else { return }
        tapNode?.removeTap(onBus: 0)
        engine.stop()
        tapNode = nil
        self.engine = nil
    }

    private static func audioDeviceID(forUID uid: String) throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = uid as CFString
        var device = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &value) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), $0,
                                       &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else {
            throw CaptureError.deviceLost(uid)
        }
        return device
    }
}

private struct VoiceProcessingSendableSample: @unchecked Sendable {
    let value: CMSampleBuffer
    init(_ value: CMSampleBuffer) { self.value = value }
}

enum AutomaticMicrophoneGainPolicy {
    enum Backend: Equatable { case standardCapture, voiceProcessing }

    static func backend(enabled: Bool) -> Backend {
        enabled ? .voiceProcessing : .standardCapture
    }

    static func fallbackWarning(deviceName: String, error: Error) -> String {
        "Automatic microphone gain is unavailable for \(deviceName); recording without it. \(error.localizedDescription)"
    }
}

enum VoiceProcessingAudioSample {
    static func make(buffer: AVAudioPCMBuffer, time: AVAudioTime) throws -> CMSampleBuffer {
        guard buffer.frameLength > 0, time.isHostTimeValid,
              buffer.format.sampleRate.isFinite, buffer.format.sampleRate > 0 else {
            throw CaptureError.writerFailed("Voice-processing microphone returned invalid audio timing")
        }
        var description: CMAudioFormatDescription?
        var stream = buffer.format.streamDescription.pointee
        let descriptionStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description)
        guard descriptionStatus == noErr, let description else {
            throw CaptureError.writerFailed("Cannot describe voice-processing microphone audio (\(descriptionStatus))")
        }

        let timescale = CMTimeScale(buffer.format.sampleRate.rounded())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: timescale),
            presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(time.hostTime),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: nil, formatDescription: description,
            sampleCount: Int(buffer.frameLength), sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0,
            sampleSizeArray: nil, sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else {
            throw CaptureError.writerFailed("Cannot create voice-processing microphone sample (\(sampleStatus))")
        }
        let dataStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            bufferList: buffer.audioBufferList)
        guard dataStatus == noErr else {
            throw CaptureError.writerFailed("Cannot copy voice-processing microphone audio (\(dataStatus))")
        }
        return sample
    }
}
