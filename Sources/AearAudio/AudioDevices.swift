import AVFoundation
import CoreAudio

public struct InputDevice: Sendable, Identifiable, Equatable {
    public let id: String
    /// Stable CoreAudio device UID across reconnects and reboots.
    public let uid: String
    public let deviceID: AudioDeviceID
    public let name: String
    public let manufacturer: String
    public let transport: String
    public let isDefault: Bool
    public let isRunningSomewhere: Bool

    public var isVirtual: Bool {
        transport == "虚拟"
            || transport == "聚合设备"
            || AudioDevices.isInternalSystemTap(uid: uid, name: name)
    }

    public var isBluetooth: Bool {
        transport == "蓝牙"
    }

    public var isDedicatedWirelessMic: Bool {
        AudioDevices.isWirelessMicOnlyDevice(name: name, uid: uid)
    }

    public var isKnownNonBluetoothHardware: Bool {
        guard !isVirtual, !isBluetooth, transport != "未知" else { return false }
        let isRawHex = transport.count == 8 && transport.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
        return !isRawHex
    }

    public init(
        id: String,
        uid: String,
        deviceID: AudioDeviceID,
        name: String,
        manufacturer: String,
        transport: String,
        isDefault: Bool,
        isRunningSomewhere: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.deviceID = deviceID
        self.name = name
        self.manufacturer = manufacturer
        self.transport = transport
        self.isDefault = isDefault
        self.isRunningSomewhere = isRunningSomewhere
    }
}

public struct OutputDevice: Sendable, Identifiable, Equatable {
    public let id: String
    public let uid: String
    public let deviceID: AudioDeviceID
    public let name: String
    public let manufacturer: String
    public let transport: String
    public let isDefault: Bool
    public let isRunningSomewhere: Bool

    public var isVirtual: Bool {
        transport == "虚拟"
            || transport == "聚合设备"
            || AudioDevices.isInternalSystemTap(uid: uid, name: name)
    }

    public var isBluetooth: Bool {
        transport == "蓝牙"
    }

    public var isWirelessMicReceiver: Bool {
        AudioDevices.isWirelessMicOnlyDevice(name: name, uid: uid)
    }

    public init(
        id: String,
        uid: String,
        deviceID: AudioDeviceID,
        name: String,
        manufacturer: String,
        transport: String,
        isDefault: Bool,
        isRunningSomewhere: Bool = false
    ) {
        self.id = id
        self.uid = uid
        self.deviceID = deviceID
        self.name = name
        self.manufacturer = manufacturer
        self.transport = transport
        self.isDefault = isDefault
        self.isRunningSomewhere = isRunningSomewhere
    }
}

/// Input devices as CoreAudio sees them — the same list AVAudioEngine picks from.
public enum AudioDevices {
    public static func isInternalSystemTap(uid: String, name: String) -> Bool {
        let lowerUID = uid.lowercased()
        return lowerUID.hasPrefix("com.four.aear.systap.")
            || lowerUID.hasPrefix("com.four.earpiece.systap.")
            || name == "A-ear System Audio"
    }

    /// Dedicated wireless lavalier microphone receivers that expose a dummy HFP output endpoint
    /// without an actual speaker or earpiece (e.g. DJI Mic Mini, Rode Wireless GO, Hollyland Lark).
    public static func isWirelessMicOnlyDevice(name: String, uid: String) -> Bool {
        let haystack = "\(name) \(uid)".lowercased()
        let markers = [
            "dji mic",
            "wireless go",
            "wireless me",
            "wireless pro",
            "hollyland",
            "lark m",
            "lark max",
            "lark c",
            "boya",
        ]
        return markers.contains { haystack.contains($0) }
    }

    public static func inputs() -> [InputDevice] {
        let defaultID = defaultInputID
        return allDeviceIDs()
            .filter { inputChannelCount($0) > 0 }
            .map { device($0, isDefault: $0 == defaultID) }
            .filter { !isInternalSystemTap(uid: $0.uid, name: $0.name) }
            .sorted { lhs, rhs in
                if lhs.isVirtual != rhs.isVirtual { return !lhs.isVirtual }
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    public static func outputs() -> [OutputDevice] {
        let defaultID = defaultOutputID
        return allDeviceIDs()
            .filter { outputChannelCount($0) > 0 }
            .map { outputDevice($0, isDefault: $0 == defaultID) }
            .filter { !isInternalSystemTap(uid: $0.uid, name: $0.name) }
            .sorted { lhs, rhs in
                let lhsReal = !lhs.isVirtual && !lhs.isWirelessMicReceiver
                let rhsReal = !rhs.isVirtual && !rhs.isWirelessMicReceiver
                if lhsReal != rhsReal { return lhsReal }
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    /// Picks the best automatic microphone when the user chooses "auto-detect / follow system default".
    /// During an active call, follows whichever physical microphone the call app is actively capturing
    /// from (including Bluetooth headsets and wireless lavalier mics). Outside calls, preserves A2DP
    /// stereo playback on Bluetooth headphones when a wired/built-in mic is connected.
    public static func preferredAutomaticInput(from candidates: [InputDevice]? = nil, inCall: Bool = false) -> InputDevice? {
        let all = (candidates ?? inputs()).filter { !isInternalSystemTap(uid: $0.uid, name: $0.name) }
        guard !all.isEmpty else { return nil }
        if inCall {
            if let activeDefault = all.first(where: { $0.isDefault && !$0.isVirtual && $0.isRunningSomewhere }) {
                return activeDefault
            }
            if let activePhysical = all.first(where: { !$0.isVirtual && $0.isRunningSomewhere }) {
                return activePhysical
            }
            if let sysDefault = all.first(where: { $0.isDefault && !$0.isVirtual }) {
                return sysDefault
            }
        }
        if let sysDefault = all.first(where: { $0.isDefault && !$0.isVirtual }) {
            if !sysDefault.isBluetooth || sysDefault.isDedicatedWirelessMic {
                return sysDefault
            }
            if let nonBluetoothPhysical = all.first(where: { $0.isKnownNonBluetoothHardware }) {
                return nonBluetoothPhysical
            }
            return sysDefault
        }
        if let nonBluetoothPhysical = all.first(where: { $0.isKnownNonBluetoothHardware }) {
            return nonBluetoothPhysical
        }
        if let firstPhysical = all.first(where: { !$0.isVirtual }) {
            return firstPhysical
        }
        return all.first(where: { $0.isDefault }) ?? all.first
    }

    /// Picks the best real speaker or headphone output, avoiding dummy HFP outputs exposed by
    /// wireless lavalier microphone receivers (e.g. DJI Mic Mini).
    public static func preferredAutomaticOutput(from candidates: [OutputDevice]? = nil) -> OutputDevice? {
        let all = (candidates ?? outputs()).filter { !isInternalSystemTap(uid: $0.uid, name: $0.name) }
        guard !all.isEmpty else { return nil }
        if let current = all.first(where: { $0.isDefault && !$0.isVirtual && !$0.isWirelessMicReceiver }) {
            return current
        }
        if let builtIn = all.first(where: { !$0.isVirtual && !$0.isWirelessMicReceiver && $0.transport == "内置" }) {
            return builtIn
        }
        if let directAudio = all.first(where: {
            !$0.isVirtual && !$0.isWirelessMicReceiver && $0.transport != "HDMI" && $0.transport != "DisplayPort"
        }) {
            return directAudio
        }
        if let displayAudio = all.first(where: { !$0.isVirtual && !$0.isWirelessMicReceiver }) {
            return displayAudio
        }
        return all.first(where: { !$0.isVirtual }) ?? all.first
    }

    public static var defaultOutputID: AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else { return nil }
        return deviceID
    }

    public static var defaultOutputName: String {
        guard let deviceID = defaultOutputID else { return "未设置" }
        return name(of: deviceID)
    }

    @discardableResult
    public static func setDefaultOutput(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var id = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sysAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let s1 = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &outAddr, 0, nil, size, &id)
        _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, size, &id)
        return s1 == noErr
    }

    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
        inputs().first(where: { $0.uid == uid })?.deviceID
    }

    public static func device(forUID uid: String) -> InputDevice? {
        inputs().first(where: { $0.uid == uid })
    }

    public static var defaultInputID: AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else { return nil }
        return deviceID
    }

    public static var defaultInputName: String {
        guard let deviceID = defaultInputID else { return "未设置" }
        return name(of: deviceID)
    }

    /// Devices with input channels that are real hardware — not a virtual device some app installed.
    /// Mac mini has no built-in microphone, so this can be empty on a perfectly working Mac.
    public static func physicalInputs() -> [InputDevice] {
        inputs().filter { $0.transport != "虚拟" && $0.transport != "聚合设备" }
    }

    /// Returns true when the CoreAudio input device reports hardware/driver input mute
    /// (e.g. physical mute button on USB conference speakerphones or headsets).
    public static func isInputMuted(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        let elements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1]
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: element
            )
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr, muted != 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Details

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func inputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        channelCount(deviceID, scope: kAudioObjectPropertyScopeInput)
    }

    private static func outputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput)
    }

    private static func channelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard let base = raw.baseAddress,
              AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, base) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(base.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        integer(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0
    }

    private static func device(_ deviceID: AudioDeviceID, isDefault: Bool) -> InputDevice {
        let uid = string(deviceID, kAudioDevicePropertyDeviceUID, fallback: String(deviceID))
        return InputDevice(
            id: uid,
            uid: uid,
            deviceID: deviceID,
            name: string(deviceID, kAudioObjectPropertyName, fallback: "设备 \(deviceID)"),
            manufacturer: string(deviceID, kAudioObjectPropertyManufacturer, fallback: ""),
            transport: transportName(integer(deviceID, kAudioDevicePropertyTransportType)),
            isDefault: isDefault,
            isRunningSomewhere: isDeviceRunningSomewhere(deviceID)
        )
    }

    private static func outputDevice(_ deviceID: AudioDeviceID, isDefault: Bool) -> OutputDevice {
        let uid = string(deviceID, kAudioDevicePropertyDeviceUID, fallback: String(deviceID))
        return OutputDevice(
            id: uid,
            uid: uid,
            deviceID: deviceID,
            name: string(deviceID, kAudioObjectPropertyName, fallback: "设备 \(deviceID)"),
            manufacturer: string(deviceID, kAudioObjectPropertyManufacturer, fallback: ""),
            transport: transportName(integer(deviceID, kAudioDevicePropertyTransportType)),
            isDefault: isDefault,
            isRunningSomewhere: isDeviceRunningSomewhere(deviceID)
        )
    }

    public static func name(of deviceID: AudioDeviceID) -> String {
        string(deviceID, kAudioObjectPropertyName, fallback: "设备 \(deviceID)")
    }

    private static func string(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector, fallback: String) -> String {
        // The out parameter is a CFString that CoreAudio hands over unretained.
        var value: Unmanaged<CFString>?
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr, let value else { return fallback }
        return value.takeUnretainedValue() as String
    }

    private static func integer(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var value: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    public static func transportName(_ code: UInt32) -> String {
        switch code {
        case kAudioDeviceTransportTypeUnknown: return "未知"
        case kAudioDeviceTransportTypeBuiltIn, 0x626C7420: return "内置"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeVirtual: return "虚拟"
        case kAudioDeviceTransportTypeAggregate, 0x61676772: return "聚合设备"
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE: return "蓝牙"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeThunderbolt, 0x74686E64: return "雷雳"
        case kAudioDeviceTransportTypeAVB, 0x61766220: return "AVB"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "连续互通"
        default: return String(format: "%08x", code)
        }
    }
}

/// Calls back when the default input device changes or devices come and go — a microphone
/// plugged in, unplugged, or chosen in System Settings.
public final class InputDeviceObserver: @unchecked Sendable {
    private static let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDevices,
    ]

    private let queue = DispatchQueue(label: "com.four.aear.device-observer")
    private var blocks: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock] = [:]

    public init() {}

    /// The handler runs on a private queue, once per change.
    public func start(_ handler: @escaping @Sendable () -> Void) {
        guard blocks.isEmpty else { return }
        for selector in Self.selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr else { continue }
            blocks[selector] = block
        }
    }

    public func stop() {
        for (selector, block) in blocks {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
        blocks.removeAll()
    }

    deinit {
        stop()
    }
}
