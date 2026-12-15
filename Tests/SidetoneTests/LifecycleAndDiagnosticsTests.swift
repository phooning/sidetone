import CoreAudio
import Foundation
import XCTest
import SidetoneRealtime
@testable import SidetoneCore

final class LifecycleAndDiagnosticsTests: XCTestCase {
    // MARK: Route policy

    func testLostOrChangedOutputAlwaysSuspendsAndNeverRecoversElsewhere() {
        for event: HALChange in [.outputRoute, .service] {
            XCTAssertEqual(RoutePolicy.response(to: event, outputUnchanged: true), .suspend)
            XCTAssertEqual(RoutePolicy.response(to: event, outputUnchanged: false), .suspend)
        }
        for event: HALChange in [.topology, .input, .format] {
            XCTAssertEqual(RoutePolicy.response(to: event, outputUnchanged: false), .suspend)
            XCTAssertEqual(RoutePolicy.response(to: event, outputUnchanged: true), .recover)
        }
    }

    func testRecoveryIsBoundedPerSessionAndResetOnlyByANewSession() {
        var budget = RecoveryBudget()
        var attempts = 0
        // A persistently failing route generates a change on every attempt.
        for _ in 0..<100 where RoutePolicy.response(to: .format, outputUnchanged: true) == .recover {
            if budget.consume(outputUnchanged: true) { attempts += 1 }
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(budget.remaining, 0)
        budget = RecoveryBudget()
        XCTAssertEqual(budget.remaining, 1)
    }

    func testSuspendedAcceptsStartLikeStoppedAndFailed() {
        XCTAssertTrue(EnginePhase.suspended.canStart)
        let startable = [EnginePhase.stopped, .starting, .running, .recovering, .stopping, .suspended, .failed]
            .filter(\.canStart)
        XCTAssertEqual(startable, [.stopped, .suspended, .failed])
    }

    func testMicrophoneStatesThatNeedSystemSettings() {
        XCTAssertTrue(MicrophoneAuthorization.denied.requiresSystemSettings)
        XCTAssertTrue(MicrophoneAuthorization.restricted.requiresSystemSettings)
        for state: MicrophoneAuthorization in [.undetermined, .requesting, .authorized, .unknown] {
            XCTAssertFalse(state.requiresSystemSettings)
        }
        XCTAssertTrue(MicrophoneAuthorization.denied.failureMessage.contains("Privacy & Security"))
    }

    // MARK: Persistence

    func testCorruptOrOutOfRangePersistedSettingsFallBackSafely() throws {
        let name = "SidetonePersistenceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        defaults.set(Data("not json".utf8), forKey: "MonitorConfiguration")
        XCTAssertEqual(MonitorConfiguration.restore(from: defaults), MonitorConfiguration())

        let hostile = #"{"inputUID":"in","outputUID":"out","channel":-4,"gainDB":1e300,"bufferFrames":333}"#
        defaults.set(Data(hostile.utf8), forKey: "MonitorConfiguration")
        let restored = MonitorConfiguration.restore(from: defaults)
        XCTAssertEqual(restored.inputUID, "in")
        XCTAssertEqual(restored.outputUID, "out")
        XCTAssertEqual(restored.channel, 0)
        XCTAssertEqual(restored.gainDB, MonitorConfiguration.gainRange.upperBound)
        XCTAssertEqual(restored.bufferFrames, 0)
        XCTAssertLessThanOrEqual(restored.linearGain, MonitorConfiguration.linearGain(24))
    }

    func testGainConversionIsMonotonicAndInvertibleAcrossTheRange() {
        var previous: Float = 0
        for db in stride(from: MonitorConfiguration.gainRange.lowerBound,
                         through: MonitorConfiguration.gainRange.upperBound, by: 0.5) {
            let linear = MonitorConfiguration.linearGain(db)
            XCTAssertGreaterThan(linear, previous)
            XCTAssertEqual(20 * log10(Double(linear)), db, accuracy: 0.0001)
            previous = linear
        }
        XCTAssertEqual(MonitorConfiguration.linearGain(.nan), 0)
        XCTAssertEqual(MonitorConfiguration.linearGain(-.infinity), 0)
    }

    // MARK: Diagnostics

    func testStatsAccumulateSnapshotsAcrossSessions() {
        var stats = MonitorStats()
        var snapshot = STSnapshot()
        snapshot.callbacks = 10
        snapshot.inputFrames = 1280
        snapshot.outputFrames = 1280
        snapshot.underruns = 1
        snapshot.outputClips = 3
        snapshot.overloadNotifications = 2
        stats.accumulate(snapshot)
        stats.accumulate(snapshot)
        XCTAssertEqual(stats.callbacks, 20)
        XCTAssertEqual(stats.inputFrames, 2560)
        XCTAssertEqual(stats.underruns, 2)
        XCTAssertEqual(stats.outputClips, 6)
        XCTAssertEqual(stats.overloadNotifications, 4)
    }

    func testDecibelsAndHeadroomHandleSilenceAndInvalidValues() {
        XCTAssertNil(DiagnosticReport.decibels(0))
        XCTAssertNil(DiagnosticReport.decibels(.nan))
        XCTAssertNil(DiagnosticReport.decibels(.infinity))
        XCTAssertEqual(DiagnosticReport.decibels(1) ?? .nan, 0, accuracy: 1e-9)
        XCTAssertEqual(DiagnosticReport.decibels(0.5) ?? .nan, -6.0206, accuracy: 0.0001)
        XCTAssertNil(DiagnosticReport.outputHeadroom(0))
        XCTAssertEqual(DiagnosticReport.outputHeadroom(1), 0)
        XCTAssertEqual(DiagnosticReport.outputHeadroom(0.1) ?? .nan, 20, accuracy: 0.0001)
    }

    func testReportSerializesDeterministicallyAndRoundTrips() throws {
        var counters = MonitorStats()
        counters.callbacks = 42
        counters.restartAttempts = 1
        let report = makeReport(counters: counters)
        let data = try report.jsonData()
        XCTAssertEqual(data, try report.jsonData(), "Sorted keys keep exports diffable")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["format", "application", "macOS", "state", "lastError", "configuration", "counters",
                    "events", "microphoneAuthorization", "startupAttempts", "sessionDurationSeconds"] {
            XCTAssertNotNil(object[key], key)
        }
        // Silence omits level fields rather than writing invalid numbers.
        XCTAssertNil(object["peakDBFS"])
        XCTAssertNil(object["outputHeadroomDB"])
        let application = try XCTUnwrap(object["application"] as? [String: Any])
        XCTAssertEqual(application["version"] as? String, "1.0.0")
        XCTAssertEqual(application["build"] as? String, "7")
        XCTAssertEqual(object["state"] as? String, "Suspended")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DiagnosticReport.self, from: data)
        XCTAssertEqual(decoded.format, DiagnosticReport.currentFormat)
        XCTAssertEqual(decoded.counters, counters)
        XCTAssertEqual(decoded.application, report.application)
        XCTAssertEqual(decoded.configuration, report.configuration)
        XCTAssertEqual(decoded.lastError, report.lastError)
        XCTAssertEqual(decoded.events, report.events)
    }

    func testReportContainsNoAudioPayload() throws {
        let json = String(decoding: try makeReport(counters: MonitorStats()).jsonData(), as: UTF8.self)
        for forbidden in ["samples", "pcm", "recording", "audioData"] {
            XCTAssertFalse(json.localizedCaseInsensitiveContains("\"\(forbidden)"), forbidden)
        }
    }

    func testApplicationInfoReadsBundleMetadataWithFallbacks() {
        let info = ApplicationInfo.from(["CFBundleName": "Sidetone", "CFBundleShortVersionString": "1.0.0",
                                         "CFBundleVersion": "3"], bundleIdentifier: "example.sidetone")
        XCTAssertEqual(info.version, "1.0.0")
        XCTAssertEqual(info.build, "3")
        XCTAssertEqual(info.bundleIdentifier, "example.sidetone")
        XCTAssertFalse(info.architecture.isEmpty)
        let missing = ApplicationInfo.from(nil, bundleIdentifier: nil)
        XCTAssertEqual(missing.version, "unknown")
        XCTAssertEqual(missing.name, "Sidetone")
    }

    private func makeReport(counters: MonitorStats) -> DiagnosticReport {
        let date = Date(timeIntervalSince1970: 1_797_000_000)
        return DiagnosticReport(
            exportedAt: date,
            application: ApplicationInfo(name: "Sidetone", version: "1.0.0", build: "7",
                                         bundleIdentifier: "example.sidetone", architecture: "arm64"),
            macOS: "Version 27.2", state: .suspended, status: "Suspended", lastError: "Output disconnected",
            configuration: MonitorConfiguration(inputUID: "in", outputUID: "out", channel: 1, gainDB: -12,
                                                bufferFrames: 128),
            monitorMuted: true, sessionStartedAt: date, sessionDurationSeconds: 12.5,
            input: nil, output: nil, routeNominalRateHz: 48_000, routeActualRateHz: 47_999.98,
            callbackBufferFrames: 128, bufferNote: nil, clockSynchronization: "Output is the clock source.",
            overloadObservationSupported: true, estimatedLatencyMs: nil,
            rmsDBFS: nil, peakDBFS: nil, outputRMSDBFS: nil, outputPeakDBFS: nil, outputHeadroomDB: nil,
            counters: counters, events: [MonitorEvent(time: date, message: "Disconnected EVO4.")],
            microphoneAuthorization: .authorized,
            startupAttempts: [[StartupEvent(time: date, elapsedMilliseconds: 1.5, message: "Enter setup")]])
    }
}
