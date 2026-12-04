import XCTest
@testable import ClaudeMonitor

final class ProcessRunnerTests: XCTestCase {
    /// Output far beyond the pipe buffer on both streams must not deadlock —
    /// the shape that once hung `security find-generic-password` for days.
    func test_drainsLargeStdoutAndStderr() throws {
        let script = "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2"
        let result = try ProcessRunner.run("/bin/sh", ["-c", script], timeout: 10)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout.count, 300_000)
        XCTAssertEqual(result.stderr.count, 300_000)
    }

    func test_reportsExitStatusAndStderr() throws {
        let result = try ProcessRunner.run("/bin/sh", ["-c", "echo nope >&2; exit 44"], timeout: 10)
        XCTAssertEqual(result.status, 44)
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "nope\n")
        XCTAssertTrue(result.stdout.isEmpty)
    }

    func test_killsAndThrowsAfterTimeout() {
        let start = Date()
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sleep", ["30"], timeout: 0.5)) { error in
            XCTAssertTrue(error is ProcessRunner.TimedOut)
            XCTAssertEqual(error.localizedDescription, "sleep 30 timed out after 0.5s")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// Closing both pipes doesn't end the wait — the child's exit is under the
    /// same deadline.
    func test_timesOutWhenChildClosesPipesButKeepsRunning() {
        let start = Date()
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sh", ["-c", "exec >&- 2>&-; sleep 30"], timeout: 0.5)) { error in
            XCTAssertTrue(error is ProcessRunner.TimedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// A descendant still holding the pipes after the child exits must not
    /// keep the caller (or a reader thread) blocked.
    func test_timesOutWhenDescendantHoldsPipesOpen() {
        let start = Date()
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sh", ["-c", "sleep 30 & exit 44"], timeout: 0.5)) { error in
            XCTAssertTrue(error is ProcessRunner.TimedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func test_throwsWhenExecutableIsMissing() {
        XCTAssertThrowsError(try ProcessRunner.run("/nonexistent/tool", [], timeout: 1))
    }

    /// Many short runs in a row: no leaked descriptors or unbalanced groups.
    func test_repeatedRunsStayClean() throws {
        for i in 0..<50 {
            let result = try ProcessRunner.run("/bin/echo", ["\(i)"], timeout: 5)
            XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "\(i)\n")
        }
    }
}
