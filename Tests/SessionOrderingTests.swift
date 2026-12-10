import XCTest
@testable import ClaudeMonitor

final class SessionOrderingTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    private func session(_ id: String, _ state: SessionState, at offset: TimeInterval) -> Session {
        Session(id: id, cwd: "/tmp/\(id)", tty: "/dev/ttys00\(id.count)", pid: 1,
                state: state, enteredStateAt: base.addingTimeInterval(offset))
    }

    func test_arrivalOrderIsUnchanged() {
        let sessions = [session("a", .waiting, at: 0), session("b", .working, at: 50),
                        session("c", .needsYou, at: 100)]
        XCTAssertEqual(SessionOrdering.sorted(sessions, by: .arrival).map(\.id), ["a", "b", "c"])
    }

    func test_recentlyIdleFirst_putsActiveOnTopThenIdleByMostRecent() {
        let sessions = [
            session("stale", .waiting, at: 0),
            session("work1", .working, at: 300),
            session("fresh", .waiting, at: 200),
            session("bg", .backgroundWorking, at: 10),
            session("ask", .needsYou, at: 100),
            session("work2", .working, at: 5),
        ]
        XCTAssertEqual(SessionOrdering.sorted(sessions, by: .recentlyIdleFirst).map(\.id),
                       ["work1", "bg", "work2", "fresh", "ask", "stale"])
    }

    func test_recentlyIdleFirst_equalTimestampsKeepArrivalOrder() {
        let sessions = [session("x", .waiting, at: 50), session("y", .needsYou, at: 50),
                        session("z", .waiting, at: 50)]
        XCTAssertEqual(SessionOrdering.sorted(sessions, by: .recentlyIdleFirst).map(\.id), ["x", "y", "z"])
    }
}
