import AudioToolbox
import Foundation
import os
import RTCAudioDeviceSupport
import WebRTC

/// Playout-only RTCAudioDevice backed by CoreAudio DefaultOutput AudioUnit.
/// Never touches recording hardware, so macOS will not prompt for Microphone permission.
final class PlayoutOnlyAudioDevice: NSObject, RTCAudioDevice {
    private struct RenderState {
        var playoutBlock: RTCAudioDeviceGetPlayoutDataBlock?
        var isMuted = false
    }

    let deviceInputSampleRate = 48_000.0
    let deviceOutputSampleRate = 48_000.0
    let inputNumberOfChannels = 2
    let outputNumberOfChannels = 2
    let inputIOBufferDuration = 0.01
    let outputIOBufferDuration = 0.01
    let inputLatency = 0.0
    let outputLatency = 0.0

    private let lifecycleLock = NSLock()
    private let renderState = OSAllocatedUnfairLock(uncheckedState: RenderState())
    private var delegate: RTCAudioDeviceDelegate?
    private var audioUnit: AudioUnit?
    private var _isPlayoutInitialized = false
    private var _isPlaying = false

    deinit {
        _ = terminateDevice()
    }

    var isMuted: Bool {
        get { renderState.withLockUnchecked { $0.isMuted } }
        set { renderState.withLockUnchecked { $0.isMuted = newValue } }
    }

    var isInitialized: Bool { lifecycleLock.withLock { delegate != nil } }
    var isPlayoutInitialized: Bool { lifecycleLock.withLock { _isPlayoutInitialized } }
    var isRecordingInitialized: Bool { false }
    var isPlaying: Bool { lifecycleLock.withLock { _isPlaying } }
    var isRecording: Bool { false }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        lifecycleLock.withLock { self.delegate = delegate }
        return true
    }

    func terminateDevice() -> Bool {
        _ = stopPlayout()
        lifecycleLock.withLock {
            if let unit = audioUnit {
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
                audioUnit = nil
            }
            _isPlayoutInitialized = false
            delegate = nil
        }
        renderState.withLockUnchecked { $0.playoutBlock = nil }
        return true
    }

    func initializePlayout() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return initializePlayoutLocked()
    }

    private func initializePlayoutLocked() -> Bool {
        if _isPlayoutInitialized { return true }
        guard delegate != nil else { return false }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else { return false }
        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let unit else { return false }

        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: deviceOutputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(outputNumberOfChannels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let formatStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard formatStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            return false
        }

        var callbackStruct = AURenderCallbackStruct(
            inputProc: Self.renderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            return false
        }

        guard AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            return false
        }
        audioUnit = unit
        _isPlayoutInitialized = true
        return true
    }

    func initializeRecording() -> Bool { false }

    func startPlayout() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if !_isPlayoutInitialized && !initializePlayoutLocked() { return false }
        guard let unit = audioUnit else { return false }
        if _isPlaying { return true }
        let block = delegate?.getPlayoutData
        renderState.withLockUnchecked { $0.playoutBlock = block }
        let status = AudioOutputUnitStart(unit)
        if status == noErr {
            _isPlaying = true
        } else {
            renderState.withLockUnchecked { $0.playoutBlock = nil }
        }
        return status == noErr
    }

    func stopPlayout() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard let unit = audioUnit, _isPlaying else {
            _isPlaying = false
            renderState.withLockUnchecked { $0.playoutBlock = nil }
            return true
        }
        // Do not hold renderState while CoreAudio waits for any in-flight render callback.
        let status = AudioOutputUnitStop(unit)
        _isPlaying = false
        renderState.withLockUnchecked { $0.playoutBlock = nil }
        return status == noErr
    }

    func startRecording() -> Bool { false }
    func stopRecording() -> Bool { true }

    private static let renderCallback: AURenderCallback = { refCon, actionFlags, timeStamp, busNumber, frameCount, ioData in
        guard let ioData else { return noErr }
        let device = Unmanaged<PlayoutOnlyAudioDevice>.fromOpaque(refCon).takeUnretainedValue()
        let snapshot = device.renderState.withLockIfAvailableUnchecked { state -> (RTCAudioDeviceGetPlayoutDataBlock?, Bool) in
            (state.playoutBlock, state.isMuted)
        }
        guard let (playoutBlock, muted) = snapshot, let playoutBlock else {
            PlayoutOnlyAudioDevice.silence(ioData)
            return noErr
        }
        let status = playoutBlock(actionFlags, timeStamp, Int(busNumber), frameCount, ioData)
        if status != noErr || muted {
            PlayoutOnlyAudioDevice.silence(ioData)
        }
        return noErr
    }

    private static func silence(_ bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        for index in 0..<abl.count {
            if let data = abl[index].mData {
                memset(data, 0, Int(abl[index].mDataByteSize))
            }
        }
    }
}
