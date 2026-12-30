import AVFoundation
import CoreAudio

/// Records one input device through an input-only Core Audio unit and hands out its audio downmixed to mono.
///
/// Not `AVAudioEngine`: reading its `inputNode` first builds an aggregate of the default input and output, and when
/// that collides with the engine's own configuration change, AVFAudio loops forever on the calling thread.
///
/// Everything but the render callback is main-thread.
final class MicrophoneUnit: @unchecked Sendable {
    let device: AudioDeviceID
    /// Mono Float32 at the device's sample rate.
    let format: AVAudioFormat

    private let unit: AudioUnit
    private let channels: Int
    private let deviceRate: Double
    private let maxFrames: UInt32
    /// Interleaved device audio of one render cycle.
    private let scratch: UnsafeMutablePointer<Float>
    /// Takes the buffers off the real-time thread, where converting them or waiting for a lock would drop audio.
    private let queue = DispatchQueue(label: "com.damianpdr.tack.microphone", qos: .userInitiated)
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var changeListener: AudioObjectPropertyListenerBlock?

    private static let changeAddresses = [
        kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsRunning,
    ].map(globalAddress)

    init(device: AudioDeviceID) throws {
        let unit = try Self.makeUnit()
        do {
            // The input side has to be enabled before the unit accepts a device without outputs.
            try Self.set(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
            try Self.set(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
            try Self.set(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)

            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(
                AudioUnitGetProperty(
                    unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware,
                    &size))
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
                throw AudioRecorderError.noInputDevice
            }
            guard
                let format = AVAudioFormat(
                    standardFormatWithSampleRate: hardware.mSampleRate, channels: 1)
            else {
                throw AudioRecorderError.unsupportedFormat
            }

            let frameBytes = hardware.mChannelsPerFrame * UInt32(MemoryLayout<Float>.size)
            try Self.set(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                AudioStreamBasicDescription(
                    mSampleRate: hardware.mSampleRate,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                    mBytesPerPacket: frameBytes,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: frameBytes,
                    mChannelsPerFrame: hardware.mChannelsPerFrame,
                    mBitsPerChannel: 32,
                    mReserved: 0
                ))

            // Another app can raise the device's buffer size mid-recording, up to this maximum.
            var range = AudioValueRange()
            try? Self.read(kAudioDevicePropertyBufferFrameSizeRange, of: device, into: &range)
            maxFrames = max(4096, UInt32(range.mMaximum))
            try Self.set(
                unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, maxFrames
            )

            var rate = 0.0
            try Self.read(kAudioDevicePropertyNominalSampleRate, of: device, into: &rate)
            deviceRate = rate
            channels = Int(hardware.mChannelsPerFrame)
            self.format = format
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        self.device = device
        self.unit = unit
        scratch = .allocate(capacity: Int(maxFrames) * channels)
    }

    deinit {
        stop()
        AudioComponentInstanceDispose(unit)
        scratch.deallocate()
    }

    /// `onBuffer` runs on a serial queue. `onChange` runs on the main thread when the device may have stopped or
    /// changed its sample rate; `isRecording` tells whether it did.
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void, onChange: @escaping () -> Void)
        throws
    {
        self.onBuffer = onBuffer
        try Self.set(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            AURenderCallbackStruct(
                inputProc: { context, flags, time, bus, frames, _ in
                    Unmanaged<MicrophoneUnit>.fromOpaque(context).takeUnretainedValue().render(
                        flags, time, bus, frames)
                },
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            ))
        try Self.check(AudioUnitInitialize(unit))
        try Self.check(AudioOutputUnitStart(unit))

        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            DispatchQueue.main.async(execute: onChange)
        }
        for address in Self.changeAddresses {
            var address = address
            AudioObjectAddPropertyListenerBlock(
                device, &address, AudioInputs.listenerQueue, listener)
        }
        changeListener = listener
    }

    /// Returns once every buffer recorded so far went through `onBuffer`.
    func stop() {
        if let changeListener {
            for address in Self.changeAddresses {
                var address = address
                AudioObjectRemovePropertyListenerBlock(
                    device, &address, AudioInputs.listenerQueue, changeListener)
            }
        }
        changeListener = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        queue.sync {}
        onBuffer = nil
    }

    /// False once the device went away, stopped, or changed the sample rate the unit was set up for.
    var isRecording: Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var rate = 0.0
        guard
            AudioUnitGetProperty(
                unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size
            ) == noErr,
            (try? Self.read(kAudioDevicePropertyNominalSampleRate, of: device, into: &rate)) != nil
        else { return false }
        return running != 0 && rate == deviceRate
    }

    private func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32
    ) -> OSStatus {
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: frames * UInt32(channels * MemoryLayout<Float>.size),
                mData: scratch
            ))
        let status = AudioUnitRender(unit, flags, time, bus, frames, &list)
        guard status == noErr else { return status }
        guard let onBuffer, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            let mono = buffer.floatChannelData?[0]
        else { return noErr }
        buffer.frameLength = frames
        // Averaged by hand: `AVAudioConverter` turns more than two channels without a speaker layout into silence.
        for frame in 0..<Int(frames) {
            var sum: Float = 0
            for channel in 0..<channels { sum += scratch[frame * channels + channel] }
            mono[frame] = sum / Float(channels)
        }
        queue.async { onBuffer(buffer) }
        return noErr
    }

    // MARK: Core Audio calls

    private static func makeUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        var unit: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AudioRecorderError.noInputDevice
        }
        try check(AudioComponentInstanceNew(component, &unit))
        guard let unit else { throw AudioRecorderError.noInputDevice }
        return unit
    }

    private static func globalAddress(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func set<Value>(
        _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
        _ element: AudioUnitElement, _ value: Value
    ) throws {
        try withUnsafePointer(to: value) {
            try check(
                AudioUnitSetProperty(
                    unit, property, scope, element, $0, UInt32(MemoryLayout<Value>.size)))
        }
    }

    private static func read<Value: BitwiseCopyable>(
        _ selector: AudioObjectPropertySelector, of device: AudioDeviceID, into value: inout Value
    ) throws {
        var address = globalAddress(selector)
        var size = UInt32(MemoryLayout<Value>.size)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
