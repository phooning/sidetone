import CoreAudio
import Foundation
#if SWIFT_PACKAGE
import SidetoneRealtime
#endif

// Pure diagnostic report types. They live in the core module so the package
// tests can verify serialization. AppKit export lives in the app target.

nonisolated enum MicrophoneAuthorization: String, Codable, Sendable {
    case undetermined, requesting, authorized, denied, restricted, unknown

    var failureMessage: String {
        switch self {
        case .denied: "Microphone access was denied. Allow Sidetone under Privacy & Security → Microphone."
        case .restricted: "macOS restricts microphone access for Sidetone."
        case .undetermined, .requesting: "Microphone permission is still pending. Respond to the macOS prompt and try again."
        default: "Microphone authorization could not be confirmed."
        }
    }

    /// Denied and restricted access can only be changed in System Settings.
    var requiresSystemSettings: Bool { self == .denied || self == .restricted }
}

nonisolated struct StartupEvent: Codable, Equatable, Sendable {
    let time: Date
    let elapsedMilliseconds: Double
    let message: String
}

nonisolated struct MonitorEvent: Codable, Equatable, Sendable {
    let time: Date
    let message: String
}

nonisolated struct ApplicationInfo: Codable, Equatable, Sendable {
    let name: String
    let version: String
    let build: String
    let bundleIdentifier: String
    let architecture: String

    static var compiledArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    static func from(_ info: [String: Any]?, bundleIdentifier: String?) -> Self {
        Self(name: info?["CFBundleName"] as? String ?? "Sidetone",
             version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
             build: info?["CFBundleVersion"] as? String ?? "unknown",
             bundleIdentifier: bundleIdentifier ?? "unknown",
             architecture: compiledArchitecture)
    }
}

nonisolated struct MonitorStats: Codable, Equatable, Sendable {
    var callbacks: UInt64 = 0
    var inputFrames: UInt64 = 0
    var outputFrames: UInt64 = 0
    var inputClips: UInt64 = 0
    var outputClips: UInt64 = 0
    var invalidSamples: UInt64 = 0
    var underruns: UInt64 = 0
    var overruns: UInt64 = 0
    var layoutFaults: UInt64 = 0
    var timestampGaps: UInt64 = 0
    var overloadNotifications: UInt64 = 0
    var reconnections = 0
    var restartAttempts = 0
    var restarts = 0

    mutating func accumulate(_ snapshot: STSnapshot) {
        callbacks &+= snapshot.callbacks
        inputFrames &+= snapshot.inputFrames
        outputFrames &+= snapshot.outputFrames
        inputClips &+= snapshot.inputClips
        outputClips &+= snapshot.outputClips
        invalidSamples &+= snapshot.invalidSamples
        underruns &+= snapshot.underruns
        overruns &+= snapshot.overruns
        layoutFaults &+= snapshot.layoutFaults
        timestampGaps &+= snapshot.timestampGaps
        overloadNotifications &+= snapshot.overloadNotifications
    }
}

nonisolated struct DiagnosticReport: Codable, Sendable {
    /// Incremented when fields are renamed or removed. Additions keep the version.
    static let currentFormat = 2

    var format = Self.currentFormat
    let exportedAt: Date
    let application: ApplicationInfo?
    let macOS: String
    let state: EnginePhase
    let status: String
    let lastError: String?
    let configuration: MonitorConfiguration
    let monitorMuted: Bool
    let sessionStartedAt: Date?
    let sessionDurationSeconds: Double
    let input: DeviceDetails?
    let output: DeviceDetails?
    let routeNominalRateHz: Double?
    let routeActualRateHz: Double?
    let callbackBufferFrames: UInt32?
    let bufferNote: String?
    let clockSynchronization: String?
    let overloadObservationSupported: Bool?
    let estimatedLatencyMs: Double?
    var latencyBasis = "HAL input/output host timestamp difference. Estimated signal timing, without acoustic or analog loopback."
    let rmsDBFS: Double?
    let peakDBFS: Double?
    let outputRMSDBFS: Double?
    let outputPeakDBFS: Double?
    let outputHeadroomDB: Double?
    let counters: MonitorStats
    let events: [MonitorEvent]
    let microphoneAuthorization: MicrophoneAuthorization
    let startupAttempts: [[StartupEvent]]

    static func decibels(_ amplitude: Float) -> Double? {
        guard amplitude.isFinite, amplitude > 0 else { return nil }
        return 20 * log10(Double(amplitude))
    }

    static func outputHeadroom(_ peak: Float) -> Double? {
        guard let db = decibels(peak) else { return nil }
        return db >= 0 ? 0 : -db
    }

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf",
                                                                      nan: "nan")
        return try encoder.encode(self)
    }
}
