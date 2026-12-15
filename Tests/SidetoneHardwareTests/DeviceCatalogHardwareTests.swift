import CoreAudio
import Foundation
import XCTest
@testable import SidetoneCore

/// Read-only checks against the audio devices attached to this Mac. They open no
/// audio stream, need no microphone permission and change no device setting.
/// They are skipped unless SIDETONE_HARDWARE_TESTS=1 (scripts/test.sh --hardware).
/// Set SIDETONE_TEST_INPUT_UID and SIDETONE_TEST_OUTPUT_UID to require specific devices.
final class DeviceCatalogHardwareTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipUnless(environment["SIDETONE_HARDWARE_TESTS"] == "1",
                          "Hardware tests run only with SIDETONE_HARDWARE_TESTS=1.")
    }

    func testCatalogPublishesStableUIDsAndValidLayouts() throws {
        let devices = Endpoint.catalog()
        XCTAssertFalse(devices.isEmpty, "Core Audio reported no physical devices")
        XCTAssertEqual(Set(devices.map(\.uid)).count, devices.count, "Device UIDs must be unique")
        for device in devices {
            XCTAssertFalse(device.uid.isEmpty, device.name)
            XCTAssertTrue((device.inputs + device.outputs).allSatisfy { (1...256).contains($0) }, device.name)
            // The persisted preference key must resolve to the same device on a second enumeration.
            XCTAssertEqual(Endpoint.catalog().first { $0.uid == device.uid }?.id, device.id, device.name)
            let rate = HAL.rate(device.id)
            XCTAssertTrue(rate.map { (8_000...768_000).contains($0) } ?? true, "\(device.name) rate \(String(describing: rate))")
            print("[hardware] \(device.name) uid=\(device.uid) in=\(device.inputs) out=\(device.outputs) " +
                  "rate=\(rate.map { String($0) } ?? "nil") selectableOutput=\(device.selectableOutput)")
        }
    }

    func testRequestedDevicesArePresentAndUsable() throws {
        let inputUID = environment["SIDETONE_TEST_INPUT_UID"] ?? ""
        let outputUID = environment["SIDETONE_TEST_OUTPUT_UID"] ?? ""
        try XCTSkipIf(inputUID.isEmpty || outputUID.isEmpty,
                      "Set SIDETONE_TEST_INPUT_UID and SIDETONE_TEST_OUTPUT_UID to check a specific route.")
        let devices = Endpoint.catalog()
        let input = try XCTUnwrap(Endpoint.selected(inputUID, in: devices, output: false))
        let output = try XCTUnwrap(Endpoint.selected(outputUID, in: devices, output: true))
        XCTAssertGreaterThan(input.inputCount, 0)
        XCTAssertGreaterThanOrEqual(output.outputCount, 2)
        let details = DeviceDetails(endpoint: output, scope: HAL.output, channel: 0)
        XCTAssertNotNil(details.frames)
        XCTAssertNotNil(details.rate)
    }
}
