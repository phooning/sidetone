import CoreAudio
import Foundation
import XCTest
@testable import SidetoneCore

final class MonitorConfigurationTests: XCTestCase {
    func testGainConversionAndConservativeDefault() {
        XCTAssertEqual(MonitorConfiguration.linearGain(-20), 0.1, accuracy: 0.00001)
        XCTAssertEqual(MonitorConfiguration.linearGain(0), 1)
        XCTAssertEqual(MonitorConfiguration.linearGain(100), MonitorConfiguration.linearGain(24))
        XCTAssertEqual(MonitorConfiguration.linearGain(-100), 0.001, accuracy: 0.00001)
        XCTAssertEqual(MonitorConfiguration.linearGain(.infinity), 0)
        XCTAssertEqual(MonitorConfiguration().gainDB, -24)
    }

    func testPositiveDecibelsConvertToLinearAmplitude() {
        for (db, amplitude): (Double, Float) in [(6, 1.9952623), (12, 3.9810717),
                                                 (18, 7.9432823), (24, 15.848932)] {
            XCTAssertEqual(MonitorConfiguration.linearGain(db), amplitude, accuracy: 0.00001)
        }
    }

    func testUIDChannelGainAndBufferPersistIncludingDisconnectedUIDs() throws {
        let name = "SidetoneTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertEqual(MonitorConfiguration.restore(from: defaults), MonitorConfiguration())
        let configuration = MonitorConfiguration(inputUID: "USB-mic", outputUID: "headphones",
                                                 channel: 3, gainDB: -18, bufferFrames: 128)
        configuration.save(to: defaults)
        XCTAssertEqual(MonitorConfiguration.restore(from: defaults), configuration)
        XCTAssertNil(Endpoint.selected(configuration.outputUID, in: [], output: true))
    }

    func testPersistedPositiveGainAndBounds() throws {
        let name = "SidetoneGainTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        var configuration = MonitorConfiguration(gainDB: 24)
        configuration.save(to: defaults)
        XCTAssertEqual(MonitorConfiguration.restore(from: defaults).gainDB, 24)
        configuration.gainDB = 100
        configuration.save(to: defaults)
        XCTAssertEqual(MonitorConfiguration.restore(from: defaults).gainDB, 24)
        configuration.gainDB = -100
        configuration.save(to: defaults)
        XCTAssertEqual(MonitorConfiguration.restore(from: defaults).gainDB, -60)
        XCTAssertNil(MonitorConfiguration.boundedGainDB(.nan))
        XCTAssertNil(MonitorConfiguration.boundedGainDB(-.infinity))
    }

    func testFormatAllowsOnlySupportedNativeFloatPCM() {
        var format = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                                                 mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                                 mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        XCTAssertTrue(HALFormat.accepts(format, rate: 48000))
        XCTAssertFalse(HALFormat.accepts(format, rate: 44100))
        format.mFormatFlags |= kAudioFormatFlagIsBigEndian
        XCTAssertFalse(HALFormat.accepts(format, rate: 48000))
        format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved
        format.mBytesPerFrame = 4
        format.mBytesPerPacket = 4
        XCTAssertTrue(HALFormat.accepts(format, rate: 48000))
        format.mChannelsPerFrame = .max
        XCTAssertFalse(HALFormat.accepts(format, rate: 48000))
    }

    func testChannelAddressUsesBufferAndOffset() {
        let channel = HALFormat.channel(4, in: [2, 1, 4])
        XCTAssertEqual(channel?.buffer, 2)
        XCTAssertEqual(channel?.channel, 1)
        XCTAssertEqual(channel?.channels, 4)
        XCTAssertNil(HALFormat.channel(-1, in: [2]))
        XCTAssertNil(HALFormat.channel(2, in: [2]))
    }

    func testBuiltInOutputRequiresPositiveHeadphoneIdentification() {
        let headphone: UInt32 = 0x6864706E
        let speaker: UInt32 = 0x6973706B
        XCTAssertTrue(OutputRoute.allowsPlayback(builtIn: true, layout: [2], sources: [headphone],
                                                jacks: [nil], terminals: [770], uid: "BuiltInHeadphoneOutputDevice"))
        XCTAssertFalse(OutputRoute.allowsPlayback(builtIn: true, layout: [2], sources: [speaker],
                                                 jacks: [], terminals: [769], uid: "BuiltInSpeakerDevice"))
        XCTAssertFalse(OutputRoute.allowsPlayback(builtIn: true, layout: [2], sources: [headphone],
                                                 jacks: [0], terminals: [770], uid: "BuiltInHeadphoneOutputDevice"))
        XCTAssertFalse(OutputRoute.allowsPlayback(builtIn: true, layout: [2], sources: [],
                                                 jacks: [], terminals: [], uid: nil))
    }

    func testOnlyStoppedAndFailedAcceptStartAndRecoveryHasOneAttempt() {
        XCTAssertTrue(EnginePhase.stopped.canStart)
        XCTAssertTrue(EnginePhase.failed.canStart)
        XCTAssertFalse(EnginePhase.starting.canStart)
        XCTAssertFalse(EnginePhase.running.canStart)
        XCTAssertFalse(EnginePhase.recovering.canStart)
        XCTAssertFalse(EnginePhase.stopping.canStart)
        var budget = RecoveryBudget()
        XCTAssertFalse(budget.consume(outputUnchanged: false))
        XCTAssertTrue(budget.consume(outputUnchanged: true))
        XCTAssertFalse(budget.consume(outputUnchanged: true))
    }

    func testWatchdogDetectsStalledInputEvenIfOutputCallbacksContinue() {
        var progress = CallbackProgress()
        XCTAssertFalse(progress.stalled(callbacks: 5, inputFrames: 640, outputFrames: 640))
        XCTAssertFalse(progress.stalled(callbacks: 10, inputFrames: 640, outputFrames: 1280))
        XCTAssertFalse(progress.stalled(callbacks: 15, inputFrames: 800, outputFrames: 1920))
        XCTAssertFalse(progress.stalled(callbacks: 20, inputFrames: 800, outputFrames: 2560))
        XCTAssertTrue(progress.stalled(callbacks: 25, inputFrames: 800, outputFrames: 3200))
    }

    func testStartupRequiresAdvancingInputOutputAndCallbacks() {
        var progress = TransportProgress()
        XCTAssertFalse(progress.confirmed(callbacks: 3, input: 0, output: 384))
        XCTAssertFalse(progress.confirmed(callbacks: 4, input: 128, output: 512))
        XCTAssertFalse(progress.confirmed(callbacks: 5, input: 128, output: 640))
        XCTAssertFalse(progress.confirmed(callbacks: 6, input: 256, output: 512))
        XCTAssertFalse(progress.confirmed(callbacks: 4, input: 256, output: 640))
        XCTAssertTrue(progress.confirmed(callbacks: 7, input: 384, output: 896))
    }
}
