import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// Only the sink's serial queue calls the output. No microphone input is opened.
protocol AudioOutput: AnyObject {
    var isRunning: Bool { get }
    var route: String { get }
    func start(matching name: String) throws
    func validate() throws
    func schedule(_ samples: [Int16], completion: @escaping @Sendable () -> Void) throws
    func abortPlayback()
    func shutdown()
}

final class EngineAudioOutput: AudioOutput, @unchecked Sendable {
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                      channels: 1, interleaved: true)!
    private var device: AudioDeviceID = 0
    private(set) var route = ""
    private let flagsLock = NSLock()
    private var invalidated = false
    private var sleeping = false
    private var engineObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification,
                                                     object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.flagsLock.lock(); self.sleeping = true; self.invalidated = true; self.flagsLock.unlock()
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification,
                                                     object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.flagsLock.lock(); self.sleeping = false; self.invalidated = true; self.flagsLock.unlock()
        })
    }

    deinit {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        for token in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    }

    var isRunning: Bool {
        flagsLock.lock(); let valid = !invalidated && !sleeping; flagsLock.unlock()
        return valid && engine.isRunning && player.isPlaying
    }

    func start(matching name: String) throws {
        flagsLock.lock(); let asleep = sleeping; flagsLock.unlock()
        guard !asleep else { throw SinkError.bindFailed("电脑休眠中") }
        shutdown()
        engine = AVAudioEngine(); player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        device = try selectOutputDevice(substr: name)
        route = deviceName(of: device) ?? name
        flagsLock.lock(); invalidated = false; flagsLock.unlock()
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                               object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.flagsLock.lock(); self.invalidated = true; self.flagsLock.unlock()
        }
        engine.prepare()
        try engine.start(); player.play()
        try validate()
    }

    func validate() throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0; var size = UInt32(MemoryLayout<UInt32>.size)
        guard device != 0, AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr,
              alive != 0, isRunning else { throw SinkError.bindFailed("音频输出已停止，正在恢复") }
        /* macOS 可能在默认输出设备变化时把引擎静默改绑到默认设备
         * （属性设置成功且不通知，isRunning 仍为 true）。周期读回实际绑定，
         * 漂移即重新绑定，避免声音无声地流向扬声器。 */
        if currentDeviceID() != device {
            try assertBinding()
        }
    }

    private func currentDeviceID() -> AudioDeviceID? {
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var value = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                   kAudioUnitScope_Global, 0, &value, &size) == noErr else { return nil }
        return value
    }

    private func assertBinding() throws {
        guard let unit = engine.outputNode.audioUnit else {
            throw SinkError.bindFailed("输出节点无 audioUnit")
        }
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &id,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr, currentDeviceID() == device else {
            throw SinkError.bindFailed("输出绑定被系统改绑，恢复失败：\(status)")
        }
        Log.line("[audio] 检测到输出被改绑，已恢复 → \(route)")
    }

    func schedule(_ samples: [Int16], completion: @escaping @Sendable () -> Void) throws {
        guard !samples.isEmpty else { completion(); return }
        guard isRunning, let buffer = AVAudioPCMBuffer(pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw SinkError.bindFailed("音频播放器未就绪")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer {
            guard let base = $0.baseAddress else { return }
            buffer.int16ChannelData![0].update(from: base, count: $0.count)
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
    }

    func abortPlayback() {
        player.stop()
        if engine.isRunning { player.play() }
    }

    func shutdown() {
        if let token = engineObserver { NotificationCenter.default.removeObserver(token); engineObserver = nil }
        player.stop(); engine.stop(); engine.reset()
        device = 0
    }

    private func selectOutputDevice(substr: String) throws -> AudioDeviceID {
        var deviceID = try findOutputDevice(substr: substr.lowercased())
        guard let unit = engine.outputNode.audioUnit else {
            throw SinkError.bindFailed("输出节点无 audioUnit")
        }
        let status = AudioUnitSetProperty(unit,
                                          kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0,
                                          &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            throw SinkError.bindFailed("绑定输出设备失败：\(status)")
        }
        return deviceID
    }

    private func findOutputDevice(substr: String) throws -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                                    &addr, 0, nil, &size)
        guard status == noErr else { throw SinkError.enumFailed(status) }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                            &addr, 0, nil, &size, &ids)
        guard status == noErr else { throw SinkError.enumFailed(status) }

        let count = min(ids.count, Int(size) / MemoryLayout<AudioDeviceID>.size)
        for id in ids.prefix(count) {
            guard let deviceName = deviceName(of: id) else { continue }
            let outChannels = outputChannels(of: id)
            guard outChannels >= 2 else { continue }

            if deviceName.lowercased().contains(substr) {
                Log.line("[audio] 选中设备 [\(id)] '\(deviceName)' (\(outChannels) 声道)")
                return id
            }
        }
        throw SinkError.noDevice(substr)
    }

    private func deviceName(of id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    private func outputChannels(of id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr,
              Int(size) >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.bindMemory(to: AudioBufferList.self, capacity: 1))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

enum SinkError: Error, CustomStringConvertible {
    case noDevice(String), bindFailed(String), enumFailed(OSStatus)
    var description: String {
        switch self {
        case .noDevice(let name): return "没有可用的双声道输出匹配「\(name)」；请安装 BlackHole 2ch"
        case .bindFailed(let message): return message
        case .enumFailed(let status): return "枚举音频设备失败：\(status)"
        }
    }
}
