import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import os

nonisolated extension MicrophoneAuthorization {
    static var current: Self {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: .undetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
    }
}

/// The selected device could not be resolved when (re)opening the route.
private struct RouteUnavailable: LocalizedError {
    var errorDescription: String? { "The selected audio route is unavailable. Reconnect the device and start again." }
}

@MainActor
final class MonitorModel: ObservableObject {
    @Published private(set) var phase = EnginePhase.stopped
    @Published private(set) var status = "Choose an input and an output."
    @Published private(set) var devices: [Endpoint] = []
    @Published private(set) var configuration: MonitorConfiguration
    @Published private(set) var microphoneAuthorization = MicrophoneAuthorization.undetermined
    private let defaults: UserDefaults?
    @Published private(set) var muted = false

    private var session: HALSession?
    private var lifecycle: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var startupDeadline: Task<Void, Never>?
    private var closing: Task<Bool, Never>?
    private var startupTraces: [StartupTrace] = []
    private var catalogTask: Task<Void, Never>?
    private var needsCatalogRefresh = false
    private var rebuildRouteListeners = false
    private var rebuildSystemListeners = false
    private var shuttingDown = false
    private var catalogListeners: [HALListener] = []
    private var routeListeners: [HALListener] = []
    private var recovery = RecoveryBudget()
    private var events: [MonitorEvent] = []
    private var counters = MonitorStats()
    private var sessionDate: Date?
    private var activeSince: ContinuousClock.Instant?
    private var activeSeconds = 0.0
    private var lastInput: DeviceDetails?
    private var lastOutput: DeviceDetails?
    private var lastNominalRate: Double?
    private var lastActualRate: Double?
    private var lastFrames: UInt32?
    private var lastClock: String?
    private var lastBufferNote: String?
    private var lastOverloadSupport: Bool?
    private var lastSnapshot: STSnapshot?
    private var knownUIDs: Set<String> = []
    private var sleeping = false
    private var lastError: String?
    @Published private var preparing = false

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        configuration = defaults.map(MonitorConfiguration.restore) ?? MonitorConfiguration()
    }

    var selectedInput: Endpoint? { Endpoint.selected(configuration.inputUID, in: devices, output: false) }
    var selectedOutput: Endpoint? { Endpoint.selected(configuration.outputUID, in: devices, output: true) }
    /// Whether the Start/Stop control is currently actionable.
    var canToggleMonitoring: Bool { phase.canStart ? canStart : phase != .stopping }
    var canStart: Bool {
        phase.canStart && !sleeping && !preparing && closing == nil &&
        selectedInput.map { configuration.channel < $0.inputCount } == true && selectedOutput != nil
    }

    func initialize() {
        microphoneAuthorization = .current
        refreshDevices(rebuildRouteListeners: true, rebuildSystemListeners: true)
    }

    private func refreshDevices(rebuildRouteListeners: Bool = false, rebuildSystemListeners: Bool = false) {
        guard !shuttingDown else { return }
        needsCatalogRefresh = true
        self.rebuildRouteListeners = self.rebuildRouteListeners || rebuildRouteListeners
        self.rebuildSystemListeners = self.rebuildSystemListeners || rebuildSystemListeners
        guard catalogTask == nil else { return }
        catalogTask = Task { [weak self] in
            guard let self else { return }
            while self.needsCatalogRefresh, !self.shuttingDown {
                self.needsCatalogRefresh = false
                let rebuildRoutes = self.rebuildRouteListeners
                let rebuildSystem = self.rebuildSystemListeners
                self.rebuildRouteListeners = false
                self.rebuildSystemListeners = false
                let oldRoutes = self.routeListeners
                let oldSystem = self.catalogListeners
                if rebuildRoutes { self.routeListeners = [] }
                if rebuildSystem { self.catalogListeners = [] }
                let changed: @Sendable (Bool) -> Void = { [weak self] restart in
                    Task { @MainActor [weak self] in
                        if restart { self?.serviceRestarted() }
                        else { self?.refreshDevices(rebuildRouteListeners: true) }
                    }
                }
                let (next, routes, system) = await Task.detached {
                    let devices = Endpoint.catalog()
                    let routes = rebuildRoutes ? Self.observeCatalogRoutes(devices, replacing: oldRoutes, changed: changed) : []
                    var system: [HALListener] = []
                    if rebuildSystem {
                        oldSystem.forEach { $0.remove() }
                        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyServiceRestarted] {
                            do {
                                let listener = try HALListener(object: HAL.system, property: HAL.address(selector)) {
                                    changed(selector == kAudioHardwarePropertyServiceRestarted)
                                }
                                system.append(listener)
                            } catch {
                                deviceLog.error("Catalog listener failed: \(error.localizedDescription, privacy: .public)")
                            }
                        }
                    }
                    return (devices, routes, system)
                }.value
                if self.shuttingDown {
                    _ = Task.detached { (routes + system).forEach { $0.remove() } }
                    break
                }
                if rebuildRoutes { self.routeListeners = routes }
                if rebuildSystem { self.catalogListeners = system }
                self.applyCatalog(next)
            }
            self.catalogTask = nil
        }
    }

    nonisolated private static func observeCatalogRoutes(_ devices: [Endpoint], replacing previous: [HALListener],
                                                         changed: @escaping @Sendable (Bool) -> Void) -> [HALListener] {
        previous.forEach { $0.remove() }
        return devices.flatMap { device in
            var properties = [HAL.address(kAudioDevicePropertyStreams, HAL.input),
                              HAL.address(kAudioDevicePropertyStreams, HAL.output)]
            if device.transport == kAudioDeviceTransportTypeBuiltIn && device.outputCount > 0 {
                properties += OutputRoute.elements.flatMap { element in
                    [HAL.address(kAudioDevicePropertyDataSource, HAL.output, element),
                     HAL.address(kAudioDevicePropertyJackIsConnected, HAL.output, element)]
                }
            }
            return properties.compactMap { property -> HALListener? in
                guard HAL.has(device.id, property) else { return nil }
                return try? HALListener(object: device.id, property: property) { changed(false) }
            }
        }
    }

    private func applyCatalog(_ next: [Endpoint]) {
        let previous = Set(devices.map(\.uid))
        if next != devices {
            let present = Set(next.map(\.uid))
            for device in next where !previous.contains(device.uid) && knownUIDs.contains(device.uid) {
                counters.reconnections += 1
                addEvent("Reconnected \(device.name).")
                deviceLog.info("Reconnected \(device.name, privacy: .public)")
            }
            for device in devices where !present.contains(device.uid) {
                addEvent("Disconnected \(device.name).")
                deviceLog.info("Disconnected \(device.name, privacy: .public)")
            }
            knownUIDs.formUnion(present)
            devices = next
        }
        if phase == .stopped && sessionDate == nil {
            let nextStatus = canStart ? "Ready to monitor." : "Choose an available input and output."
            if status != nextStatus { status = nextStatus }
        } else if phase == .suspended && canStart {
            let nextStatus = "The selected devices are available. Start monitoring to resume."
            if status != nextStatus { status = nextStatus }
        }
    }

    func selectInput(_ uid: String) {
        guard phase.canStart, configuration.inputUID != uid else { return }
        configuration.inputUID = uid
        configuration.channel = 0
        saveConfiguration()
    }

    func selectOutput(_ uid: String) {
        guard phase.canStart, configuration.outputUID != uid else { return }
        configuration.outputUID = uid
        saveConfiguration()
    }

    func selectChannel(_ index: Int) {
        guard phase.canStart, let input = selectedInput, (0..<input.inputCount).contains(index) else { return }
        configuration.channel = index
        saveConfiguration()
    }

    func selectBuffer(_ frames: UInt32) {
        guard phase.canStart, MonitorConfiguration.bufferChoices.contains(frames) else { return }
        configuration.bufferFrames = frames
        saveConfiguration()
    }

    func setGain(_ db: Double) {
        guard let bounded = MonitorConfiguration.boundedGainDB(db) else { return }
        configuration.gainDB = bounded
        if let defaults { configuration.save(to: defaults) }
        applyGain()
    }

    func toggleMute() {
        guard phase == .running else { return }
        muted.toggle()
        applyGain()
        addEvent(muted ? "Monitoring muted." : "Monitoring unmuted.")
    }

    private func saveConfiguration() {
        if let defaults { configuration.save(to: defaults) }
        if phase == .failed || phase == .suspended || sessionDate != nil {
            transition(.stopped, canStart ? "Ready to monitor." : "Choose an available input and output.")
        } else {
            refreshDevices()
        }
    }

    func toggleMonitoring() {
        if phase.canStart { start() } else { stop() }
    }

    private func start() {
        guard canStart else { return }
        guard session == nil else {
            transition(.failed, "Core Audio did not release the previous route. Quit and reopen Sidetone.")
            return
        }
        recovery = RecoveryBudget()
        counters = MonitorStats()
        activeSeconds = 0
        lastInput = nil
        lastOutput = nil
        lastSnapshot = nil
        lastNominalRate = nil
        lastActualRate = nil
        lastFrames = nil
        lastClock = nil
        lastBufferNote = nil
        lastOverloadSupport = nil
        lastError = nil
        sessionDate = Date()
        muted = true
        let trace = StartupTrace()
        startupTraces = [trace]
        transition(.starting, "Checking microphone permission…")
        lifecycle = Task { [weak self] in
            guard let self else { return }
            self.microphoneAuthorization = .current
            trace.mark("Microphone authorization: \(self.microphoneAuthorization.rawValue)")
            if self.microphoneAuthorization == .undetermined {
                NSApp.activate()
                self.microphoneAuthorization = .requesting
                self.status = "Waiting for the macOS microphone permission prompt…"
                trace.begin("Interactive microphone authorization request")
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                trace.mark("Microphone permission request returned granted=\(granted)")
                self.microphoneAuthorization = .current
                trace.mark("Microphone authorization: \(self.microphoneAuthorization.rawValue)")
            }
            guard !Task.isCancelled else { return }
            guard self.microphoneAuthorization == .authorized else {
                self.transition(.failed, self.microphoneAuthorization.failureMessage)
                return
            }
            self.status = "Starting monitoring with playback muted…"
            await self.openRoute(trace: trace)
        }
    }

    private func openRoute(trace: StartupTrace, expectedOutput: Endpoint? = nil) async {
        let config = configuration
        let recovering = phase == .recovering
        preparing = true
        var timedOutOperation: String?
        startupDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, self.preparing else { return }
            trace.sample()
            let operation = trace.operation
            timedOutOperation = operation
            trace.mark("Startup deadline reached while waiting for \(operation)")
            self.lifecycle?.cancel()
            self.transition(.failed, "Core Audio startup timed out at \(operation). Waiting for it to return.")
        }
        let onChange: @Sendable (HALChange) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session, session.trace === trace else { return }
                self.handle(event, session: session)
            }
        }
        let setup = Task.detached(priority: .userInitiated) {
            guard MicrophoneAuthorization.current == .authorized else {
                throw AudioFailure("Microphone authorization changed before route setup.")
            }
            trace.begin("Physical device resolution")
            let devices = Endpoint.catalog()
            guard let input = Endpoint.selected(config.inputUID, in: devices, output: false),
                  let output = Endpoint.selected(config.outputUID, in: devices, output: true),
                  config.channel < input.inputCount else {
                throw RouteUnavailable()
            }
            guard expectedOutput == nil || expectedOutput == output else {
                throw AudioFailure("The output changed. Confirm the output and start again.")
            }
            trace.mark("Resolved \(input.name) (\(input.id)) channel \(config.channel + 1) → \(output.name) (\(output.id))")
            try Task.checkCancellation()
            let route = HALSession(input: input, output: output, channel: config.channel, trace: trace)
            do {
                try await route.prepare(preferredFrames: config.bufferFrames)
                guard MicrophoneAuthorization.current == .authorized else {
                    throw AudioFailure("Microphone access was revoked before AudioDeviceStart.")
                }
                try Task.checkCancellation()
                try route.begin(onChange: onChange)
                try await route.waitForTransport()
                return route
            } catch {
                trace.mark("Startup failed: \(error.localizedDescription)")
                if !route.close() { throw RouteCleanupFailure(route: route) }
                throw error
            }
        }
        defer {
            startupDeadline?.cancel()
            startupDeadline = nil
            preparing = false
        }
        do {
            let ready = try await withTaskCancellationHandler {
                try await setup.value
            } onCancel: {
                setup.cancel()
            }
            session = ready
            try Task.checkCancellation()
            microphoneAuthorization = .current
            guard microphoneAuthorization == .authorized else {
                throw AudioFailure(microphoneAuthorization.failureMessage)
            }
            guard let realtime = ready.realtime, st_arm(realtime.pointer) else {
                throw AudioFailure("The output or device format changed during startup. Check the devices and start again.")
            }
            trace.mark("Route armed with advancing callbacks and frame counters")
            activeSince = .now
            if recovering { counters.restarts += 1 }
            rememberRoute(ready)
            transition(.running, muted ? "Monitoring muted." : "Monitoring on \(ready.output.name).")
            applyGain()
            startWatchdog(ready)
        } catch {
            if let failure = error as? RouteCleanupFailure { session = failure.route }
            let cancelled = Task.isCancelled
            if let snapshot = trace.sample() {
                lastSnapshot = snapshot
                if session == nil { counters.accumulate(snapshot) }
            }
            let released = error is RouteCleanupFailure ? false : await releaseSession()
            microphoneAuthorization = .current
            if !released {
                transition(.failed, "Core Audio did not release the failed route. Quit and reopen Sidetone.")
            } else if !cancelled {
                if microphoneAuthorization != .authorized {
                    transition(.failed, microphoneAuthorization.failureMessage)
                } else if recovering && error is RouteUnavailable {
                    // The device left during recovery. Keep the selection and wait for the user.
                    transition(.suspended, "The selected device disconnected. Reconnect it and start monitoring again.")
                } else {
                    transition(.failed, error.localizedDescription)
                }
            } else if phase == .stopping {
                transition(.stopped, "Monitoring stopped.")
            } else if let timedOutOperation, phase == .failed {
                transition(.failed, "Core Audio startup timed out at \(timedOutOperation). Cleanup finished.")
            }
        }
    }

    private struct RouteCleanupFailure: Error {
        let route: HALSession
    }

    private func applyGain() {
        guard phase == .running, let realtime = session?.realtime else { return }
        st_set_gain(realtime.pointer, muted ? 0 : configuration.linearGain)
    }

    func stop() {
        guard !phase.canStart && phase != .stopping else { return }
        lifecycle?.cancel()
        watchdog?.cancel()
        let shouldRamp = phase == .running
        transition(.stopping, "Stopping monitoring…")
        if preparing { return }
        guard shouldRamp, let realtime = session?.realtime else {
            finish("Monitoring stopped.")
            return
        }
        st_set_gain(realtime.pointer, 0)
        let wait = min(1.1, max(0.04, 2 * Double(session?.frames ?? 0) / max(1, session?.rate ?? 0)))
        lifecycle = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(wait)
            while !st_is_silent(realtime.pointer) && ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.finish("Monitoring stopped.")
        }
    }

    /// Ends monitoring in `outcome` (.stopped, .suspended or .failed) after the route is released.
    private func finish(_ message: String, outcome: EnginePhase = .stopped, serviceReset: Bool = false) {
        lifecycle?.cancel()
        startupDeadline?.cancel()
        watchdog?.cancel()
        guard session != nil else {
            transition(outcome, message)
            return
        }
        session?.realtime?.disarm()
        transition(.stopping, "Releasing the Core Audio route…")
        lifecycle = Task { [weak self] in
            guard let self else { return }
            let released = await self.releaseSession(serviceReset: serviceReset)
            guard !Task.isCancelled else { return }
            self.transition(released ? outcome : .failed, released ? message :
                            "Core Audio did not release the route. Quit and reopen Sidetone.")
        }
    }

    private func releaseSession(serviceReset: Bool = false) async -> Bool {
        guard let session else { return true }
        session.realtime?.disarm()
        if let started = activeSince {
            activeSeconds += Self.seconds(since: started)
            activeSince = nil
        }
        if closing == nil {
            closing = Task.detached { session.close(serviceReset: serviceReset) }
        }
        guard let task = closing else { return false }
        let released = await task.value
        if self.session === session {
            closing = nil
            if released {
                if let snapshot = session.trace.sample() {
                    lastSnapshot = snapshot
                    counters.accumulate(snapshot)
                }
                self.session = nil
            }
        }
        return released
    }

    private func handle(_ event: HALChange, session: HALSession) {
        guard phase == .running else { return }
        refreshDevices()
        if event == .service {
            serviceRestarted()
            return
        }
        switch RoutePolicy.response(to: event, outputUnchanged: selectedOutput == session.output) {
        case .suspend:
            addEvent("Selected output disconnected or changed.")
            finish("The selected output disconnected or changed. Monitoring is suspended until you reconnect it " +
                   "or choose an output and start again.", outcome: .suspended)
        case .recover:
            recover(session: session, reason: event == .input ? "Input changed" : "Audio device configuration changed")
        }
    }

    private func recover(session: HALSession, reason: String) {
        session.realtime?.disarm()
        watchdog?.cancel()
        lifecycle?.cancel()
        let output = session.output
        guard recovery.consume(outputUnchanged: selectedOutput == output) else {
            finish("\(reason). The recovery limit was reached or the output changed. Start again.",
                   outcome: .failed)
            return
        }
        counters.restartAttempts += 1
        transition(.recovering, "\(reason). Retrying the selected route once…")
        recoveryLog.notice("Recovering: \(reason, privacy: .public)")
        lifecycle = Task { [weak self] in
            guard let self else { return }
            let released = await self.releaseSession()
            guard !Task.isCancelled else { return }
            guard released else {
                self.transition(.failed, "Core Audio did not release the route during recovery. Quit and reopen Sidetone.")
                return
            }
            do { try await Task.sleep(for: RecoveryBudget.delay) } catch { return }
            let trace = StartupTrace()
            trace.mark("Recovery attempt after \(reason)")
            self.startupTraces.append(trace)
            await self.openRoute(trace: trace, expectedOutput: output)
        }
    }

    private func startWatchdog(_ monitored: HALSession) {
        watchdog?.cancel()
        watchdog = Task { [weak self, weak monitored] in
            var progress = CallbackProgress()
            var previousOverloads: UInt64 = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let monitored, self.session === monitored, self.phase == .running,
                      let realtime = monitored.realtime else { return }
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    self.microphoneAuthorization = .current
                    self.finish("Microphone access was revoked. Check Privacy & Security settings.", outcome: .failed)
                    return
                }
                guard let snapshot = monitored.trace.sample() else { return }
                let (routeUnchanged, actualRate) = await Task.detached {
                    (monitored.routeUnchanged, HAL.rate(monitored.device, kAudioDevicePropertyActualSampleRate))
                }.value
                guard !Task.isCancelled, self.session === monitored, self.phase == .running else { return }
                self.lastActualRate = actualRate
                guard routeUnchanged else {
                    self.finish("The selected output disconnected or changed. Monitoring is suspended until you " +
                                "reconnect it or choose an output and start again.", outcome: .suspended)
                    return
                }
                if snapshot.layoutFaults > 0 || st_is_disarmed(realtime.pointer) {
                    self.recover(session: monitored, reason: "Core Audio invalidated the route")
                    return
                }
                if snapshot.overloadNotifications > previousOverloads {
                    let total = snapshot.overloadNotifications
                    self.addEvent("Core Audio reported \(total - previousOverloads) overload notification(s).")
                    diagnosticsLog.warning("Overload notifications for current audio route: \(total)")
                    previousOverloads = total
                }
                if progress.stalled(callbacks: snapshot.callbacks, inputFrames: snapshot.inputFrames,
                                    outputFrames: snapshot.outputFrames) {
                    self.recover(session: monitored, reason: "Core Audio stopped delivering input or output")
                    return
                }
            }
        }
    }

    private func serviceRestarted() {
        guard !shuttingDown else { return }
        if !phase.canStart || session != nil {
            finish("The macOS audio service restarted. Check the route and start again.", outcome: .suspended,
                   serviceReset: true)
        } else {
            addEvent("The audio service restarted.")
        }
        refreshDevices(rebuildRouteListeners: true, rebuildSystemListeners: true)
    }

    func willSleep() {
        sleeping = true
        addEvent("Mac is going to sleep.")
        if !phase.canStart { finish("Monitoring suspended for sleep. Start monitoring again after wake.", outcome: .suspended) }
    }

    func didWake() {
        sleeping = false
        addEvent("Mac woke from sleep.")
        refreshDevices(rebuildRouteListeners: true)
    }

    /// Synchronous part of quitting: cancels pending work and silences the callback
    /// at once. Returns the blocking Core Audio teardown, if a route is open, for the
    /// caller to run off the main thread. Process exit releases anything left.
    func prepareForTermination() -> (@Sendable () -> Void)? {
        shuttingDown = true
        lifecycle?.cancel()
        startupDeadline?.cancel()
        watchdog?.cancel()
        session?.realtime?.disarm()
        // A close already in flight owns the session; running a second one concurrently is unsafe.
        guard let session, closing == nil else { return nil }
        self.session = nil
        return { _ = session.close() }
    }

    private func rememberRoute(_ session: HALSession) {
        lastNominalRate = session.rate
        lastFrames = session.frames
        lastClock = session.clock
        lastBufferNote = session.bufferNote
        lastOverloadSupport = session.observesOverload
        if let note = session.bufferNote { addEvent(note) }
        Task { [weak self] in
            let details = await Task.detached {
                (DeviceDetails(endpoint: session.input, scope: HAL.input, channel: session.channel),
                 DeviceDetails(endpoint: session.output, scope: HAL.output, channel: 0),
                 HAL.rate(session.device, kAudioDevicePropertyActualSampleRate))
            }.value
            guard let self, self.startupTraces.last === session.trace else { return }
            (self.lastInput, self.lastOutput, self.lastActualRate) = details
        }
    }

    private func transition(_ phase: EnginePhase, _ status: String) {
        self.phase = phase
        self.status = status
        if phase == .failed || phase == .suspended { lastError = status }
        addEvent("\(phase.rawValue) — \(status)")
        engineLog.info("\(phase.rawValue, privacy: .public): \(status, privacy: .public)")
    }

    private func addEvent(_ message: String) {
        if events.count >= 128 { events.removeFirst() }
        events.append(MonitorEvent(time: Date(), message: message))
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: .now).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    func meterSnapshot() -> STSnapshot? {
        guard phase == .running else { return nil }
        return session?.realtime?.snapshot
    }

    func report() -> DiagnosticReport {
        var total = counters
        let live = session?.trace.sample() ?? (preparing ? startupTraces.last?.sample() : nil)
        if let live { total.accumulate(live) }
        let snapshot = live ?? lastSnapshot
        return DiagnosticReport(
            exportedAt: Date(),
            application: ApplicationInfo.from(Bundle.main.infoDictionary, bundleIdentifier: Bundle.main.bundleIdentifier),
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            state: phase, status: status, lastError: lastError, configuration: configuration, monitorMuted: muted,
            sessionStartedAt: sessionDate,
            sessionDurationSeconds: activeSeconds + (activeSince.map(Self.seconds) ?? 0),
            input: lastInput, output: lastOutput,
            routeNominalRateHz: lastNominalRate, routeActualRateHz: lastActualRate,
            callbackBufferFrames: lastFrames, bufferNote: lastBufferNote, clockSynchronization: lastClock,
            overloadObservationSupported: lastOverloadSupport,
            estimatedLatencyMs: snapshot.flatMap { $0.timestampLatencyNanos > 0 ? Double($0.timestampLatencyNanos) / 1e6 : nil },
            rmsDBFS: snapshot.flatMap { DiagnosticReport.decibels($0.inputRMS) },
            peakDBFS: snapshot.flatMap { DiagnosticReport.decibels($0.inputPeak) },
            outputRMSDBFS: snapshot.flatMap { DiagnosticReport.decibels($0.outputRMS) },
            outputPeakDBFS: snapshot.flatMap { DiagnosticReport.decibels($0.outputPeak) },
            outputHeadroomDB: snapshot.flatMap { DiagnosticReport.outputHeadroom($0.outputPeak) },
            counters: total, events: events, microphoneAuthorization: microphoneAuthorization,
            startupAttempts: startupTraces.map { $0.events() }
        )
    }
}
