import Foundation

/// Collects control messages while an earlier ADB write waits for its OKAY.
/// ADB allows one unacknowledged packet per stream, so one packet per touch event caps input at one event
/// per round trip and the queue grows during a swipe. Sending everything pending at once keeps it bounded.
final class ControlOutbox {
    enum Admission: Equatable { case schedule, queued, full }
    private let lock = NSLock(), limit: Int
    private var bytes = Data(), count = 0, scheduled = false
    init(limit: Int = 256) { self.limit = limit }
    /// `.schedule` means the caller must start one drain; `.queued` means a drain is already due.
    func enqueue(_ message: Data) -> Admission {
        lock.withValue {
            guard count < limit else { return .full }
            bytes += message; count += 1
            if scheduled { return .queued }
            scheduled = true; return .schedule
        }
    }
    /// Returns every pending message in order, or nil when the drain is finished.
    func take() -> Data? {
        lock.withValue {
            guard count > 0 else { scheduled = false; return nil }
            defer { bytes = Data(); count = 0 }
            return bytes
        }
    }
    var depth: Int { lock.withValue { count } }
}

/// Decides when received packets are acknowledged. Small amounts are acknowledged on arrival, so the peer can
/// send the next packet while a frame is decoding; beyond the window, acknowledgement waits for consumption.
struct AckWindow {
    let limit: Int
    private(set) var buffered = 0
    private var owed: [Int] = []
    init(limit: Int = 32 * 1024) { self.limit = limit }
    /// Sizes of the packets to acknowledge now, one OKAY each.
    mutating func received(_ count: Int) -> [Int] { buffered += count; owed.append(count); return release() }
    mutating func consumed(_ count: Int) -> [Int] { buffered -= count; return release() }
    private mutating func release() -> [Int] { guard buffered <= limit else { return [] }; defer { owed = [] }; return owed }
}

/// Tracks when a stream may send. Without delayed ACK, one packet may be in flight. With it, each OKAY carries
/// an Int32 byte count that adds send credit, and the first OKAY grants the initial credit.
struct SendWindow {
    let delayed: Bool
    private var credit = 0, outstanding = 0, opened = false, acknowledged = false
    init(delayed: Bool) { self.delayed = delayed }
    var writable: Bool { delayed ? credit > 0 : acknowledged }
    var drained: Bool { delayed ? opened && outstanding <= 0 : acknowledged }
    mutating func sent(_ count: Int) { if delayed { credit -= count; outstanding += count } else { acknowledged = false } }
    mutating func ack(_ payload: Data) {
        guard delayed else { acknowledged = true; return }
        guard payload.count == 4 else { return }
        let bytes = Int(Int32(bitPattern: payload.uint32LE())); credit += bytes
        if opened { outstanding -= bytes } else { opened = true }
    }
}

enum AdbFeatures {
    static let delayedAck = "delayed_ack"
    /// No trailing NUL: adbd would read it as part of the feature name and then reject every OPEN with a window.
    static let hostBanner = Data("host::features=\(delayedAck)".utf8)
    /// Receive credit per stream. It keeps several frames in flight without hiding seconds of stale video.
    static let receiveCredit: UInt32 = 128 * 1024
    static func parse(banner: Data) -> Set<String> {
        let text = String(decoding: banner, as: UTF8.self).replacingOccurrences(of: "\0", with: "")
        guard let list = text.components(separatedBy: ";").compactMap({ $0.components(separatedBy: "::").last }).first(where: { $0.hasPrefix("features=") }) else { return [] }
        return Set(list.dropFirst(9).split(separator: ",").map(String.init))
    }
}

/// Rolling measurements used to tell network, decoder and input delays apart. Times are in seconds.
public final class StreamStats {
    public struct Snapshot: Equatable {
        public var fps = 0.0, megabits = 0.0
        /// Average delay above the fastest frame of this session. It shows queueing, not absolute latency.
        public var queueing = 0.0
        public var worstGap = 0.0, decode = 0.0, roundTrip = 0.0, worstRoundTrip = 0.0
        public var controlDepth = 0
        /// ADB packets per frame; about 2 means frame headers cost an extra round trip without delayed ACK.
        public var packetsPerFrame = 0.0
    }
    private let lock = NSLock()
    private var start: TimeInterval?, lastArrival: TimeInterval?, fastest: Double?
    private var frames = 0, bytes = 0, decodes = 0, trips = 0, packets = 0
    private var delay = 0.0, decode = 0.0, trip = 0.0
    private var window = Snapshot(), latest = Snapshot()
    public init() {}
    public static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func frame(pts: UInt64, bytes count: Int, at now: TimeInterval) {
        lock.withValue {
            if start == nil { start = now }
            let raw = now - Double(pts) / 1_000_000
            fastest = min(fastest ?? raw, raw); delay += raw
            if let lastArrival { window.worstGap = max(window.worstGap, now - lastArrival) }
            lastArrival = now; frames += 1; bytes += count
        }
    }
    func packet() { lock.withValue { packets += 1 } }
    func decoded(_ duration: TimeInterval) { lock.withValue { decode += duration; decodes += 1 } }
    func roundTrip(_ duration: TimeInterval) { lock.withValue { trip += duration; trips += 1; window.worstRoundTrip = max(window.worstRoundTrip, duration) } }
    func control(depth: Int) { lock.withValue { window.controlDepth = max(window.controlDepth, depth) } }
    /// Completes the current window after about one second; earlier calls return the previous result.
    public func snapshot(at now: TimeInterval = StreamStats.now) -> Snapshot {
        lock.withValue {
            guard let begun = start else { return latest }
            let elapsed = now - begun
            guard elapsed >= 0.9 else { return latest }
            window.fps = Double(frames) / elapsed; window.megabits = Double(bytes) * 8 / elapsed / 1_000_000
            window.queueing = frames > 0 ? delay / Double(frames) - (fastest ?? 0) : 0
            window.decode = decodes > 0 ? decode / Double(decodes) : 0
            window.roundTrip = trips > 0 ? trip / Double(trips) : 0
            window.packetsPerFrame = frames > 0 ? Double(packets) / Double(frames) : 0
            latest = window; window = Snapshot(); start = now
            frames = 0; bytes = 0; decodes = 0; trips = 0; packets = 0; delay = 0; decode = 0; trip = 0
            return latest
        }
    }
}
