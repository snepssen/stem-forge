import Foundation
import SFCore

/// What the live output reports about the device it ended up with.
public struct LiveInfo: Codable, Sendable {
    public var backend: String
    public var device: String
    public var deviceSampleRate: Double
    public var requestedBufferFrames: UInt32
    public var deviceBufferFrames: UInt32
    /// Overloads the audio system itself reported (Core Audio's processor
    /// overload notification on macOS). nil where the backend has no such signal.
    public var deviceOverloads: Int?
}

#if os(macOS)
import AVFoundation
import AudioToolbox
import CoreAudio

/// macOS live preview: AVAudioEngine pulls the core from an AVAudioSourceNode.
/// The source node runs at the stems' rate; if the device runs at another,
/// AVAudioEngine's mixer converts after the core (the capture is pre-conversion).
public final class LiveOutput: @unchecked Sendable {
    private final class OverloadCounter: @unchecked Sendable {
        var value = 0
    }

    private let avEngine = AVAudioEngine()
    private var source: AVAudioSourceNode!
    private let mixer: Mixer
    private let requested: UInt32
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private let overloads = OverloadCounter()
    private var overloadListener: AudioObjectPropertyListenerBlock?
    private let listenerQueue = DispatchQueue(label: "stemforge.overload")

    public init(mixer: Mixer, bufferFrames: UInt32 = 256, muted: Bool = false) {
        self.mixer = mixer
        self.requested = bufferFrames
        let format = AVAudioFormat(standardFormatWithSampleRate: mixer.sampleRate, channels: 2)!
        // The real-time render: two pointers and one C call. No allocation,
        // no locks, no Swift runtime work beyond reading the buffer list.
        source = AVAudioSourceNode(format: format) { [mixer] _, _, frameCount, abl -> OSStatus in
            guard frameCount > 0 else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(abl)
            let bytes = Int(frameCount) * MemoryLayout<Float>.stride
            guard list.count == 2, list[0].mNumberChannels == 1, list[1].mNumberChannels == 1,
                  list[0].mDataByteSize >= bytes, list[1].mDataByteSize >= bytes,
                  let left = list[0].mData, let right = list[1].mData else { return kAudio_ParamError }
            let l = left.assumingMemoryBound(to: Float.self)
            let r = right.assumingMemoryBound(to: Float.self)
            sf_engine_render(mixer.engine, l, r, frameCount)
            if muted {
                // Muted after the core (which has already captured the frames):
                // AVAudioEngine stops pulling a source whose mixer volume is 0.
                l.update(repeating: 0, count: Int(frameCount))
                r.update(repeating: 0, count: Int(frameCount))
            }
            return noErr
        }
        avEngine.attach(source)
        avEngine.connect(source, to: avEngine.mainMixerNode, format: format)
    }

    deinit {
        stop()
    }

    public func start() throws {
        // Ask the output unit for the buffer size; Core Audio applies it to
        // this process's IO cycle on the device.
        if let unit = avEngine.outputNode.audioUnit {
            var frames = requested
            AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0,
                                 &frames, UInt32(MemoryLayout<UInt32>.size))
            var dev = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, &size)
            deviceID = dev
        }
        avEngine.prepare()
        try avEngine.start()
        if deviceID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            let counter = overloads
            let block: AudioObjectPropertyListenerBlock = { _, _ in counter.value += 1 }
            if AudioObjectAddPropertyListenerBlock(deviceID, &addr, listenerQueue, block) == noErr {
                overloadListener = block
            }
        }
    }

    public func stop() {
        if let block = overloadListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDeviceProcessorOverload,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, listenerQueue, block)
            overloadListener = nil
            listenerQueue.sync {}  // let any queued notification land before it is read
        }
        if avEngine.isRunning { avEngine.stop() }
    }

    public var info: LiveInfo {
        LiveInfo(backend: "Core Audio (AVAudioEngine)",
                 device: deviceString(kAudioObjectPropertyName) ?? "unknown",
                 deviceSampleRate: deviceValue(kAudioDevicePropertyNominalSampleRate, Float64(0)),
                 requestedBufferFrames: requested,
                 deviceBufferFrames: deviceValue(kAudioDevicePropertyBufferFrameSize, UInt32(0)),
                 deviceOverloads: listenerQueue.sync { overloads.value })
    }

    private func deviceValue<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ zero: T) -> T {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value = zero
        var size = UInt32(MemoryLayout<T>.size)
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        return value
    }

    private func deviceString(_ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &name) == noErr, let n = name else { return nil }
        return n.takeRetainedValue() as String
    }
}

#elseif os(Linux)
import CMiniaudio

/// Linux live preview: miniaudio's device thread pulls the core (sf_live.c).
public final class LiveOutput: @unchecked Sendable {
    public enum Backend: Int32 { case system = 0, null = 1 }
    private let mixer: Mixer
    private let requested: UInt32
    private let backend: Backend
    private let muted: Bool
    private var live: OpaquePointer?

    public init(mixer: Mixer, bufferFrames: UInt32 = 256, muted: Bool = false, backend: Backend = .system) {
        self.mixer = mixer
        self.requested = bufferFrames
        self.backend = backend
        self.muted = muted
    }

    deinit { stop() }

    public func start() throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let l = sf_live_start(mixer.engine, UInt32(mixer.sampleRate), requested, backend.rawValue,
                                    muted ? 0 : 1, &err, UInt32(err.count)) else {
            throw WorkerClient.Failure(message: String(cString: err))
        }
        live = l
    }

    public func stop() {
        if let l = live { sf_live_stop(l); live = nil }
    }

    private var lastBackend = "", lastPeriod: UInt32 = 0

    public var info: LiveInfo {
        if let l = live {
            lastBackend = String(cString: sf_live_backend_name(l))
            lastPeriod = sf_live_period_frames(l)
        }
        return LiveInfo(backend: "miniaudio: \(lastBackend)", device: "default output",
                        deviceSampleRate: mixer.sampleRate, requestedBufferFrames: requested,
                        deviceBufferFrames: lastPeriod, deviceOverloads: nil)
    }
}
#endif
