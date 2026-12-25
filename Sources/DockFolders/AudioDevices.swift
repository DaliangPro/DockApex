import AppKit
import CoreAudio
import IOKit.ps

struct AudioDevice: Equatable, Sendable, Identifiable {
    var id: AudioDeviceID
    var name: String
    var symbol: String
}

/// 声音此刻的样子。
struct AudioState: Equatable, Sendable {
    var outputs: [AudioDevice] = [], inputs: [AudioDevice] = []
    var output: AudioDeviceID?, input: AudioDeviceID?
    /// 0～1；nil 是这个设备的音量电脑调不了（多数显示器）。
    var volume: Double?
    var isMuted = false
    var canMute = false
    var current: AudioDevice? { outputs.first { $0.id == output } }
}

enum AudioCommand: Equatable, Sendable { case volume(Double), mute(Bool), output(AudioDeviceID), input(AudioDeviceID) }

/// 读写系统的声音设备。都在自己的队列里做：声音服务忙的时候一次读取会等很久，不能占着主线程。
final class AudioDeviceEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.daliang.dockfolders.audio", qos: .userInitiated)
    private let onState: @MainActor @Sendable (AudioState) -> Void
    private var listeners: [(object: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private var watchedOutput: AudioDeviceID?
    private var refreshQueued = false, stopped = false
    /// 还没送出去的音量：拖动时只送最新的一个。
    private var pendingVolume: Double?

    /// 主音量：左右声道一起调，保持平衡。
    private static let mainVolume = AudioObjectPropertySelector(0x766D_7663)

    init(onState: @escaping @MainActor @Sendable (AudioState) -> Void) { self.onState = onState }

    func start() {
        queue.async { [self] in
            for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
                listen(AudioObjectID(kAudioObjectSystemObject), Self.address(selector))
            }
            publish()
        }
    }
    func stop() {
        queue.async { [self] in stopped = true; removeListeners { _ in true } }
    }

    func perform(_ command: AudioCommand) {
        queue.async { [self] in
            switch command {
            case .volume(let value):
                let queued = pendingVolume != nil
                pendingVolume = value
                if !queued { queue.async { [self] in applyVolume() } }
            case .mute(let on): if let device = Self.defaultDevice(input: false) { Self.set(device, Self.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), UInt32(on ? 1 : 0)) }
            case .output(let id): Self.set(AudioObjectID(kAudioObjectSystemObject), Self.address(kAudioHardwarePropertyDefaultOutputDevice), id)
            case .input(let id): Self.set(AudioObjectID(kAudioObjectSystemObject), Self.address(kAudioHardwarePropertyDefaultInputDevice), id)
            }
            refresh()
        }
    }
    private func applyVolume() {
        guard let value = pendingVolume, let device = Self.defaultDevice(input: false) else { pendingVolume = nil; return }
        pendingVolume = nil
        Self.set(device, Self.address(Self.mainVolume, kAudioObjectPropertyScopeOutput), Float32(max(0, min(1, value))))
        let mute = Self.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        // 和键盘上的音量键一样，静音时调大就取消静音。
        if value > 0, Self.value(device, mute, UInt32(0)) == 1 { Self.set(device, mute, UInt32(0)) }
    }

    // MARK: 监听

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr { listeners.append((object, address, block)) }
    }
    private func removeListeners(where matches: (AudioObjectID) -> Bool) {
        listeners.removeAll { listener in
            guard matches(listener.object) else { return false }
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.object, &address, queue, listener.block)
            return true
        }
    }
    /// 一次变化会连着来好几个通知，合成一次读。
    private func refresh() {
        guard !refreshQueued, !stopped else { return }
        refreshQueued = true
        queue.asyncAfter(deadline: .now() + 0.03) { [self] in refreshQueued = false; publish() }
    }
    private func publish() {
        guard !stopped else { return }
        let state = Self.read(), onState = onState
        if state.output != watchedOutput {
            if let old = watchedOutput { removeListeners { $0 == old } }
            watchedOutput = state.output
            if let device = state.output {
                listen(device, Self.address(Self.mainVolume, kAudioObjectPropertyScopeOutput))
                listen(device, Self.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput))
            }
        }
        Task { @MainActor in onState(state) }
    }

    // MARK: 读取

    static func read() -> AudioState {
        var state = AudioState()
        state.output = defaultDevice(input: false); state.input = defaultDevice(input: true)
        var address = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return state }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return state }
        for id in ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size) {
            for input in [false, true] where hasStreams(id, input: input) {
                // 会议软件装的虚拟声卡不列；正在用的一定列出来，否则没有哪一项打勾。
                let transport = value(id, Self.address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
                let isCurrent = id == (input ? state.input : state.output)
                guard isCurrent || transport != kAudioDeviceTransportTypeVirtual && value(id, Self.address(kAudioDevicePropertyIsHidden), UInt32(0)) != 1 else { continue }
                let name = string(id, kAudioObjectPropertyName) ?? "未命名设备", uid = string(id, kAudioDevicePropertyDeviceUID) ?? ""
                let device = describe(id: id, name: name, uid: uid, transport: transport, input: input)
                if input { state.inputs.append(device) } else { state.outputs.append(device) }
            }
        }
        if let output = state.output {
            var volume = Self.address(mainVolume, kAudioObjectPropertyScopeOutput), settable = DarwinBoolean(false)
            if AudioObjectHasProperty(output, &volume), AudioObjectIsPropertySettable(output, &volume, &settable) == noErr, settable.boolValue {
                state.volume = value(output, volume, Float32(0)).map(Double.init)
            }
            var mute = Self.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
            state.canMute = AudioObjectHasProperty(output, &mute)
            state.isMuted = state.canMute && value(output, mute, UInt32(0)) == 1
        }
        return state
    }

    /// 名字和图标：内建的叫“本机扬声器”“本机麦克风”，其余用设备自己的名字。
    static func describe(id: AudioDeviceID, name: String, uid: String, transport: UInt32, input: Bool, isLaptop: Bool = isLaptop) -> AudioDevice {
        let lower = name.lowercased()
        func device(_ name: String, _ symbol: String) -> AudioDevice { .init(id: id, name: name, symbol: symbol) }
        if transport == kAudioDeviceTransportTypeBuiltIn {
            if input { return device(uid.contains("BuiltInMicrophone") ? "本机麦克风" : name, "mic.fill") }
            return uid.contains("BuiltInSpeaker") ? device("本机扬声器", isLaptop ? "laptopcomputer" : "desktopcomputer") : device(name, "headphones")
        }
        for (key, symbol) in [("airpods pro", "airpodspro"), ("airpods max", "airpodsmax"), ("airpods", "airpods"), ("homepod", "homepod.fill"), ("iphone", "iphone")] where lower.contains(key) {
            return device(name, symbol)
        }
        if input { return device(name, "mic.fill") }
        return switch transport {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeThunderbolt: device(name, "display")
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: device(name, "headphones")
        case kAudioDeviceTransportTypeAirPlay: device(name, "airplayaudio")
        default: device(name, "hifispeaker.fill")
        }
    }
    static let isLaptop: Bool = {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return list.contains { (IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any])?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
    }()

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func value<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var address = address, value = initial, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
    private static func set<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) {
        var address = address, value = value
        AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }
    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size), text: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &text) == noErr else { return nil }
        return text?.takeRetainedValue() as String?
    }
    private static func defaultDevice(input: Bool) -> AudioDeviceID? {
        let id = value(AudioObjectID(kAudioObjectSystemObject), address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice), AudioDeviceID(0))
        return id == 0 ? nil : id
    }
    private static func hasStreams(_ id: AudioDeviceID, input: Bool) -> Bool {
        var address = address(kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput), size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }
}
