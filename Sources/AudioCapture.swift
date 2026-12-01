import AVFoundation
import CoreAudio

enum Side: String, Sendable {
    case mine = "Вы"
    case customer = "Собеседник"
}

struct CallError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

private final class AudioChannel {
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    var onSamples: (([Float]) -> Void)?

    func accept(_ input: AVAudioPCMBuffer) {
        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
        }
        guard let converter, input.frameLength > 0 else { return }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16_000 / input.format.sampleRate)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var sent = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if sent { status.pointee = .noDataNow; return nil }
            sent = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
        onSamples?(Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength))))
    }
}

final class AudioCapture {
    private let engine = AVAudioEngine()
    private let outputQueue = DispatchQueue(label: "local.callcue.output", qos: .userInitiated)
    private let mic = AudioChannel()
    private let system = AudioChannel()
    private var tap: AudioObjectID = kAudioObjectUnknown
    private var aggregate: AudioObjectID = kAudioObjectUnknown
    private var io: AudioDeviceIOProcID?
    private var micInstalled = false
    private var routeListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    func start(onSamples: @escaping (Side, [Float]) -> Void) throws {
        mic.onSamples = { onSamples(.mine, $0) }
        system.onSamples = { onSamples(.customer, $0) }
        do {
            try startSystemAudio()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw CallError("Микрофон недоступен. Проверьте устройство ввода.")
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [mic] buffer, _ in
                mic.accept(buffer)
            }
            micInstalled = true
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func observeRouteChanges(_ onChange: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                             &address, DispatchQueue.main, listener)
            if status == noErr { routeListeners.append((address, listener)) }
        }
    }

    private func startSystemAudio() throws {
        var defaultOutput = AudioObjectID(kAudioObjectUnknown)
        var outputSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var outputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &outputAddress, 0, nil, &outputSize, &defaultOutput))
        var outputUID: CFString = "" as CFString
        var uidSize = UInt32(MemoryLayout<CFString>.size)
        outputAddress.mSelector = kAudioDevicePropertyDeviceUID
        try withUnsafeMutablePointer(to: &outputUID) { pointer in
            try check(AudioObjectGetPropertyData(defaultOutput, &outputAddress, 0, nil, &uidSize, pointer))
        }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.deviceUID = outputUID as String
        description.name = "Реплика · звук звонка"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap))

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &streamDescription))
        guard let format = AVAudioFormat(streamDescription: &streamDescription), streamDescription.mBytesPerFrame > 0 else {
            throw CallError("Не удалось прочитать формат системного звука.")
        }

        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Реплика · звук звонка",
            kAudioAggregateDeviceUIDKey: "local.callcue.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID as String,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID as String]],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        try check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate))
        let bytesPerFrame = streamDescription.mBytesPerFrame
        try check(AudioDeviceCreateIOProcIDWithBlock(&io, aggregate, outputQueue) { [system] _, input, _, _, _ in
            if let tapAudio = AudioCapture.tapAudio(input, format: format, bytesPerFrame: bytesPerFrame) {
                system.accept(tapAudio)
            }
        })
        guard let io else { throw CallError("Не удалось открыть канал системного звука.") }
        try check(AudioDeviceStart(aggregate, io))
    }

    static func tapAudio(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat,
                         bytesPerFrame: UInt32) -> AVAudioPCMBuffer? {
        guard bytesPerFrame > 0 else { return nil }
        let tapBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        let channelsPerBuffer = format.isInterleaved ? format.channelCount : 1
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard buffers.count >= tapBuffers else { return nil }
        // The aggregate's hardware input streams precede the process tap.
        let sources = buffers.suffix(tapBuffers)
        guard sources.allSatisfy({
            $0.mNumberChannels == channelsPerBuffer && $0.mData != nil && $0.mDataByteSize >= bytesPerFrame
        }), let first = sources.first else { return nil }
        let frames = first.mDataByteSize / bytesPerFrame
        if buffers.count == tapBuffers,
           let direct = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) {
            direct.frameLength = frames
            return direct
        }
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let destinations = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (source, destination) in zip(sources, destinations) {
            guard let from = source.mData, let to = destination.mData,
                  source.mDataByteSize >= destination.mDataByteSize else { return nil }
            memcpy(to, from, Int(destination.mDataByteSize))
        }
        return copy
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw CallError("Системный звук недоступен (\(status)). Проверьте разрешение в настройках macOS.")
        }
    }

    func stop() {
        for (registeredAddress, listener) in routeListeners {
            var address = registeredAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                   DispatchQueue.main, listener)
        }
        routeListeners.removeAll()
        if micInstalled {
            engine.inputNode.removeTap(onBus: 0)
            micInstalled = false
        }
        engine.stop()
        if let io {
            AudioDeviceStop(aggregate, io)
            AudioDeviceDestroyIOProcID(aggregate, io)
            self.io = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = kAudioObjectUnknown
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = kAudioObjectUnknown
        }
    }

    deinit { stop() }
}

struct SpeechSegmenter {
    private var lead: [Float] = []
    private var active: [Float] = []
    private var quietFrames = 0
    private var voiceFrames = 0
    private var noise: Float = 0.0015

    mutating func accept(_ samples: [Float], level: Float) -> [Float]? {
        let threshold = max(0.003, min(0.017, noise * 3.5))
        let hasVoice = level > threshold
        if active.isEmpty && !hasVoice {
            noise = (noise * 0.985) + (level * 0.015)
            lead.append(contentsOf: samples)
            if lead.count > 3_200 { lead.removeFirst(lead.count - 3_200) }
            return nil
        }
        if active.isEmpty {
            active = lead
            lead.removeAll(keepingCapacity: true)
        }
        active.append(contentsOf: samples)
        quietFrames = hasVoice ? 0 : quietFrames + samples.count
        if hasVoice { voiceFrames += samples.count }

        guard quietFrames >= 7_000 || active.count >= 80_000 else { return nil }
        let result = voiceFrames >= 3_600 ? active : nil
        active = []
        voiceFrames = 0
        quietFrames = 0
        return result
    }
}

func amplitude(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
}
