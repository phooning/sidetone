import Foundation

nonisolated struct MonitorConfiguration: Codable, Equatable {
    static let gainRange = -60.0...24.0
    static let defaultGainDB = -24.0
    static let bufferChoices: [UInt32] = [0, 64, 128, 256, 512, 1024]

    var inputUID = ""
    var outputUID = ""
    var channel = 0
    var gainDB = Self.defaultGainDB
    var bufferFrames: UInt32 = 0

    var linearGain: Float { Self.linearGain(gainDB) }

    static func linearGain(_ db: Double) -> Float {
        guard let bounded = boundedGainDB(db) else { return 0 }
        return Float(pow(10, bounded / 20))
    }

    static func boundedGainDB(_ db: Double) -> Double? {
        guard db.isFinite else { return nil }
        return min(gainRange.upperBound, max(gainRange.lowerBound, db))
    }

    static func restore(from defaults: UserDefaults) -> Self {
        let key = "MonitorConfiguration"
        guard let data = defaults.data(forKey: key),
              var configuration = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        configuration.channel = max(0, configuration.channel)
        configuration.gainDB = boundedGainDB(configuration.gainDB) ?? defaultGainDB
        if !bufferChoices.contains(configuration.bufferFrames) { configuration.bufferFrames = 0 }
        return configuration
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: "MonitorConfiguration")
    }
}

nonisolated enum EnginePhase: String, Codable, Sendable {
    case stopped = "Stopped"
    case starting = "Starting"
    case running = "Running"
    case recovering = "Recovering"
    case stopping = "Stopping"
    /// Monitoring ended because the environment changed (selected output lost,
    /// sleep, audio service restart). The selection is kept and nothing restarts
    /// until the user starts monitoring again.
    case suspended = "Suspended"
    case failed = "Failed"

    var canStart: Bool { self == .stopped || self == .suspended || self == .failed }
}

nonisolated enum HALChange: Sendable {
    case outputRoute, topology, input, format, service
}

/// How a live route responds to a Core Audio change notification.
nonisolated enum RouteResponse: Equatable, Sendable {
    /// Stop and wait for the user. Used whenever the selected output may be gone
    /// or different: live monitoring is never moved to another output.
    case suspend
    /// Rebuild the same input → output route, subject to the recovery budget.
    case recover
}

nonisolated enum RoutePolicy {
    static func response(to event: HALChange, outputUnchanged: Bool) -> RouteResponse {
        switch event {
        case .outputRoute, .service: .suspend
        case .topology, .input, .format: outputUnchanged ? .recover : .suspend
        }
    }
}

nonisolated struct RecoveryBudget {
    static let delay: Duration = .milliseconds(350)
    private(set) var remaining = 1

    mutating func consume(outputUnchanged: Bool) -> Bool {
        guard remaining > 0, outputUnchanged else { return false }
        remaining -= 1
        return true
    }
}

nonisolated struct CallbackProgress {
    private var callbacks: UInt64 = 0
    private var inputFrames: UInt64 = 0
    private var outputFrames: UInt64 = 0
    private var stalls = 0

    mutating func stalled(callbacks: UInt64, inputFrames: UInt64, outputFrames: UInt64) -> Bool {
        if callbacks == self.callbacks || inputFrames == self.inputFrames || outputFrames == self.outputFrames {
            stalls += 1
        } else {
            stalls = 0
        }
        self.callbacks = callbacks
        self.inputFrames = inputFrames
        self.outputFrames = outputFrames
        return stalls >= 2
    }
}

nonisolated struct TransportProgress {
    private var first: (callbacks: UInt64, input: UInt64, output: UInt64)?

    mutating func confirmed(callbacks: UInt64, input: UInt64, output: UInt64) -> Bool {
        guard callbacks > 0, input > 0, output > 0 else { return false }
        if let first {
            return callbacks > first.callbacks && input > first.input && output > first.output
        }
        first = (callbacks, input, output)
        return false
    }
}
