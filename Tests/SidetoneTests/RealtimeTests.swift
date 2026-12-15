import CoreAudio
import XCTest
import SidetoneRealtime
@testable import SidetoneCore

final class RealtimeTests: XCTestCase {
    func testStartGainChangeAndStopRampsAcrossBlocks() throws {
        let rt = try makeProcessor(ramp: 4)
        defer { st_destroy(rt) }
        st_set_gain(rt, 1)
        XCTAssertEqual(render(rt, mono: [1, 1]), [0, 0, 0, 0])
        st_arm(rt)
        XCTAssertEqual(render(rt, mono: [1, 1]), [0.25, 0.25, 0.5, 0.5])
        XCTAssertEqual(render(rt, mono: [1, 1]), [0.75, 0.75, 1, 1])
        st_set_gain(rt, 0.5)
        XCTAssertEqual(render(rt, mono: [1, 1, 1, 1]), [0.875, 0.875, 0.75, 0.75, 0.625, 0.625, 0.5, 0.5])
        st_set_gain(rt, 0)
        XCTAssertEqual(render(rt, mono: [1, 1, 1, 1]), [0.375, 0.375, 0.25, 0.25, 0.125, 0.125, 0, 0])
        XCTAssertTrue(st_is_silent(rt))
    }

    func testSelectedMonoMapsToStereoAndOtherOutputStaysSilent() throws {
        let map = STLayout(input: STChannel(buffer: 0, channel: 1, channels: 2),
                           left: STChannel(buffer: 0, channel: 0, channels: 1),
                           right: STChannel(buffer: 1, channel: 0, channels: 1),
                           inputBuffers: 1, outputBuffers: 3, rampFrames: 1)
        let rt = try XCTUnwrap(st_create(map))
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        let input = PCMList([[0.9, -0.25, 0.7, 0.5]], channels: [2])
        let output = PCMList([[0, 0], [0, 0], [0, 0, 0, 0]], channels: [1, 1, 2])
        process(rt, input: input, output: output)
        XCTAssertEqual(output.samples(0), [-0.25, 0.5])
        XCTAssertEqual(output.samples(1), [-0.25, 0.5])
        XCTAssertEqual(output.samples(2), [0, 0, 0, 0])
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.inputPeak, 0.5)
        XCTAssertEqual(snapshot.inputRMS, sqrt(0.15625), accuracy: 0.00001)
        XCTAssertEqual(snapshot.outputPeak, snapshot.inputPeak)
        XCTAssertEqual(snapshot.outputRMS, snapshot.inputRMS)
    }

    func testInvalidSamplesAreSilentAndClippingIsCounted() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        let output = render(rt, mono: [.nan, .infinity, -.infinity, -.greatestFiniteMagnitude, 2, 1])
        XCTAssertEqual(output, [0, 0, 0, 0, 0, 0, -1, -1, 1, 1, 1, 1])
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.invalidSamples, 3)
        XCTAssertEqual(snapshot.inputClips, 3)
        XCTAssertEqual(snapshot.outputClips, 2)
        XCTAssertEqual(snapshot.inputPeak, .greatestFiniteMagnitude)
        XCTAssertTrue(snapshot.inputRMS.isFinite)
        XCTAssertEqual(snapshot.outputPeak, 1)
        XCTAssertEqual(snapshot.outputRMS, sqrt(0.5), accuracy: 0.00001)
    }

    func testRampCrossesUnityInBothDirections() throws {
        let rt = try makeProcessor(ramp: 4)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 0.5)
        _ = render(rt, mono: [0.5, 0.5, 0.5, 0.5])
        st_set_gain(rt, 1.5)
        XCTAssertEqual(render(rt, mono: [0.5, 0.5, 0.5, 0.5]), [0.375, 0.375, 0.5, 0.5, 0.625, 0.625, 0.75, 0.75])
        st_set_gain(rt, 0.5)
        XCTAssertEqual(render(rt, mono: [0.5, 0.5, 0.5, 0.5]), [0.625, 0.625, 0.5, 0.5, 0.375, 0.375, 0.25, 0.25])
        XCTAssertEqual(st_snapshot(rt).outputClips, 0)
    }

    func testPositiveGainSaturatesOnlyOverRangeAndMetersBothStages() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 2)
        XCTAssertEqual(render(rt, mono: [0.25, -0.25, 0.75, -0.75, 0.5]), [0.5, 0.5, -0.5, -0.5, 1, 1, -1, -1, 1, 1])
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.inputClips, 0)
        XCTAssertEqual(snapshot.outputClips, 2)
        XCTAssertEqual(snapshot.inputPeak, 0.75)
        XCTAssertEqual(snapshot.inputRMS, sqrt(0.3), accuracy: 0.00001)
        XCTAssertEqual(snapshot.outputPeak, 1)
        XCTAssertEqual(snapshot.outputRMS, sqrt(0.7), accuracy: 0.00001)
    }

    func testMaximumGainKeepsExtremeAndInvalidInputWithinOutputRange() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, MonitorConfiguration.linearGain(24))
        let values: [Float] = [.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .nan, .infinity, -.infinity]
        XCTAssertEqual(render(rt, mono: values), [1, 1, -1, -1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(st_snapshot(rt).inputClips, 2)
        XCTAssertEqual(st_snapshot(rt).outputClips, 2)
        XCTAssertEqual(st_snapshot(rt).invalidSamples, 3)
        XCTAssertTrue(st_snapshot(rt).inputRMS.isFinite)
    }

    func testInvalidLinearGainSilencesAndExcessFiniteGainIsBounded() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        for invalid: Float in [.nan, .infinity, -.infinity, -1] {
            st_set_gain(rt, 1)
            XCTAssertEqual(render(rt, mono: [0.25]), [0.25, 0.25])
            st_set_gain(rt, invalid)
            XCTAssertEqual(render(rt, mono: [0.25]), [0, 0])
        }
        st_set_gain(rt, .greatestFiniteMagnitude)
        let output = render(rt, mono: [0.01])
        XCTAssertEqual(output[0], MonitorConfiguration.linearGain(24) * 0.01, accuracy: 0.000001)
        XCTAssertEqual(output[0], output[1])
    }

    func testMaximumGainStaysSilentWhenUnarmedMutedOrDisarmed() throws {
        let rt = try makeProcessor(ramp: 4)
        defer { st_destroy(rt) }
        let maximum = MonitorConfiguration.linearGain(24)
        let block: [Float] = [0.02, 0.02, 0.02, 0.02]
        let silence = Array(repeating: Float(0), count: 8)
        st_set_gain(rt, maximum)
        XCTAssertEqual(render(rt, mono: block), silence)
        st_arm(rt)
        XCTAssertEqual(render(rt, mono: block).last ?? 0, maximum * 0.02, accuracy: 0.000001)
        st_set_gain(rt, 0)
        let ramp = render(rt, mono: block)
        XCTAssertGreaterThan(ramp[0], ramp[2])
        XCTAssertGreaterThan(ramp[2], ramp[4])
        XCTAssertEqual(ramp[7], 0)
        XCTAssertTrue(st_is_silent(rt))
        XCTAssertEqual(render(rt, mono: block), silence)
        st_set_gain(rt, maximum)
        _ = render(rt, mono: block)
        st_disarm(rt)
        XCTAssertFalse(st_arm(rt))
        XCTAssertEqual(render(rt, mono: block), silence)
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.inputPeak, 0.02)
        XCTAssertEqual(snapshot.outputPeak, 0)
        XCTAssertEqual(snapshot.outputRMS, 0)
        XCTAssertEqual(snapshot.outputClips, 0)
    }

    func testBoundedFrameMismatchesAndMissingInput() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        XCTAssertEqual(render(rt, mono: [0.5], frames: 2), [0.5, 0.5, 0, 0])
        XCTAssertEqual(st_snapshot(rt).outputRMS, sqrt(0.125), accuracy: 0.00001)
        XCTAssertEqual(render(rt, mono: [0.3, 0.7], frames: 1), [0.3, 0.3])
        XCTAssertEqual(render(rt, mono: [], frames: 1), [0, 0])
        let limit = Int(STMaxFrames)
        XCTAssertEqual(render(rt, mono: Array(repeating: 0.5, count: limit)).last, 0.5)
        XCTAssertEqual(render(rt, mono: Array(repeating: 0.5, count: limit + 1)).last, 0)
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.underruns, 2)
        XCTAssertEqual(snapshot.overruns, 2)
        XCTAssertEqual(snapshot.callbacks, 5)
    }

    func testDisarmIsPermanentAndLayoutMismatchDisarms() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        let wrong = PCMList([[1, 1]], channels: [2])
        let output = PCMList([[0, 0]], channels: [2])
        process(rt, input: wrong, output: output)
        XCTAssertTrue(st_is_disarmed(rt))
        XCTAssertEqual(st_snapshot(rt).layoutFaults, 1)
        st_arm(rt)
        XCTAssertEqual(render(rt, mono: [1]), [0, 0])
    }

    func testDiscontinuousHALTimestampsAreCountedPerCycle() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        _ = render(rt, mono: [0, 0], inputTime: 0, outputTime: 10)
        _ = render(rt, mono: [0, 0], inputTime: 2, outputTime: 12)
        XCTAssertEqual(st_snapshot(rt).timestampGaps, 0)
        _ = render(rt, mono: [0, 0], inputTime: 5, outputTime: 15)
        XCTAssertEqual(st_snapshot(rt).timestampGaps, 1)
    }

    func testStartupMarkersSeparateSilentBuffersFromSignalAndSurviveLaterCallbacks() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        XCTAssertEqual(st_snapshot(rt).firstCallbackTicks, 0)
        _ = render(rt, mono: [], frames: 2)
        let outputOnly = st_snapshot(rt)
        XCTAssertGreaterThan(outputOnly.firstCallbackTicks, 0)
        XCTAssertGreaterThanOrEqual(outputOnly.firstOutputTicks, outputOnly.firstCallbackTicks)
        XCTAssertEqual(outputOnly.firstInputTicks, 0)
        XCTAssertEqual(outputOnly.firstSignalTicks, 0)
        _ = render(rt, mono: [.nan, 0])
        let silence = st_snapshot(rt)
        XCTAssertGreaterThanOrEqual(silence.firstInputTicks, outputOnly.firstOutputTicks)
        XCTAssertEqual(silence.firstSignalTicks, 0)
        XCTAssertEqual(render(rt, mono: [0.2]), [0, 0])
        let signal = st_snapshot(rt)
        XCTAssertGreaterThanOrEqual(signal.firstSignalTicks, silence.firstInputTicks)
        st_disarm(rt)
        _ = render(rt, mono: [0.7])
        let disarmed = st_snapshot(rt)
        XCTAssertEqual(disarmed.firstCallbackTicks, outputOnly.firstCallbackTicks)
        XCTAssertEqual(disarmed.firstSignalTicks, signal.firstSignalTicks)
        XCTAssertGreaterThanOrEqual(disarmed.disarmedTicks, signal.firstSignalTicks)
    }

    func testMuteAndUnmuteAtRealRampLengthHaveBoundedSampleSteps() throws {
        // 48 kHz with the app's 5 ms ramp.
        let rampFrames: UInt32 = 240
        let rt = try makeProcessor(ramp: rampFrames)
        defer { st_destroy(rt) }
        let level: Float = 0.5
        let gain = MonitorConfiguration.linearGain(0)
        st_arm(rt)
        var rendered: [Float] = []
        st_set_gain(rt, gain)
        for _ in 0..<4 { rendered += left(render(rt, mono: Array(repeating: level, count: 128))) }
        st_set_gain(rt, 0) // mute
        for _ in 0..<4 { rendered += left(render(rt, mono: Array(repeating: level, count: 128))) }
        st_set_gain(rt, gain) // unmute
        for _ in 0..<4 { rendered += left(render(rt, mono: Array(repeating: level, count: 128))) }

        let maximumStep = zip(rendered, rendered.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        XCTAssertLessThanOrEqual(maximumStep, level * gain / Float(rampFrames) + 1e-6)
        XCTAssertEqual(rendered[511], level * gain, accuracy: 1e-6)
        XCTAssertEqual(rendered[1023], 0)
        XCTAssertEqual(rendered.last ?? 0, level * gain, accuracy: 1e-6)
        XCTAssertTrue(rendered.allSatisfy(\.isFinite))
    }

    func testRampIsContinuousAcrossIrregularBlockSizes() throws {
        let rt = try makeProcessor(ramp: 8)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        var rendered: [Float] = []
        for size in [1, 3, 2, 1, 5, 4] {
            rendered += left(render(rt, mono: Array(repeating: 1, count: size)))
        }
        let expected: [Float] = [0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1, 1, 1, 1, 1, 1, 1, 1, 1]
        XCTAssertEqual(rendered.count, expected.count)
        for (value, target) in zip(rendered, expected) { XCTAssertEqual(value, target, accuracy: 1e-6) }
    }

    func testGainReversalMidRampStartsFromCurrentLevel() throws {
        let rt = try makeProcessor(ramp: 4)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        XCTAssertEqual(left(render(rt, mono: [1, 1])), [0.25, 0.5])
        st_set_gain(rt, 0)
        XCTAssertEqual(left(render(rt, mono: [1, 1, 1, 1])), [0.375, 0.25, 0.125, 0])
        XCTAssertTrue(st_is_silent(rt))
    }

    func testTimestampGapFadesBackInInsteadOfJumpingToFullGain() throws {
        let rt = try makeProcessor(ramp: 4)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        _ = render(rt, mono: [1, 1, 1, 1], inputTime: 0, outputTime: 0)
        XCTAssertEqual(left(render(rt, mono: [1, 1, 1, 1], inputTime: 4, outputTime: 4)), [1, 1, 1, 1])
        // HAL skipped frames: the block after the gap restarts the ramp from silence.
        XCTAssertEqual(left(render(rt, mono: [1, 1, 1, 1], inputTime: 100, outputTime: 100)), [0.25, 0.5, 0.75, 1])
        XCTAssertEqual(st_snapshot(rt).timestampGaps, 1)
    }

    func testEmptyAndMissingBuffersAreSilentAndCounted() throws {
        let rt = try makeProcessor(ramp: 1)
        defer { st_destroy(rt) }
        st_arm(rt)
        st_set_gain(rt, 1)
        XCTAssertEqual(render(rt, mono: [], frames: 0), [])
        XCTAssertEqual(render(rt, mono: [0.5], frames: 0), [])
        let snapshot = st_snapshot(rt)
        XCTAssertEqual(snapshot.callbacks, 2)
        XCTAssertEqual(snapshot.underruns, 2)
        XCTAssertEqual(snapshot.outputFrames, 0)
        // A null client is ignored without touching the buffers.
        let input = PCMList([[1]], channels: [1])
        let output = PCMList([[0.25, 0.25]], channels: [2])
        var stamp = AudioTimeStamp()
        XCTAssertEqual(st_io(0, &stamp, input.list.unsafePointer, &stamp, output.list.unsafeMutablePointer, &stamp, nil),
                       noErr)
        XCTAssertEqual(output.samples(0), [0.25, 0.25])
    }

    func testRepeatedCreateArmProcessDisarmDestroyIsIndependent() throws {
        for iteration in 0..<2_000 {
            let rt = try makeProcessor(ramp: 2)
            st_set_gain(rt, 1)
            XCTAssertTrue(st_arm(rt))
            _ = render(rt, mono: [0.5, 0.5, 0.5])
            let snapshot = st_snapshot(rt)
            XCTAssertEqual(snapshot.callbacks, 1, "iteration \(iteration)")
            XCTAssertEqual(snapshot.inputFrames, 3)
            st_disarm(rt)
            XCTAssertTrue(st_is_disarmed(rt))
            XCTAssertFalse(st_arm(rt))
            st_destroy(rt)
        }
    }

    func testSnapshotsAreSafeWhileAnotherThreadRenders() throws {
        let rt = try makeProcessor(ramp: 16)
        defer { st_destroy(rt) }
        st_arm(rt)
        let blocks = 5_000
        let address = UInt(bitPattern: UnsafeMutableRawPointer(rt))
        let renderer = Thread {
            guard let pointer = OpaquePointer(bitPattern: address) else { return }
            let input = PCMList([Array(repeating: 0.25, count: 64)], channels: [1])
            let output = PCMList([Array(repeating: 0, count: 128)], channels: [2])
            var stamp = AudioTimeStamp()
            for _ in 0..<blocks {
                _ = st_io(0, &stamp, input.list.unsafePointer, &stamp, output.list.unsafeMutablePointer, &stamp,
                          UnsafeMutableRawPointer(pointer))
            }
        }
        renderer.start()
        var last: UInt64 = 0
        var toggle = false
        while !renderer.isFinished {
            toggle.toggle()
            st_set_gain(rt, toggle ? 1 : 0)
            let snapshot = st_snapshot(rt)
            XCTAssertGreaterThanOrEqual(snapshot.callbacks, last)
            XCTAssertTrue(snapshot.outputPeak.isFinite && snapshot.outputPeak <= 0.25)
            last = snapshot.callbacks
        }
        XCTAssertEqual(st_snapshot(rt).callbacks, UInt64(blocks))
    }

    private func left(_ interleaved: [Float]) -> [Float] {
        stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] }
    }

    private func makeProcessor(ramp: UInt32) throws -> OpaquePointer {
        let map = STLayout(input: STChannel(buffer: 0, channel: 0, channels: 1),
                           left: STChannel(buffer: 0, channel: 0, channels: 2),
                           right: STChannel(buffer: 0, channel: 1, channels: 2),
                           inputBuffers: 1, outputBuffers: 1, rampFrames: ramp)
        return try XCTUnwrap(st_create(map))
    }

    private func render(_ rt: OpaquePointer, mono: [Float], frames: Int? = nil,
                        inputTime: Double? = nil, outputTime: Double? = nil) -> [Float] {
        let input = PCMList([mono], channels: [1])
        let output = PCMList([Array(repeating: 0, count: 2 * (frames ?? mono.count))], channels: [2])
        process(rt, input: input, output: output, inputTime: inputTime, outputTime: outputTime)
        return output.samples(0)
    }

    private func process(_ rt: OpaquePointer, input: PCMList, output: PCMList,
                         inputTime: Double? = nil, outputTime: Double? = nil) {
        var now = AudioTimeStamp()
        var inStamp = AudioTimeStamp()
        var outStamp = AudioTimeStamp()
        if let inputTime {
            inStamp.mSampleTime = inputTime
            inStamp.mFlags = .sampleTimeValid
        }
        if let outputTime {
            outStamp.mSampleTime = outputTime
            outStamp.mFlags = .sampleTimeValid
        }
        XCTAssertEqual(st_io(0, &now, input.list.unsafePointer, &inStamp,
                             output.list.unsafeMutablePointer, &outStamp, UnsafeMutableRawPointer(rt)), noErr)
    }
}

private final class PCMList {
    let list: UnsafeMutableAudioBufferListPointer
    private let storage: [UnsafeMutablePointer<Float>]

    init(_ samples: [[Float]], channels: [UInt32]) {
        list = AudioBufferList.allocate(maximumBuffers: samples.count)
        storage = samples.map { values in
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: max(1, values.count))
            values.withUnsafeBufferPointer { source in
                if let base = source.baseAddress, !values.isEmpty { pointer.initialize(from: base, count: values.count) }
            }
            return pointer
        }
        for index in samples.indices {
            list[index] = AudioBuffer(mNumberChannels: channels[index],
                                      mDataByteSize: UInt32(samples[index].count * MemoryLayout<Float>.size),
                                      mData: samples[index].isEmpty ? nil : storage[index])
        }
    }

    func samples(_ buffer: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: storage[buffer], count: Int(list[buffer].mDataByteSize) / MemoryLayout<Float>.size))
    }

    deinit {
        storage.forEach { $0.deallocate() }
        list.unsafeMutablePointer.deallocate()
    }
}
