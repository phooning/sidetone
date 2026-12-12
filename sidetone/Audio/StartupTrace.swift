import CoreAudio
import Foundation
import os

nonisolated struct StartupEvent: Codable, Equatable {
    let time: Date
    let elapsedMilliseconds: Double
    let message: String
}

nonisolated final class StartupTrace: Sendable {
    private struct State: Sendable {
        var events: [StartupEvent] = []
        var operation = "Microphone authorization"
        var realtime: RealtimeState?
        var milestones: Set<String> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let startTime = Date()
    private let startTicks = mach_absolute_time()
    private let secondsPerTick: Double
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Sidetone", category: "Startup")

    init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerTick = Double(timebase.numer) / Double(max(1, timebase.denom)) / 1e9
    }

    var operation: String { state.withLock { $0.operation } }

    func mark(_ message: String) {
        let event = event(message, ticks: mach_absolute_time())
        state.withLock { append(event, to: &$0) }
        publish(event)
    }

    func begin(_ operation: String) {
        state.withLock { $0.operation = operation }
        mark("Enter \(operation)")
    }

    func measure<T>(_ operation: String, _ body: () throws -> T) rethrows -> T {
        begin(operation)
        let result = try body()
        mark("Return \(operation)")
        return result
    }

    func status(_ operation: String, _ body: () -> OSStatus) -> OSStatus {
        begin(operation)
        let result = body()
        mark("Return \(operation) (OSStatus \(result))")
        return result
    }

    func attach(_ realtime: RealtimeState) {
        state.withLock { $0.realtime = realtime }
    }

    @discardableResult
    func sample() -> STSnapshot? {
        guard let realtime = state.withLock({ $0.realtime }) else { return nil }
        let snapshot = realtime.snapshot
        let markers = [
            ("First callback invocation", snapshot.firstCallbackTicks),
            ("First nonempty input buffer", snapshot.firstInputTicks),
            ("First nonempty output buffer", snapshot.firstOutputTicks),
            ("First nonzero input signal", snapshot.firstSignalTicks),
            ("Route disarmed", snapshot.disarmedTicks)
        ]
        let additions = state.withLock { value in
            markers.compactMap { name, ticks -> StartupEvent? in
                guard ticks > 0, value.milestones.insert(name).inserted else { return nil }
                let marker = event(name, ticks: ticks)
                append(marker, to: &value)
                return marker
            }
        }
        additions.forEach(publish)
        return snapshot
    }

    func events() -> [StartupEvent] {
        sample()
        return state.withLock { $0.events.sorted { $0.elapsedMilliseconds < $1.elapsedMilliseconds } }
    }

    private func event(_ message: String, ticks: UInt64) -> StartupEvent {
        let elapsed = Double(ticks - min(startTicks, ticks)) * secondsPerTick
        return StartupEvent(time: startTime.addingTimeInterval(elapsed),
                            elapsedMilliseconds: elapsed * 1_000, message: message)
    }

    private func append(_ event: StartupEvent, to state: inout State) {
        if state.events.count == 256 { state.events.removeFirst() }
        state.events.append(event)
    }

    private func publish(_ event: StartupEvent) {
        log.notice("+\(event.elapsedMilliseconds, format: .fixed(precision: 3)) ms \(event.message, privacy: .public)")
    }
}
