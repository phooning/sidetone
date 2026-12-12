import CoreAudio
import Foundation
import os

nonisolated let deviceLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sidetone", category: "Devices")
nonisolated let engineLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sidetone", category: "Engine")
nonisolated let recoveryLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sidetone", category: "Recovery")
nonisolated let diagnosticsLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sidetone", category: "Diagnostics")

nonisolated struct AudioFailure: LocalizedError {
    let message: String
    let status: OSStatus?

    init(_ message: String, status: OSStatus? = nil) {
        self.message = message
        self.status = status
    }

    var errorDescription: String? {
        guard let status else { return message }
        let code = UInt32(bitPattern: status).bigEndian
        let fourCC = withUnsafeBytes(of: code) { String(bytes: $0, encoding: .ascii) }
        if let fourCC, fourCC.utf8.allSatisfy({ 32...126 ~= $0 }) {
            return "\(message) (Core Audio '\(fourCC)')."
        }
        return "\(message) (Core Audio \(status))."
    }
}

nonisolated enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let input = kAudioObjectPropertyScopeInput
    static let output = kAudioObjectPropertyScopeOutput

    static func address(_ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal,
                        _ element: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func fourCC(_ value: UInt32) -> String {
        withUnsafeBytes(of: value.bigEndian) { bytes in
            if bytes.allSatisfy({ 32...126 ~= $0 }), let string = String(bytes: bytes, encoding: .ascii) {
                return string
            }
            return String(value)
        }
    }

    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw AudioFailure(operation, status: status) }
    }

    // Use only with the trivial scalar and C-struct types declared by the HAL property.
    static func value<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var property = property
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    static func integer(_ object: AudioObjectID, _ selector: UInt32,
                        _ scope: UInt32 = kAudioObjectPropertyScopeGlobal, _ element: UInt32 = 0) -> UInt32? {
        value(object, address(selector, scope, element), UInt32(0))
    }

    static func rate(_ object: AudioObjectID, _ selector: UInt32 = kAudioDevicePropertyNominalSampleRate) -> Double? {
        guard let rate = value(object, address(selector), Double(0)), rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    static func reference<T: AnyObject>(_ object: AudioObjectID, _ selector: UInt32, as: T.Type) -> T? {
        var property = address(selector)
        var reference: Unmanaged<T>?
        var size = UInt32(MemoryLayout.size(ofValue: reference))
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &reference) == noErr else { return nil }
        return reference?.takeRetainedValue()
    }

    static func string(_ object: AudioObjectID, _ selector: UInt32) -> String? {
        reference(object, selector, as: CFString.self).map { $0 as String }
    }

    static func array<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, of type: T.Type) -> [T] {
        var property = property
        var size: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
              size > 0, size <= 65_536, Int(size).isMultiple(of: stride) else { return [] }
        let storage = UnsafeMutablePointer<T>.allocate(capacity: Int(size) / stride)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, storage) == noErr else { return [] }
        return Array(UnsafeBufferPointer(start: storage, count: Int(size) / stride))
    }

    static func channels(_ object: AudioObjectID, _ scope: UInt32) -> [UInt32] {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
              size >= MemoryLayout<UInt32>.size,
              size <= 65_536 else { return [] }
        let initialSize = Int(size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: initialSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, raw) == noErr,
              size <= initialSize else { return [] }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        guard Int(size) >= offset,
              Int(list.pointee.mNumberBuffers) <= (Int(size) - offset) / MemoryLayout<AudioBuffer>.stride else { return [] }
        return UnsafeMutableAudioBufferListPointer(list).map(\.mNumberChannels)
    }

    static func streams(_ object: AudioObjectID, _ scope: UInt32) -> [AudioObjectID] {
        array(object, address(kAudioDevicePropertyStreams, scope), of: AudioObjectID.self)
    }

    @discardableResult
    static func set<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, to value: T) -> OSStatus {
        var property = property
        var settable = DarwinBoolean(false)
        let status = AudioObjectIsPropertySettable(object, &property, &settable)
        guard status == noErr else { return status }
        guard settable.boolValue else { return kAudioHardwareIllegalOperationError }
        var value = value
        return withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(object, &property, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
    }

    static func has(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        return AudioObjectHasProperty(object, &property)
    }
}

nonisolated struct Endpoint: Identifiable, Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transport: UInt32
    let inputs: [UInt32]
    let outputs: [UInt32]
    let route: OutputRoute

    var inputCount: Int { Int(inputs.reduce(0, +)) }
    var outputCount: Int { Int(outputs.reduce(0, +)) }
    var selectableOutput: Bool { outputCount >= 2 && route.permitted }

    init?(id: AudioObjectID) {
        guard HAL.integer(id, kAudioDevicePropertyDeviceIsAlive) == 1,
              let uid = HAL.string(id, kAudioDevicePropertyDeviceUID),
              let name = HAL.string(id, kAudioObjectPropertyName) else { return nil }
        let transport = HAL.integer(id, kAudioDevicePropertyTransportType) ?? 0
        // Exclude aggregates and multi-output devices whose physical routes cannot be pinned here.
        guard HAL.integer(id, kAudioObjectPropertyClass) != kAudioAggregateDeviceClassID,
              transport != kAudioDeviceTransportTypeAggregate,
              transport != kAudioDeviceTransportTypeVirtual else { return nil }
        self.id = id
        self.uid = uid
        self.name = name
        self.transport = transport
        inputs = HAL.channels(id, HAL.input)
        outputs = HAL.channels(id, HAL.output)
        route = OutputRoute(device: id, transport: transport, layout: outputs)
    }

    static func catalog() -> [Self] {
        HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)
            .compactMap(Self.init)
            .filter { $0.inputCount > 0 || $0.outputCount > 0 }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func selected(_ uid: String, in devices: [Self], output: Bool) -> Self? {
        devices.first { $0.uid == uid && (output ? $0.selectableOutput : $0.inputCount > 0) }
    }
}

nonisolated struct OutputRoute: Equatable {
    let sources: [UInt32?]
    let jacks: [UInt32?]
    let terminals: [UInt32?]
    let permitted: Bool

    static let elements: [UInt32] = [0, 1, 2]

    init(device: AudioObjectID, transport: UInt32, layout: [UInt32]) {
        sources = Self.elements.map { HAL.integer(device, kAudioDevicePropertyDataSource, HAL.output, $0) }
        jacks = Self.elements.map { HAL.integer(device, kAudioDevicePropertyJackIsConnected, HAL.output, $0) }
        terminals = HAL.streams(device, HAL.output).map { HAL.integer($0, kAudioStreamPropertyTerminalType) }
        permitted = Self.allowsPlayback(builtIn: transport == kAudioDeviceTransportTypeBuiltIn,
                                        layout: layout, sources: sources, jacks: jacks, terminals: terminals,
                                        uid: HAL.string(device, kAudioDevicePropertyDeviceUID))
    }

    static func allowsPlayback(builtIn: Bool, layout: [UInt32], sources: [UInt32?], jacks: [UInt32?],
                               terminals: [UInt32?], uid: String?) -> Bool {
        guard layout.reduce(0, +) >= 2 else { return false }
        guard builtIn else { return true }
        // Require a dedicated headphone endpoint, or a driver that explicitly reports
        // headphones as the active source on a shared endpoint. Names may be localized.
        let headphoneSource: UInt32 = 0x6864706E // 'hdpn'
        let speakerSource: UInt32 = 0x6973706B    // 'ispk'
        let active = sources.compactMap { $0 }
        guard !jacks.contains(0), !active.contains(speakerSource) else { return false }
        if active.contains(headphoneSource) { return true }
        return (uid == "BuiltInHeadphoneOutputDevice" || jacks.contains(1)) &&
            !terminals.isEmpty && terminals.allSatisfy { $0 == kAudioStreamTerminalTypeHeadphones }
    }
}

nonisolated struct DeviceDetails: Codable {
    let name: String
    let uid: String
    let channels: Int
    let rate: Double?
    let actualRate: Double?
    let clockDomain: UInt32?
    let supportedRates: [String]
    let frames: UInt32?
    let frameRange: String?
    let safetyOffset: UInt32?
    let deviceLatency: UInt32?
    let streamLatency: UInt32?

    init(endpoint: Endpoint, scope: UInt32, channel: Int) {
        let id = endpoint.id
        name = endpoint.name
        uid = endpoint.uid
        channels = scope == HAL.input ? endpoint.inputCount : endpoint.outputCount
        rate = HAL.rate(id)
        actualRate = HAL.rate(id, kAudioDevicePropertyActualSampleRate)
        clockDomain = HAL.integer(id, kAudioDevicePropertyClockDomain)
        supportedRates = HAL.array(id, HAL.address(kAudioDevicePropertyAvailableNominalSampleRates), of: AudioValueRange.self)
            .map(Self.describe)
        frames = HAL.integer(id, kAudioDevicePropertyBufferFrameSize)
        frameRange = HAL.value(id, HAL.address(kAudioDevicePropertyBufferFrameSizeRange), AudioValueRange()).map(Self.describe)
        safetyOffset = HAL.integer(id, kAudioDevicePropertySafetyOffset, scope)
        deviceLatency = HAL.integer(id, kAudioDevicePropertyLatency, scope)
        let streams = HAL.streams(id, scope)
        let selected = streams.last {
            guard let first = HAL.integer($0, kAudioStreamPropertyStartingChannel) else { return false }
            return Int(first) <= channel + 1
        }
        streamLatency = selected.flatMap { HAL.integer($0, kAudioStreamPropertyLatency) }
    }

    private static func describe(_ range: AudioValueRange) -> String {
        let minimum = String(format: "%.0f", range.mMinimum)
        let maximum = String(format: "%.0f", range.mMaximum)
        return minimum == maximum ? minimum : "\(minimum)–\(maximum)"
    }
}
