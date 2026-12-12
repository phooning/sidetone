import AppKit
import CoreAudio
import os
import UniformTypeIdentifiers

struct MonitorStats: Codable {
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
        callbacks += snapshot.callbacks
        inputFrames += snapshot.inputFrames
        outputFrames += snapshot.outputFrames
        inputClips += snapshot.inputClips
        outputClips += snapshot.outputClips
        invalidSamples += snapshot.invalidSamples
        underruns += snapshot.underruns
        overruns += snapshot.overruns
        layoutFaults += snapshot.layoutFaults
        timestampGaps += snapshot.timestampGaps
        overloadNotifications += snapshot.overloadNotifications
    }
}

struct MonitorEvent: Codable {
    let time: Date
    let message: String
}

struct DiagnosticReport: Codable {
    let exportedAt: Date
    let macOS: String
    let state: EnginePhase
    let status: String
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
    let latencyBasis = "HAL input/output host timestamp difference. Estimated signal timing, without acoustic or analog loopback."
    let rmsDBFS: Double?
    let peakDBFS: Double?
    let outputRMSDBFS: Double?
    let outputPeakDBFS: Double?
    let outputHeadroomDB: Double?
    let counters: MonitorStats
    let events: [MonitorEvent]
    let microphoneAuthorization: MicrophoneAuthorization
    let startupAttempts: [[StartupEvent]]

    enum CodingKeys: String, CodingKey {
        case exportedAt, macOS, state, status, configuration, monitorMuted, sessionStartedAt, sessionDurationSeconds
        case input, output, routeNominalRateHz, routeActualRateHz, callbackBufferFrames, bufferNote, clockSynchronization
        case estimatedLatencyMs, latencyBasis, rmsDBFS, peakDBFS, counters, events, overloadObservationSupported
        case outputRMSDBFS, outputPeakDBFS, outputHeadroomDB
        case microphoneAuthorization, startupAttempts
    }

    nonisolated static func decibels(_ amplitude: Float) -> Double? {
        guard amplitude.isFinite, amplitude > 0 else { return nil }
        return 20 * log10(Double(amplitude))
    }

    nonisolated static func outputHeadroom(_ peak: Float) -> Double? {
        guard let db = decibels(peak) else { return nil }
        return db >= 0 ? 0 : -db
    }

    func saveInteractively() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Sidetone Diagnostics.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(self).write(to: url, options: .atomic)
                diagnosticsLog.info("Exported diagnostic report")
            } catch {
                diagnosticsLog.error("Couldn’t export diagnostic report: \(error.localizedDescription, privacy: .public)")
                NSAlert(error: error).runModal()
            }
        }
    }
}
