import XCTest
@testable import ClaudeMonitor

final class ConfigDirectoryDiscoveryTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("claude-monitor-discovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func makeDir(_ name: String, withSettings: Bool) throws -> URL {
        let url = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if withSettings {
            try "{}".write(to: url.appendingPathComponent("settings.json"),
                           atomically: true, encoding: .utf8)
        }
        return url
    }

    func test_findsClaudeAndClaudewhoDirectories() throws {
        _ = try makeDir(".claude", withSettings: true)
        _ = try makeDir(".claudewho-work", withSettings: true)
        _ = try makeDir(".claudewho-personal", withSettings: true)
        _ = try makeDir(".unrelated", withSettings: true)        // not matched
        _ = try makeDir(".claudewho-broken", withSettings: false) // no settings -> skipped

        let found = ConfigDirectoryDiscovery.scan(home: home).map(\.lastPathComponent).sorted()
        XCTAssertEqual(found, [".claude", ".claudewho-personal", ".claudewho-work"])
    }

    func test_returnsEmptyWhenNoCandidates() throws {
        let found = ConfigDirectoryDiscovery.scan(home: home)
        XCTAssertEqual(found, [])
    }

    func test_scanPiFindsAgentDirectoryWithConfig() throws {
        let agent = home.appendingPathComponent(".pi/agent")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanPi(home: home), [],
                       "an empty agent dir is not a pi install")

        try "{}".write(to: agent.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanPi(home: home).map(\.lastPathComponent), ["agent"])
        XCTAssertFalse(ConfigDirectoryDiscovery.scan(home: home).contains { $0.path.contains(".pi") })
    }

    func test_scanPiReturnsEmptyWithoutPi() {
        XCTAssertEqual(ConfigDirectoryDiscovery.scanPi(home: home), [])
    }

    func test_scanKimiAndZCodeFindUsageOnlyHomes() throws {
        let kimi = home.appendingPathComponent(".kimi-code")
        let zcode = home.appendingPathComponent(".zcode/v2")
        try FileManager.default.createDirectory(at: kimi, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: zcode, withIntermediateDirectories: true)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanKimi(home: home), [], "no config or credentials yet")
        XCTAssertEqual(ConfigDirectoryDiscovery.scanZCode(home: home), [], "no credential store yet")

        try FileManager.default.createDirectory(at: kimi.appendingPathComponent("credentials"),
                                                withIntermediateDirectories: true)
        try "{}".write(to: zcode.appendingPathComponent("credentials.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanKimi(home: home).map(\.lastPathComponent), [".kimi-code"])
        XCTAssertEqual(ConfigDirectoryDiscovery.scanZCode(home: home).map(\.lastPathComponent), [".zcode"])
        XCTAssertEqual(ConfigDirectoryDiscovery.scan(home: home), [], "Claude consumers never see them")
        XCTAssertEqual(ConfigDirectoryDiscovery.scanCodex(home: home), [])

        let accounts = UsageAccountConfig.discover(home: home)
        XCTAssertEqual(accounts.map(\.provider), [.kimi, .zcode])
        XCTAssertEqual(accounts.map(\.name), ["kimi", "zcode"])
    }

    func test_scanOpenCodeRequiresAGoKey() throws {
        let dir = home.appendingPathComponent(".local/share/opencode")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let auth = dir.appendingPathComponent("auth.json")
        XCTAssertEqual(ConfigDirectoryDiscovery.scanOpenCode(home: home), [], "no auth file yet")

        try #"{"openai":{"type":"oauth","access":"x"}}"#.write(to: auth, atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanOpenCode(home: home), [], "OpenCode without Go")

        try #"{"opencode-go":{"type":"api","key":"sk-go"}}"#.write(to: auth, atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanOpenCode(home: home).map(\.lastPathComponent), ["opencode"])
        XCTAssertEqual(ConfigDirectoryDiscovery.scan(home: home), [], "Claude consumers never see it")

        let accounts = UsageAccountConfig.discover(home: home)
        XCTAssertEqual(accounts.map(\.provider), [.opencode])
        XCTAssertEqual(accounts.map(\.name), ["opencode"])
    }

    func test_scanAntigravityFindsTheCLIStateDirOnly() throws {
        let gemini = home.appendingPathComponent(".gemini")
        let ide = gemini.appendingPathComponent("antigravity")
        try FileManager.default.createDirectory(at: ide, withIntermediateDirectories: true)
        try "id".write(to: ide.appendingPathComponent("installation_id"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanAntigravity(home: home), [], "the IDE's dir is not the CLI's")

        let cli = gemini.appendingPathComponent("antigravity-cli")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanAntigravity(home: home), [], "empty dir, agy never ran")

        try "id".write(to: cli.appendingPathComponent("installation_id"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ConfigDirectoryDiscovery.scanAntigravity(home: home).map(\.lastPathComponent), ["antigravity-cli"])
        XCTAssertEqual(ConfigDirectoryDiscovery.scan(home: home), [], "Claude consumers never see it")

        let accounts = UsageAccountConfig.discover(home: home)
        XCTAssertEqual(accounts.map(\.provider), [.antigravity])
        XCTAssertEqual(accounts.map(\.name), ["antigravity"])
    }
}
