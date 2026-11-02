import XCTest
@testable import ClaudeMonitor

final class OpenCodeUsageTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-02T20:00:00Z")!

    private func decode(_ json: String) throws -> OpenCodeGoUsageResponse {
        try JSONDecoder().decode(OpenCodeGoUsageResponse.self, from: Data(json.utf8))
    }

    // MARK: - Auth file

    func test_goAPIKey_readsOnlyTheGoEntry() {
        let auth = """
        {"openai":{"type":"oauth","access":"nope","refresh":"nope"},
         "opencode-go":{"type":"api","key":" sk-go \\n"}}
        """
        XCTAssertEqual(OpenCodeAuthFile.goAPIKey(in: Data(auth.utf8)), "sk-go")
    }

    func test_goAPIKey_rejectsMissingOrUnusableEntries() {
        for auth in ["", "[]", "{}", #"{"opencode":{"type":"api","key":"sk-zen"}}"#,
                     #"{"opencode-go":{"type":"oauth","access":"x"}}"#,
                     #"{"opencode-go":{"type":"api","key":"  "}}"#] {
            XCTAssertNil(OpenCodeAuthFile.goAPIKey(in: Data(auth.utf8)), auth)
        }
    }

    // MARK: - Mapping

    func test_summarize_mapsTheThreeWindows() throws {
        let response = try decode("""
        {"usage":{
          "rolling":{"status":"ok","percent":12.6,"resetsAt":"2026-11-02T23:10:50.092Z"},
          "weekly":{"status":"ok","percent":40,"resetsAt":"2026-11-09T00:00:00.000Z"},
          "monthly":{"status":"ok","percent":7,"resetsAt":"2026-12-02T17:10:36.000Z"}}}
        """)
        let usage = OpenCodeUsageMapper.summarize(response, name: "opencode", now: now)

        XCTAssertEqual(usage.provider, .opencode)
        XCTAssertEqual(usage.status, "ok")
        XCTAssertEqual(usage.plan, "GO")
        XCTAssertEqual(usage.metrics.map(\.label), ["SESSION", "WEEKLY", "MONTH"])
        XCTAssertEqual(usage.metrics.map(\.usedPct), [13, 40, 7])
        XCTAssertFalse(usage.metrics[0].resets.isEmpty, "fractional-second reset times must parse")

        XCTAssertEqual(usage.sessionPct, 13)
        XCTAssertEqual(usage.sessionResetsAt, "2026-11-02T23:10:50Z")
        XCTAssertEqual(usage.weeklyPct, 40)
        XCTAssertEqual(usage.weeklyResetsAt, "2026-11-09T00:00:00Z")
        XCTAssertEqual(usage.modelPct, 7)
        XCTAssertEqual(usage.modelResetsAt, "2026-12-02T17:10:36Z")
        XCTAssertEqual(usage.modelLabel, "MONTH")
    }

    func test_summarize_rateLimitedWindowIsAFullBarNotAnError() throws {
        let response = try decode("""
        {"usage":{
          "rolling":{"status":"rate-limited","percent":98,"resetsAt":"2026-11-02T23:10:50.092Z"},
          "weekly":{"status":"ok","percent":40,"resetsAt":"2026-11-09T00:00:00.000Z"}}}
        """)
        let usage = OpenCodeUsageMapper.summarize(response, name: "opencode", now: now)

        XCTAssertEqual(usage.status, "ok")
        XCTAssertEqual(usage.metrics.map(\.usedPct), [100, 40])
    }

    func test_summarize_clampsOutOfRangePercents() throws {
        let response = try decode(#"{"usage":{"rolling":{"percent":1e20},"weekly":{"percent":-1e20},"monthly":{}}}"#)
        let usage = OpenCodeUsageMapper.summarize(response, name: "opencode", now: now)
        XCTAssertEqual(usage.metrics.map(\.usedPct), [100, 0, 0], "must clamp before Int() traps")
    }

    // MARK: - Fetcher

    private func tempDir(auth: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        if let auth {
            try auth.write(to: dir.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
        }
        return dir
    }

    private func fetcher(status: Int, body: String) -> OpenCodeUsageFetcher {
        OpenCodeStubProtocol.status = status
        OpenCodeStubProtocol.body = Data(body.utf8)
        OpenCodeStubProtocol.lastRequest = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OpenCodeStubProtocol.self]
        return OpenCodeUsageFetcher(session: URLSession(configuration: config))
    }

    private func account(_ dir: URL) -> UsageAccountConfig {
        UsageAccountConfig(provider: .opencode, name: "opencode", configDir: dir.path)
    }

    private let goAuth = #"{"opencode-go":{"type":"api","key":"sk-go"}}"#

    func test_fetch_sendsTheGoKeyAsBearer() async throws {
        let dir = try tempDir(auth: goAuth)
        let usage = try await fetcher(status: 200, body: #"{"usage":{"rolling":{"status":"ok","percent":5}}}"#)
            .fetch(account: account(dir))

        XCTAssertEqual(usage.metrics.map(\.usedPct), [5])
        XCTAssertEqual(OpenCodeStubProtocol.lastRequest?.url, OpenCodeUsageFetcher.usageURL)
        XCTAssertEqual(OpenCodeStubProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(OpenCodeStubProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-go")
    }

    func test_fetch_missingKeyMakesNoRequest() async throws {
        let dir = try tempDir(auth: "{}")
        let sut = fetcher(status: 200, body: "{}")
        await assertFetchError(sut, dir, contains: "/connect")
        XCTAssertNil(OpenCodeStubProtocol.lastRequest)
    }

    func test_fetch_reportsActionableErrors() async throws {
        let dir = try tempDir(auth: goAuth)
        await assertFetchError(fetcher(status: 401, body: "{}"), dir, contains: "Personal API keys")
        await assertFetchError(fetcher(status: 403, body: "{}"), dir, contains: "subscription")
        await assertFetchError(fetcher(status: 500, body: "secret-body"), dir, contains: "HTTP 500")
        await assertFetchError(fetcher(status: 200, body: "<html>"), dir, contains: "unexpected")
    }

    private func assertFetchError(_ sut: OpenCodeUsageFetcher, _ dir: URL, contains text: String,
                                  line: UInt = #line) async {
        do {
            _ = try await sut.fetch(account: account(dir))
            XCTFail("expected an error", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, line: line)
        }
    }

    // MARK: - Live smoke test (opt-in)

    /// Reads OpenCode's real `auth.json` and hits the usage endpoint. Run with
    /// `TEST_RUNNER_OPENCODE_USAGE_INTEGRATION=1`.
    func test_liveFetch() async throws {
        guard ProcessInfo.processInfo.environment["OPENCODE_USAGE_INTEGRATION"] == "1" else {
            throw XCTSkip("set TEST_RUNNER_OPENCODE_USAGE_INTEGRATION=1 to run")
        }
        let dir = try XCTUnwrap(ConfigDirectoryDiscovery.scanOpenCode().first)
        let usage = try await OpenCodeUsageFetcher().fetch(account: account(dir))
        XCTAssertEqual(usage.status, "ok")
        XCTAssertEqual(usage.metrics.count, 3)
        print("LIVE \(usage.provider.rawValue): \(usage.metrics.map { "\($0.label)=\($0.usedPct)% \($0.resets)" })")
    }
}

private final class OpenCodeStubProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lastRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
