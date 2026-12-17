import Foundation
import XCTest
@testable import CharkerCore

final class ChargeDoneDetectorTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ watts: Double, at seconds: TimeInterval, port: ChargerPortID = .c1) -> ChargerReading {
        reading([port: watts], at: seconds)
    }

    /// 5 V and whatever current makes the wattage, so 0 W is a device still
    /// attached and drawing nothing; nil leaves the port out of the reading.
    private func reading(_ watts: [ChargerPortID: Double?], at seconds: TimeInterval) -> ChargerReading {
        let ports = watts.compactMap { id, value -> ChargerPortReading? in
            guard let value else { return nil }
            return ChargerPortReading(
                port: id, statusCode: 1, voltage: 5, current: value / 5, power: value
            )
        }
        return ChargerReading(product: .a2687, ports: ports, receivedAt: start.addingTimeInterval(seconds))
    }

    /// Nothing attached: the port is on but has no voltage, as the 160W and
    /// the simulator report an empty port. `statusCode: 0` is a port switched off.
    private func empty(at seconds: TimeInterval, statusCode: UInt8 = 1) -> ChargerReading {
        ChargerReading(
            product: .a2687,
            ports: [ChargerPortReading(port: .c1, statusCode: statusCode, voltage: 0, current: 0, power: 0)],
            receivedAt: start.addingTimeInterval(seconds)
        )
    }

    func testFiresOnceAfterStayingBelowForTheWholeDuration() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        XCTAssertEqual(detector.observe(reading(18, at: 0)), [])
        XCTAssertEqual(detector.observe(reading(0.5, at: 6)), [])
        XCTAssertEqual(detector.observe(reading(0.5, at: 60)), [])
        let fired = detector.observe(reading(0.5, at: 66))
        XCTAssertEqual(fired.map(\.port), [.c1])
        XCTAssertEqual(detector.observe(reading(0.5, at: 200)), [], "fires once, not every reading after")
    }

    func testRisingAboveTheThresholdRestartsTheClock() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading(18, at: 0))
        _ = detector.observe(reading(0.5, at: 10))
        _ = detector.observe(reading(1.5, at: 50))
        XCTAssertEqual(detector.observe(reading(0.5, at: 80)), [])
        XCTAssertEqual(detector.observe(reading(0.5, at: 120)), [])
        XCTAssertEqual(detector.observe(reading(0.5, at: 140)).map(\.port), [.c1])
    }

    func testNeverChargingDoesNotFire() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        for second in stride(from: 0.0, through: 600, by: 6) {
            XCTAssertEqual(detector.observe(reading(0.5, at: second)), [])
        }
    }

    func testHoveringJustAboveTheThresholdDoesNotArm() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        for second in stride(from: 0.0, through: 600, by: 6) {
            let watts = Int(second / 6) % 2 == 0 ? 1.5 : 0.8
            XCTAssertEqual(detector.observe(reading(watts, at: second)), [])
        }
    }

    func testUnpluggingIsNotFinishing() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading(18, at: 0))
        XCTAssertEqual(detector.observe(empty(at: 6)), [])
        XCTAssertEqual(detector.observe(empty(at: 120)), [])
        XCTAssertEqual(detector.observe(reading(0.5, at: 180)), [], "a new device has to charge first")
        XCTAssertEqual(detector.observe(reading(0.5, at: 400)), [])

        _ = detector.observe(reading(18, at: 500))
        XCTAssertEqual(detector.observe(empty(at: 506, statusCode: 0)), [], "switched off")
        XCTAssertEqual(detector.observe(empty(at: 600, statusCode: 0)), [])

        _ = detector.observe(reading(18, at: 700))
        XCTAssertEqual(detector.observe(reading([.c1: nil], at: 706)), [], "left out of the reading")
        XCTAssertEqual(detector.observe(reading(0.5, at: 800)), [])
    }

    func testADeviceThatStopsDrawingWhenFullFinishes() {
        // A power bank or earbud case: still attached, 0 A once it is full.
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading(10, at: 0))
        XCTAssertEqual(detector.observe(reading(0, at: 6)), [])
        XCTAssertEqual(detector.observe(reading(0, at: 66)).map(\.port), [.c1])
    }

    func testAGapInTheReadingsRestartsTheClock() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading(18, at: 0))
        _ = detector.observe(reading(0.5, at: 6))
        XCTAssertEqual(detector.observe(reading(0.5, at: 600)), [], "nothing is known about the sleep")
        XCTAssertEqual(detector.observe(reading(0.5, at: 660)).map(\.port), [.c1])
    }

    func testPortsAreIndependent() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading([.c1: 18, .c2: 30], at: 0))
        _ = detector.observe(reading([.c1: 0.5, .c2: 30], at: 10))
        XCTAssertEqual(detector.observe(reading([.c1: 0.5, .c2: 0.5], at: 70)).map(\.port), [.c1])
        XCTAssertEqual(detector.observe(reading([.c1: 0.5, .c2: 0.5], at: 130)).map(\.port), [.c2])
    }

    func testResetForgetsEverything() {
        var detector = ChargeDoneDetector(threshold: 1, duration: 60)
        _ = detector.observe(reading(18, at: 0))
        _ = detector.observe(reading(0.5, at: 6))
        detector.reset()
        XCTAssertEqual(detector.observe(reading(0.5, at: 100)), [])
    }

    func testWebhookAcceptsOnlyHTTPURLs() {
        XCTAssertNotNil(ChargeDoneWebhook.url(from: " https://sctapi.ftqq.com/KEY.send "))
        XCTAssertNotNil(ChargeDoneWebhook.url(from: "http://192.168.1.10:8123/api/webhook/x"))
        XCTAssertNil(ChargeDoneWebhook.url(from: "file:///etc/passwd"))
        XCTAssertNil(ChargeDoneWebhook.url(from: "ftp://example.com"))
        XCTAssertNil(ChargeDoneWebhook.url(from: "example.com"))
        XCTAssertNil(ChargeDoneWebhook.url(from: ""))
    }

    func testWebhookBodyCarriesTheFieldsServerChanReads() throws {
        let url = try XCTUnwrap(ChargeDoneWebhook.url(from: "https://example.com/hook"))
        let request = ChargeDoneWebhook.request(to: url, event: .init(
            title: "C1 充满了", device: "Anker Prime 160W", port: "C1",
            voltage: 5.0123, current: 0.0987, power: 0.4947, at: start
        ))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(body["title"] as? String, "C1 充满了")
        XCTAssertEqual(body["desp"] as? String, "Anker Prime 160W")
        XCTAssertEqual(body["body"] as? String, "Anker Prime 160W")
        XCTAssertEqual(body["port"] as? String, "C1")
        XCTAssertEqual(body["power"] as? Double, 0.49)
        XCTAssertEqual(body["time"] as? String, "2027-01-15T08:00:00Z")
    }

    func testPreferencesRoundTripAndClamp() {
        let defaults = MemoryDefaults()
        let store = PreferencesStore(defaults: defaults)
        var prefs = store.load()
        XCTAssertFalse(prefs.chargeDoneAlertEnabled)
        XCTAssertEqual(prefs.chargeDoneWatts, 1)
        XCTAssertEqual(prefs.chargeDoneMinutes, 1)
        prefs.chargeDoneAlertEnabled = true
        prefs.chargeDoneWatts = 3
        prefs.chargeDoneMinutes = 99
        prefs.chargeDoneWebhookURL = "https://example.com/hook"
        store.save(prefs)

        let loaded = PreferencesStore(defaults: defaults).load()
        XCTAssertTrue(loaded.chargeDoneAlertEnabled)
        XCTAssertEqual(loaded.chargeDoneWatts, 3)
        XCTAssertEqual(loaded.chargeDoneMinutes, Preferences.chargeDoneMinutesRange.upperBound)
        XCTAssertEqual(loaded.chargeDoneWebhookURL, "https://example.com/hook")
    }
}
