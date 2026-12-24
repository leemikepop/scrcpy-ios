import XCTest
@testable import ScrcpyCore

final class StreamFlowTests: XCTestCase {
    func testControlOutboxMergesPendingMessagesInOrder() {
        let outbox = ControlOutbox()
        XCTAssertEqual(outbox.enqueue(Data([1])), .schedule)
        XCTAssertEqual(outbox.enqueue(Data([2, 3])), .queued)
        XCTAssertEqual(outbox.take(), Data([1, 2, 3]))
        // Still draining: a message arriving during the write must not start a second drain.
        XCTAssertEqual(outbox.enqueue(Data([4])), .queued)
        XCTAssertEqual(outbox.take(), Data([4])); XCTAssertNil(outbox.take())
        XCTAssertEqual(outbox.enqueue(Data([5])), .schedule)
    }
    func testControlOutboxRejectsOverflowAndRecovers() {
        let outbox = ControlOutbox(limit: 2)
        _ = outbox.enqueue(Data([1])); _ = outbox.enqueue(Data([2]))
        XCTAssertEqual(outbox.enqueue(Data([3])), .full)
        XCTAssertEqual(outbox.take(), Data([1, 2]))
        XCTAssertEqual(outbox.enqueue(Data([4])), .queued)
    }
    func testSwipeBacklogStaysWithinOneRoundTrip() {
        // 120 Hz touches over a 25 ms round trip: one packet per event would leave about 80 of 120 queued.
        let outbox = ControlOutbox(); var ready = 0, worst = 0, sent = 0
        for millisecond in 0..<1000 {
            if millisecond % 8 == 0 { _ = outbox.enqueue(Data([0])) }
            worst = max(worst, outbox.depth)
            if millisecond >= ready, let batch = outbox.take() { sent += batch.count; ready = millisecond + 25 }
        }
        XCTAssertLessThanOrEqual(worst, 4); XCTAssertEqual(sent + outbox.depth, 125)
    }
    func testAckWindowAcknowledgesEarlyButKeepsBackPressure() {
        var window = AckWindow(limit: 100)
        XCTAssertEqual(window.received(12), [12])
        XCTAssertEqual(window.received(200), [])
        XCTAssertEqual(window.consumed(12), [])
        XCTAssertEqual(window.consumed(200), [200])
        XCTAssertEqual(window.consumed(0), [])
    }
    func testSendWindowWithoutDelayedAckAllowsOnePacket() {
        var window = SendWindow(delayed: false)
        XCTAssertFalse(window.writable); window.ack(Data()); XCTAssertTrue(window.writable)
        window.sent(10); XCTAssertFalse(window.writable); XCTAssertFalse(window.drained)
        window.ack(Data()); XCTAssertTrue(window.drained)
    }
    func testSendWindowSpendsAndRestoresDelayedAckCredit() {
        func payload(_ value: Int32) -> Data { var data = Data(); data.appendLE(UInt32(bitPattern: value)); return data }
        var window = SendWindow(delayed: true)
        XCTAssertFalse(window.writable); window.ack(payload(100)); XCTAssertTrue(window.writable && window.drained)
        window.sent(60); XCTAssertTrue(window.writable); XCTAssertFalse(window.drained)
        window.sent(60); XCTAssertFalse(window.writable)
        window.ack(payload(60)); XCTAssertTrue(window.writable); XCTAssertFalse(window.drained)
        window.ack(payload(60)); XCTAssertTrue(window.drained)
    }
    func testDelayedAckOnlyFromAdvertisedFeatures() {
        XCTAssertTrue(AdbFeatures.parse(banner: Data("device::ro.product.name=a;ro.product.model=b;features=shell_v2,delayed_ack,cmd\0".utf8)).contains("delayed_ack"))
        // altdb closes the connection when OPEN carries a window, so its banner must not enable delayed ACK.
        XCTAssertFalse(AdbFeatures.parse(banner: Data("device::ro.product.name=a;features=shell_v2,cmd,stat_v2,ls_v2,sendrecv_v2;\0".utf8)).contains("delayed_ack"))
        XCTAssertEqual(AdbFeatures.parse(banner: Data("device::features=a,b\0".utf8)), ["a", "b"])
        XCTAssertEqual(AdbFeatures.parse(banner: Data("device::\0".utf8)), [])
        XCTAssertEqual(AdbFeatures.hostBanner, Data("host::features=delayed_ack".utf8))
    }
    func testStreamStatsReportQueueingAboveFastestFrame() {
        let stats = StreamStats()
        stats.frame(pts: 0, bytes: 125_000, at: 10); stats.frame(pts: 500_000, bytes: 125_000, at: 10.6)
        stats.roundTrip(0.01); stats.roundTrip(0.03); stats.control(depth: 3)
        XCTAssertEqual(stats.snapshot(at: 10.5), StreamStats.Snapshot())
        let value = stats.snapshot(at: 11)
        XCTAssertEqual(value.fps, 2, accuracy: 0.001); XCTAssertEqual(value.megabits, 2, accuracy: 0.001)
        XCTAssertEqual(value.queueing, 0.05, accuracy: 0.001); XCTAssertEqual(value.worstGap, 0.6, accuracy: 0.001)
        XCTAssertEqual(value.roundTrip, 0.02, accuracy: 0.001); XCTAssertEqual(value.worstRoundTrip, 0.03, accuracy: 0.001)
        XCTAssertEqual(value.controlDepth, 3)
    }
}
