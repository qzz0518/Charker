import Foundation

/// Notices a port whose device has finished charging (#6): its power fell below
/// ``threshold`` and stayed there for ``duration``, by reading time rather than
/// by count, after it had been charging above it.
///
/// A port that is switched off, or on with no voltage (nothing attached), has
/// been unplugged, and telling the person it is full would be wrong; that port
/// simply starts over. A device still attached but drawing nothing — a power
/// bank or earbud case that has stopped — is below the threshold like any
/// other, and finishes.
public struct ChargeDoneDetector: Sendable, Equatable {
    public var threshold: Double
    public var duration: TimeInterval

    /// A port counts as charging only once it draws this much over the
    /// threshold, so a reading that hovers on the line cannot fire again and
    /// again.
    public static let armingMargin = 1.0
    /// Readings further apart than this (sleep, a dropped link) say nothing
    /// about the time in between, so the "below since" clock starts over.
    public static let maximumGap: TimeInterval = 120

    private var armed: Set<ChargerPortID> = []
    private var belowSince: [ChargerPortID: Date] = [:]
    private var lastReadingAt: Date?

    public init(threshold: Double, duration: TimeInterval) {
        self.threshold = threshold
        self.duration = duration
    }

    /// Feeds one reading; returns the ports that have just finished, each once.
    public mutating func observe(_ reading: ChargerReading) -> [ChargerPortReading] {
        let now = reading.receivedAt
        if let last = lastReadingAt, now.timeIntervalSince(last) > Self.maximumGap {
            belowSince = [:]
        }
        lastReadingAt = now

        var finished: [ChargerPortReading] = []
        let present = Set(reading.ports.map(\.port))
        for id in armed.subtracting(present) { disarm(id) }

        for port in reading.ports {
            let id = port.port
            guard port.isOn, port.voltage > 3 else {
                disarm(id)
                continue
            }
            if port.power >= threshold + Self.armingMargin {
                armed.insert(id)
                belowSince[id] = nil
                continue
            }
            guard armed.contains(id) else { continue }
            guard port.power < threshold else {
                belowSince[id] = nil
                continue
            }
            let since = belowSince[id] ?? now
            belowSince[id] = since
            if now.timeIntervalSince(since) >= duration {
                disarm(id)
                finished.append(port)
            }
        }
        return finished
    }

    /// Forgets every port, for a charger or product change.
    public mutating func reset() {
        armed = []
        belowSince = [:]
        lastReadingAt = nil
    }

    private mutating func disarm(_ id: ChargerPortID) {
        armed.remove(id)
        belowSince[id] = nil
    }
}

/// The request a charge-done alert sends to the user's own URL.
///
/// One JSON body: ServerChan's own reference client POSTs `title`/`desp` as
/// JSON to `sctapi.ftqq.com/<key>.send`, `body` is Bark's name for the text,
/// and a home-made endpoint gets the readings too.
public enum ChargeDoneWebhook {
    public struct Event: Sendable, Equatable {
        public var title: String
        public var device: String
        public var port: String
        public var voltage: Double
        public var current: Double
        public var power: Double
        public var at: Date

        public init(
            title: String, device: String, port: String,
            voltage: Double, current: Double, power: Double, at: Date
        ) {
            self.title = title
            self.device = device
            self.port = port
            self.voltage = voltage
            self.current = current
            self.power = power
            self.at = at
        }
    }

    /// Only `http` and `https` with a host. Anything else is refused rather
    /// than handed to URLSession.
    public static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    public static func request(to url: URL, event: Event) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let formatter = ISO8601DateFormatter()
        let body: [String: Any] = [
            "title": event.title,
            "body": event.device,
            "desp": event.device,
            "device": event.device,
            "port": event.port,
            "voltage": rounded(event.voltage, 3),
            "current": rounded(event.current, 3),
            "power": rounded(event.power, 2),
            "time": formatter.string(from: event.at),
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// A decimal, so JSON carries `0.1` rather than `0.10000000000000001`.
    private static func rounded(_ value: Double, _ places: Int) -> NSDecimalNumber {
        guard value.isFinite else { return 0 }
        return NSDecimalNumber(string: String(format: "%.\(places)f", value))
    }
}
