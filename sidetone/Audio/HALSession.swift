import CoreAudio
import Foundation
import os

nonisolated final class HALListener: @unchecked Sendable {
    static let queue = DispatchQueue(label: "Sidetone.HAL.events", qos: .userInitiated)
    private let object: AudioObjectID
    private let property: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, property: AudioObjectPropertyAddress,
         action: @escaping @Sendable () -> Void) throws {
        self.object = object
        self.property = property
        block = { _, _ in action() }
        var address = property
        try HAL.check(AudioObjectAddPropertyListenerBlock(object, &address, Self.queue, block),
                      "Couldn’t observe an audio device property")
    }

    func remove() {
        var address = property
        let status = AudioObjectRemovePropertyListenerBlock(object, &address, Self.queue, block)
        if status != noErr && status != kAudioHardwareBadObjectError && status != kAudioHardwareBadDeviceError {
            deviceLog.error("Listener removal returned \(status)")
        }
    }
}

nonisolated final class RealtimeState: @unchecked Sendable {
    let pointer: OpaquePointer

    init(layout: STLayout) throws {
        guard let pointer = st_create(layout) else { throw AudioFailure("Couldn’t allocate monitor state.") }
        self.pointer = pointer
    }

    deinit { st_destroy(pointer) }
    func disarm() { st_disarm(pointer) }
    var snapshot: STSnapshot { st_snapshot(pointer) }
}

nonisolated enum HALChange: Sendable {
    case outputRoute, topology, input, format, service
}

// Startup owns the session on its setup task. The UI adopts it only after that
// task ends. Event delivery has access to the atomic RT state, not session mutation.
nonisolated final class HALSession: @unchecked Sendable {
    let input: Endpoint
    let output: Endpoint
    let channel: Int
    let trace: StartupTrace
    private(set) var device = AudioObjectID(kAudioObjectUnknown)
    private(set) var rate = 0.0
    private(set) var frames: UInt32 = 0
    private(set) var bufferNote: String?
    private(set) var realtime: RealtimeState?
    private var aggregate = false
    private var aggregateUID: String?
    private var ioProc: AudioDeviceIOProcID?
    private var retainedClient: Unmanaged<RealtimeState>?
    private var started = false
    private(set) var observesOverload = false
    private var listeners: [HALListener] = []

    var clock: String {
        aggregate ? "\(output.name) is the clock source. HAL input drift correction enabled." :
            "Input and output use one Core Audio device."
    }

    init(input: Endpoint, output: Endpoint, channel: Int, trace: StartupTrace) {
        self.input = input
        self.output = output
        self.channel = channel
        self.trace = trace
    }

    func prepare(preferredFrames: UInt32) async throws {
        let distinct = input.id != output.id
        if distinct {
            let uid = "dev.sidetone.\(UUID().uuidString)"
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Sidetone Monitor",
                kAudioAggregateDeviceUIDKey: uid,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceMainSubDeviceKey: output.uid,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: output.uid, kAudioSubDeviceDriftCompensationKey: 0],
                    [kAudioSubDeviceUIDKey: input.uid, kAudioSubDeviceDriftCompensationKey: 1,
                     kAudioSubDeviceDriftCompensationQualityKey: kAudioAggregateDriftCompensationHighQuality]
                ]
            ]
            let status = trace.status("AudioHardwareCreateAggregateDevice") {
                AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device)
            }
            try HAL.check(status, "Couldn’t create the private audio route")
            aggregate = true
            aggregateUID = uid
            // Some drivers publish the stream list on a subsequent run-loop turn.
            trace.begin("Aggregate readiness")
            var ready = false
            for _ in 0..<20 {
                try Task.checkCancellation()
                ready = hasExpectedDevices
                if ready { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard ready else { throw AudioFailure("The private route did not expose both selected devices and a verified clock configuration.") }
            trace.mark("Aggregate ready (device \(device)). \(clock)")
        } else {
            device = input.id
            trace.mark("Using duplex physical device \(device)")
        }

        trace.begin("Nominal rate and buffer negotiation")
        guard let rate = HAL.rate(device), (8_000...384_000).contains(rate) else {
            throw AudioFailure("Core Audio didn’t report a usable sample rate.")
        }
        self.rate = rate
        chooseBuffer(preferredFrames)
        guard let frameCount = HAL.integer(device, kAudioDevicePropertyBufferFrameSize),
              (1...UInt32(STMaxFrames)).contains(frameCount) else {
            throw AudioFailure("The device’s buffer size exceeds Sidetone’s supported range.")
        }
        frames = frameCount
        trace.mark("Route negotiated \(rate) Hz at \(frames) frames")

        trace.begin("Aggregate or duplex stream validation")
        let inLayout = HAL.channels(device, HAL.input)
        let outLayout = HAL.channels(device, HAL.output)
        let expectedInput = (distinct ? output.inputs : []) + input.inputs
        let expectedOutput = output.outputs + (distinct ? input.outputs : [])
        trace.mark("Stream layout in \(inLayout), out \(outLayout)")
        let inputFormatsValid = validStreamFormats(HAL.input, logFormats: true)
        let outputFormatsValid = validStreamFormats(HAL.output, logFormats: true)
        guard inLayout == expectedInput, outLayout == expectedOutput,
              inLayout.count <= 256, outLayout.count <= 256,
              (inLayout + outLayout).allSatisfy({ (1...256).contains($0) }),
              inputFormatsValid, outputFormatsValid,
              let source = HALFormat.channel((distinct ? output.inputCount : 0) + channel, in: inLayout),
              let left = HALFormat.channel(0, in: outLayout),
              let right = HALFormat.channel(1, in: outLayout) else {
            throw AudioFailure("The audio route’s stream layout or PCM format is unsupported. Check both devices in Audio MIDI Setup.")
        }
        let layout = STLayout(input: source, left: left, right: right,
                              inputBuffers: UInt32(inLayout.count), outputBuffers: UInt32(outLayout.count),
                              rampFrames: UInt32((rate * 0.005).rounded()))
        let rt = try RealtimeState(layout: layout)
        realtime = rt
        trace.attach(rt)
        let client = Unmanaged.passRetained(rt)
        let status = trace.status("AudioDeviceCreateIOProcID") {
            AudioDeviceCreateIOProcID(device, st_callback, UnsafeMutableRawPointer(rt.pointer), &ioProc)
        }
        if status != noErr || ioProc == nil {
            client.release()
            try HAL.check(status, "Couldn’t register the audio callback")
            throw AudioFailure("The audio callback ID was unavailable.")
        }
        retainedClient = client
    }

    private var hasExpectedDevices: Bool {
        let active = HAL.array(device, HAL.address(kAudioAggregateDevicePropertyActiveSubDeviceList), of: AudioObjectID.self)
        let full = HAL.reference(device, kAudioAggregateDevicePropertyFullSubDeviceList, as: CFArray.self) as? [String]
        let composition = HAL.reference(device, kAudioAggregateDevicePropertyComposition, as: CFDictionary.self)
            as? [String: Any]
        let entries = composition?[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        let inputSettings = entries?.first { $0[kAudioSubDeviceUIDKey] as? String == input.uid }
        let drift = inputSettings?[kAudioSubDeviceDriftCompensationKey] as? NSNumber
        return Set(active) == Set([input.id, output.id]) && full == [output.uid, input.uid] &&
            HAL.string(device, kAudioAggregateDevicePropertyMainSubDevice) == output.uid && drift?.boolValue == true
    }

    private func chooseBuffer(_ preferred: UInt32) {
        guard let range = HAL.value(device, HAL.address(kAudioDevicePropertyBufferFrameSizeRange),
                                    AudioValueRange()) else {
            if preferred != 0 { bufferNote = "The device didn’t publish a buffer-size range." }
            return
        }
        let current = HAL.integer(device, kAudioDevicePropertyBufferFrameSize)
        let target: UInt32 = preferred == 0 ? 128 : preferred
        if current == target { return }
        guard Double(target) >= range.mMinimum, Double(target) <= range.mMaximum else {
            if preferred != 0 { bufferNote = "The requested buffer size is outside the device’s range." }
            return
        }
        // Automatic may tune a private aggregate. Leave a directly opened device's
        // shared buffer alone unless the user explicitly requests a frame size.
        if preferred == 0 && !aggregate { return }
        let result = HAL.set(device, HAL.address(kAudioDevicePropertyBufferFrameSize), to: target)
        let actual = HAL.integer(device, kAudioDevicePropertyBufferFrameSize)
        if result != noErr || actual != target {
            bufferNote = "Core Audio retained \(actual.map(String.init) ?? "an unknown number of") buffer frames."
        }
    }

    private func validStreamFormats(_ scope: UInt32, logFormats: Bool = false) -> Bool {
        let streams = HAL.streams(device, scope)
        return !streams.isEmpty && streams.allSatisfy {
            guard let format = HAL.value($0, HAL.address(kAudioStreamPropertyVirtualFormat),
                                         AudioStreamBasicDescription()) else { return false }
            if logFormats {
                trace.mark("\(HAL.fourCC(scope)) stream \($0) \(HAL.fourCC(format.mFormatID)), " +
                    "\(format.mSampleRate) Hz, \(format.mChannelsPerFrame) channels, \(format.mBitsPerChannel) bit, " +
                    "flags 0x\(String(format.mFormatFlags, radix: 16)), \(format.mBytesPerFrame) bytes per frame")
            }
            return HALFormat.accepts(format, rate: rate)
        }
    }

    func begin(onChange: @escaping @Sendable (HALChange) -> Void) throws {
        guard let realtime, let ioProc else { throw AudioFailure("The audio route hasn’t been prepared.") }
        func observe(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, _ event: HALChange,
                     required: Bool = false, probe: (@Sendable () -> Bool)? = nil) throws {
            let address = "\(object) \(HAL.fourCC(property.mSelector))/\(HAL.fourCC(property.mScope))/\(property.mElement)"
            guard required || trace.measure("AudioObjectHasProperty \(address)", { HAL.has(object, property) }) else { return }
            let listener = try trace.measure("AudioObjectAddPropertyListenerBlock \(address)") {
                try HALListener(object: object, property: property) { [trace] in
                    if probe?() == false { return }
                    realtime.disarm()
                    trace.mark("Disarm requested by \(event) (\(address))")
                    onChange(event)
                }
            }
            listeners.append(listener)
        }
        try observe(HAL.system, HAL.address(kAudioHardwarePropertyServiceRestarted), .service, required: true)
        let inputID = input.id
        let outputID = output.id
        try observe(HAL.system, HAL.address(kAudioHardwarePropertyDevices), .topology, required: true) {
            // The aggregate itself and unrelated devices can generate this event.
            // Use membership here. The selected route has dedicated source and alive listeners.
            let ids = HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)
            return !ids.isEmpty && (!ids.contains(inputID) || !ids.contains(outputID))
        }
        try observe(outputID, HAL.address(kAudioDevicePropertyDeviceIsAlive), .outputRoute, required: true)
        // Drivers can publish data source or jack state on the device or on a numbered output element.
        for element in OutputRoute.elements {
            try observe(outputID, HAL.address(kAudioDevicePropertyDataSource, HAL.output, element), .outputRoute)
            try observe(outputID, HAL.address(kAudioDevicePropertyJackIsConnected, HAL.output, element), .outputRoute)
        }
        for stream in trace.measure("Read output stream IDs \(outputID)", { HAL.streams(outputID, HAL.output) }) {
            try observe(stream, HAL.address(kAudioStreamPropertyTerminalType), .outputRoute)
        }
        if inputID != outputID {
            try observe(inputID, HAL.address(kAudioDevicePropertyDeviceIsAlive), .input, required: true)
        }
        try observe(inputID, HAL.address(kAudioDevicePropertyDataSource, HAL.input), .input)

        for id in Set([inputID, outputID, device]) {
            try observe(id, HAL.address(kAudioDevicePropertyNominalSampleRate), .format)
            try observe(id, HAL.address(kAudioDevicePropertyBufferFrameSize), .format)
            let scopes = id == device ? [HAL.input, HAL.output] :
                (id == inputID ? [HAL.input] : [HAL.output])
            for scope in scopes {
                try observe(id, HAL.address(kAudioDevicePropertyStreams, scope), .format)
                for stream in trace.measure("Read stream IDs \(id)/\(HAL.fourCC(scope))", { HAL.streams(id, scope) }) {
                    let format = id == device ? kAudioStreamPropertyVirtualFormat : kAudioStreamPropertyPhysicalFormat
                    try observe(stream, HAL.address(format), .format)
                }
            }
        }
        if aggregate {
            try observe(device, HAL.address(kAudioAggregateDevicePropertyActiveSubDeviceList), .format)
            try observe(device, HAL.address(kAudioAggregateDevicePropertyComposition), .format)
        }

        trace.begin("Pre-start route revalidation")
        guard routeUnchanged, HAL.rate(device) == rate,
              HAL.integer(device, kAudioDevicePropertyBufferFrameSize) == frames,
              validStreamFormats(HAL.input), validStreamFormats(HAL.output),
              !aggregate || hasExpectedDevices else {
            throw AudioFailure("The audio route changed during startup. Check the devices and start again.")
        }
        observesOverload = trace.status("Register overload listener") {
            st_observe_overload(device, realtime.pointer)
        } == noErr
        if !observesOverload { engineLog.debug("The audio route doesn’t expose overload notifications") }
        try Task.checkCancellation()
        let startStatus = trace.status("AudioDeviceStart") { AudioDeviceStart(device, ioProc) }
        try HAL.check(startStatus, "Couldn’t start Core Audio monitoring")
        started = true
        trace.sample()
        try Task.checkCancellation()
        trace.begin("Post-start route revalidation")
        guard routeUnchanged, !st_is_disarmed(realtime.pointer),
              HAL.rate(device) == rate, HAL.integer(device, kAudioDevicePropertyBufferFrameSize) == frames,
              validStreamFormats(HAL.input), validStreamFormats(HAL.output),
              !aggregate || hasExpectedDevices else {
            throw AudioFailure("The audio route changed during startup. Check the devices and start again.")
        }
    }

    func waitForTransport() async throws {
        trace.begin("Live callback and frame confirmation")
        let deadline = ContinuousClock.now + .seconds(4)
        var progress = TransportProgress()
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard let realtime, let snapshot = trace.sample(),
                  !st_is_disarmed(realtime.pointer), snapshot.layoutFaults == 0 else {
                throw AudioFailure("Core Audio invalidated the route before it delivered usable audio buffers.")
            }
            if progress.confirmed(callbacks: snapshot.callbacks, input: snapshot.inputFrames, output: snapshot.outputFrames) {
                trace.mark("Transport confirmed (\(snapshot.callbacks) callbacks, \(snapshot.inputFrames) input frames, " +
                    "\(snapshot.outputFrames) output frames)")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw AudioFailure("Core Audio started but did not deliver advancing callbacks, input frames, and output frames.")
    }

    var routeUnchanged: Bool {
        guard let current = Endpoint(id: output.id) else { return false }
        return current.uid == output.uid && current.outputs == output.outputs &&
               current.route == output.route && current.selectableOutput
    }

    // Stop the callback before releasing its retained state. On a driver error keep
    // the registration and its safely disarmed context so teardown can be retried.
    @discardableResult
    func close(serviceReset: Bool = false) -> Bool {
        trace.mark("Teardown entered (service reset \(serviceReset))")
        realtime?.disarm()
        trace.sample()
        trace.begin("Remove HAL property listeners")
        listeners.forEach { $0.remove() }
        listeners.removeAll()
        if let ioProc {
            if started && !serviceReset {
                let status = trace.status("AudioDeviceStop") { AudioDeviceStop(device, ioProc) }
                if status != noErr { engineLog.error("AudioDeviceStop returned \(status)") }
            }
            started = false
            let status = serviceReset ? noErr : trace.status("AudioDeviceDestroyIOProcID") {
                AudioDeviceDestroyIOProcID(device, ioProc)
            }
            guard status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError else {
                engineLog.error("AudioDeviceDestroyIOProcID returned \(status)")
                return false
            }
            self.ioProc = nil
        }
        if observesOverload, let realtime {
            let status = serviceReset ? noErr : trace.status("Remove overload listener") {
                st_remove_overload_observer(device, realtime.pointer)
            }
            guard status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError else {
                engineLog.error("Overload listener removal returned \(status)")
                return false
            }
            observesOverload = false
        }
        retainedClient?.release()
        retainedClient = nil
        if aggregate {
            // A server restart invalidates old IDs, which may be reused by new objects.
            let status = serviceReset || HAL.string(device, kAudioDevicePropertyDeviceUID) != aggregateUID
                ? noErr : trace.status("AudioHardwareDestroyAggregateDevice") { AudioHardwareDestroyAggregateDevice(device) }
            guard status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError else {
                engineLog.error("AudioHardwareDestroyAggregateDevice returned \(status)")
                return false
            }
            aggregate = false
        }
        trace.sample()
        trace.mark("Teardown complete")
        return true
    }
}
