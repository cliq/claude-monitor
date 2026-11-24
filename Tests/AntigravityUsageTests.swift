import XCTest
@testable import ClaudeMonitor

final class AntigravityUsageTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-24T22:00:00Z")!

    private func decode(_ json: String) throws -> AntigravityQuotaSummary {
        try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(json.utf8))
    }

    /// Shape observed from `retrieveUserQuotaSummary` on a Google AI Pro login.
    private let observedSummary = """
    {"groups":[{"buckets":[
       {"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining","window":"weekly",
        "resetTime":"2026-12-01T22:21:35Z","remainingFraction":0.62},
       {"bucketId":"3p-5h","displayName":"Five Hour Limit Remaining","window":"5h",
        "resetTime":"2026-11-25T03:21:35Z","remainingFraction":0.875}],
      "displayName":"Claude and GPT models",
      "description":"Models within this group: Claude Opus, Claude Sonnet, GPT-OSS"}],
     "description":"Within each group, models share a weekly limit and a 5-hour limit."}
    """

    // MARK: - Keychain payload

    private func goKeyring(_ json: String) -> String {
        "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
    }

    func test_parse_readsTheGoKeyringPayload() throws {
        let raw = goKeyring("""
        {"token":{"access_token":"ya29.a","token_type":"Bearer","refresh_token":"1//r",
                  "expiry":"2026-11-25T00:07:00.003449+01:00","expires_in":3599},
         "auth_method":"consumer","id_token_email":"someone@example.com","writer_id":"w"}
        """)
        let credential = try XCTUnwrap(AntigravityKeychain.parse(raw + "\n"))
        XCTAssertEqual(credential.accessToken, "ya29.a")
        XCTAssertEqual(credential.refreshToken, "1//r")
        XCTAssertEqual(credential.expiry, ISO8601DateFormatter().date(from: "2026-11-24T23:07:00Z"))
    }

    func test_parse_acceptsRawJSONAndRejectsJunk() {
        XCTAssertEqual(AntigravityKeychain.parse(#"{"token":{"refresh_token":"r"}}"#)?.refreshToken, "r")
        for raw in ["", "go-keyring-base64:!!!", goKeyring("{}"), goKeyring(#"{"token":{"access_token":"a"}}"#),
                    goKeyring(#"{"token":{"refresh_token":""}}"#)] {
            XCTAssertNil(AntigravityKeychain.parse(raw), raw)
        }
    }

    func test_parseGoTime_handlesAnyFractionAndOffset() {
        let expected = ISO8601DateFormatter().date(from: "2026-11-24T23:07:00Z")
        for text in ["2026-11-25T00:07:00+01:00", "2026-11-25T00:07:00.003449+01:00",
                     "2026-11-25T00:07:00.123456789+01:00", "2026-11-24T23:07:00.5Z"] {
            XCTAssertEqual(AntigravityKeychain.parseGoTime(text), expected, text)
        }
        XCTAssertNil(AntigravityKeychain.parseGoTime("yesterday"))
    }

    // MARK: - Mapping

    func test_summarize_mapsTheObservedGroup() throws {
        let usage = AntigravityUsageMapper.summarize(try decode(observedSummary), name: "antigravity", now: now)

        XCTAssertEqual(usage.provider, .antigravity)
        XCTAssertEqual(usage.status, "ok")
        XCTAssertEqual(usage.metrics.map(\.label), ["SESSION", "WEEKLY"], "session first, as the other providers")
        XCTAssertEqual(usage.metrics.map(\.id), ["3p-5h", "3p-weekly"])
        XCTAssertEqual(usage.metrics.map(\.usedPct), [13, 38])
        XCTAssertEqual(usage.note, "Claude and GPT models", "named once, not under every bar")
        XCTAssertEqual(usage.metrics.map(\.detail), [nil, nil])
        XCTAssertTrue(usage.metrics.allSatisfy { $0.group == nil }, "the primary group is always shown")
        XCTAssertFalse(usage.metrics[0].resets.isEmpty)

        XCTAssertEqual(usage.sessionPct, 13)
        XCTAssertEqual(usage.sessionResetsAt, "2026-11-25T03:21:35Z")
        XCTAssertEqual(usage.weeklyPct, 38)
        XCTAssertEqual(usage.weeklyResetsAt, "2026-12-01T22:21:35Z")
        XCTAssertEqual(usage.modelPct, -1)
    }

    func test_summarize_untouchedWindowHasNoReset() throws {
        let summary = try decode("""
        {"groups":[{"displayName":"Claude and GPT models","buckets":[
          {"bucketId":"3p-5h","window":"5h","resetTime":"2026-11-25T03:00:00Z","remainingFraction":1}]}]}
        """)
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)
        XCTAssertEqual(usage.metrics.map(\.usedPct), [0])
        XCTAssertEqual(usage.metrics.map(\.resets), [""], "now + 5h slides on every poll")
        XCTAssertNil(usage.metrics[0].resetsAt)
        XCTAssertNil(usage.sessionResetsAt)
    }

    func test_summarize_exhaustedBucketIsAFullBar() throws {
        let summary = try decode("""
        {"groups":[{"displayName":"Claude and GPT models","buckets":[
          {"bucketId":"3p-5h","window":"5h","resetTime":"2026-11-25T03:21:35Z","remainingFraction":0}]}]}
        """)
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)
        XCTAssertEqual(usage.metrics.map(\.usedPct), [100])
        XCTAssertEqual(usage.sessionPct, 100)
        XCTAssertEqual(usage.status, "ok")
    }

    func test_summarize_extraGroupsArePrefixedAndOptional() throws {
        let summary = try decode("""
        {"groups":[
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","window":"5h","remainingFraction":1},
            {"bucketId":"3p-weekly","window":"weekly","remainingFraction":1}]},
          {"displayName":"Gemini models","buckets":[
            {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.5},
            {"bucketId":"gemini-daily","window":"daily","remainingFraction":0.25}]}]}
        """)
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)

        XCTAssertEqual(usage.metrics.map(\.label), ["CLAUDE/GPT 5H", "CLAUDE/GPT WEEKLY", "GEMINI 5H", "GEMINI DAILY"])
        XCTAssertEqual(usage.metrics.map(\.group), [nil, nil, "Gemini models", "Gemini models"])
        XCTAssertNil(usage.note, "the labels already name each group")
        XCTAssertEqual(UsageMetricGroup.groups(in: usage.metrics).map(\.label), ["Gemini models"])
        XCTAssertEqual(usage.sessionPct, 0, "flat slots carry the first group only")
        XCTAssertEqual(usage.weeklyPct, 0)

        let hidden = usage.hidingMetricGroups(["Gemini models"])
        XCTAssertEqual(hidden.metrics.map(\.label), ["CLAUDE/GPT 5H", "CLAUDE/GPT WEEKLY"])
    }

    // MARK: - AICode gRPC response

    /// Shaped like the live `FetchQuotaStatus` response for an AICode-routed
    /// Google AI Pro account: per-model buckets (field 1, ignored), then the
    /// quota summary with the Gemini group first.
    private func aiCodeResponse(exhaustedClaude5h: Bool = false, disabledBucket: Bool = false) -> Data {
        let reset5h = 1_795_576_754, resetWeek = 1_796_163_554
        var claude5h = PB().string(1, "3p-5h").string(2, "Five Hour Limit Remaining").string(4, "5h")
        if !exhaustedClaude5h { claude5h = claude5h.float(5, 1) } // proto3 omits 0
        claude5h = claude5h.message(7, PB().varint(1, UInt64(reset5h)))
        var gemini = PB().string(1, "Gemini Models").string(2, "Models within this group: Gemini Flash, Gemini Pro")
            .message(3, PB().string(1, "gemini-weekly").string(2, "Weekly Limit Remaining")
                .string(3, "You have used some of your weekly limit").string(4, "weekly")
                .float(5, 0.9608567).message(7, PB().varint(1, UInt64(resetWeek)).varint(2, 5)))
            .message(3, PB().string(1, "gemini-5h").string(4, "5h").float(5, 0.8621467)
                .message(7, PB().varint(1, UInt64(reset5h))))
        if disabledBucket {
            gemini = gemini.message(3, PB().string(1, "gemini-off").string(4, "5h").float(5, 0.1).varint(6, 1))
        }
        let summary = PB().string(1, "Within each group, models share a weekly limit and a 5-hour limit.")
            .message(2, gemini)
            .message(2, PB().string(1, "Claude and GPT models")
                .message(3, PB().string(1, "3p-weekly").string(4, "weekly").float(5, 1)
                    .message(7, PB().varint(1, UInt64(resetWeek))))
                .message(3, claude5h))
        let response = PB()
            .message(1, PB().float(1, 1).message(2, PB().varint(1, UInt64(reset5h)))
                .message(4, PB().string(1, "claude-opus-5-5").string(2, "Claude Opus 5.5")))
            .message(2, summary)
        return response.grpcFrame
    }

    func test_aiCodeDecode_readsTheQuotaSummary() throws {
        let summary = try XCTUnwrap(AntigravityAICodeQuota.decode(grpcBody: aiCodeResponse()))
        XCTAssertEqual(summary.groups?.map(\.displayName), ["Gemini Models", "Claude and GPT models"])
        let gemini = try XCTUnwrap(summary.groups?.first?.buckets)
        XCTAssertEqual(gemini.map(\.bucketId), ["gemini-weekly", "gemini-5h"])
        XCTAssertEqual(gemini.map(\.window), ["weekly", "5h"])
        XCTAssertEqual(gemini[0].remainingFraction ?? -1, 0.9608567, accuracy: 0.000001)
        XCTAssertEqual(gemini[0].resetTime, "2026-12-01T22:19:14Z")
    }

    func test_aiCodeDecode_absentFractionIsExhaustedAndDisabledBucketsDrop() throws {
        let summary = try XCTUnwrap(AntigravityAICodeQuota.decode(
            grpcBody: aiCodeResponse(exhaustedClaude5h: true, disabledBucket: true)))
        XCTAssertEqual(summary.groups?[0].buckets?.map(\.bucketId), ["gemini-weekly", "gemini-5h"])
        XCTAssertEqual(summary.groups?[1].buckets?.last?.remainingFraction, 0)
    }

    func test_aiCodeDecode_rejectsBadFrames() {
        XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: Data()), "trailers-only gRPC error")
        XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: Data([1, 0, 0, 0, 0])), "compressed")
        XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: Data([0, 0, 0, 0, 9, 0x12])), "truncated")
        XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: Data([0, 0, 0, 0, 2, 0x12, 0x7f])), "bad length")
        XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: aiCodeResponse() + Data([0])), "extra bytes")

        let truncated = PB(bytes: [0x12, 0x7f])
        for summary in [truncated, PB().message(2, truncated),
                        PB().message(2, PB().message(3, truncated)),
                        PB().message(2, PB().message(3, PB().message(7, truncated)))] {
            XCTAssertNil(AntigravityAICodeQuota.decode(grpcBody: PB().message(2, summary).grpcFrame))
        }
    }

    func test_protoReader_rejectsInvalidTagsAndOverflowingVarints() {
        let invalidFields: [[UInt8]] = [[0, 0], PB().varint(1 << 29, 0).bytes,
                                        [0x08] + Array(repeating: 0x80, count: 9) + [0x02]]
        for bytes in invalidFields {
            var reader = ProtoReader(bytes[...])
            XCTAssertNil(reader.next())
            XCTAssertFalse(reader.isValid)
        }
    }

    func test_summarize_aiCodeGroupsMatchAntigravitysScreen() throws {
        let summary = try XCTUnwrap(AntigravityAICodeQuota.decode(grpcBody: aiCodeResponse()))
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)
        XCTAssertEqual(usage.metrics.map(\.label), ["GEMINI 5H", "GEMINI WEEKLY", "CLAUDE/GPT 5H", "CLAUDE/GPT WEEKLY"])
        XCTAssertEqual(usage.metrics.map(\.usedPct), [14, 4, 0, 0])
        XCTAssertEqual(usage.metrics.map(\.group), [nil, nil, "Claude and GPT models", "Claude and GPT models"])
        XCTAssertEqual(usage.sessionPct, 14)
        XCTAssertEqual(usage.weeklyPct, 4)
    }

    func test_summarize_skipsBucketsWithoutAFraction() throws {
        let summary = try decode("""
        {"groups":[{"displayName":"Claude and GPT models","buckets":[
          {"bucketId":"amount","window":"5h","remainingAmount":120},
          {"bucketId":"unknown","window":"weekly"},
          {"bucketId":"3p-weekly","window":"weekly","remainingFraction":0.9}]}]}
        """)
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)
        XCTAssertEqual(usage.metrics.map(\.id), ["3p-weekly"])
        XCTAssertEqual(usage.sessionPct, -1, "no session bucket drawn as 0%")
    }

    func test_summarize_usesTheFirstDisplayableGroupAsPrimary() throws {
        let summary = try decode("""
        {"groups":[
          {"displayName":"Amount","buckets":[{"window":"5h","remainingAmount":120}]},
          {"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":0.5}]}]}
        """)
        let usage = AntigravityUsageMapper.summarize(summary, name: "antigravity", now: now)
        XCTAssertEqual(usage.metrics.map(\.label), ["SESSION"])
        XCTAssertNil(usage.metrics.first?.group)
        XCTAssertEqual(usage.note, "Gemini Models")
        XCTAssertEqual(usage.sessionPct, 50)
    }

    func test_summarize_emptyResponseIsAnEmptyOkRow() throws {
        let usage = AntigravityUsageMapper.summarize(try decode("{}"), name: "antigravity", now: now)
        XCTAssertEqual(usage.status, "ok")
        XCTAssertTrue(usage.metrics.isEmpty)
    }

    func test_shortGroupLabel() {
        XCTAssertEqual(AntigravityUsageMapper.shortGroupLabel("Gemini Models", index: 0), "GEMINI")
        XCTAssertEqual(AntigravityUsageMapper.shortGroupLabel("Claude and GPT models", index: 1), "CLAUDE/GPT")
        XCTAssertEqual(AntigravityUsageMapper.shortGroupLabel("Image generation", index: 2), "IMAGE GENERATION")
        XCTAssertEqual(AntigravityUsageMapper.shortGroupLabel("models", index: 2), "GROUP 3")
        XCTAssertEqual(AntigravityUsageMapper.shortGroupLabel("", index: 0), "GROUP 1")
    }

    func test_planLabel() throws {
        func plan(_ json: String) throws -> String? {
            AntigravityUsageMapper.planLabel(
                try JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: Data(json.utf8)))
        }
        XCTAssertEqual(try plan(#"{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#),
                       "GOOGLE AI PRO")
        XCTAssertEqual(try plan(#"{"currentTier":{"id":"free-tier","name":"Antigravity"}}"#), "FREE")
        XCTAssertNil(try plan(#"{"currentTier":{"id":"standard-tier","name":"Antigravity"}}"#))
    }

    // MARK: - Token cache

    private let fresh = AntigravityCredential(accessToken: "cli-token", refreshToken: "r1",
                                              expiry: Date().addingTimeInterval(1800))
    private let stale = AntigravityCredential(accessToken: "cli-token", refreshToken: "r1",
                                              expiry: Date().addingTimeInterval(-60))

    func test_tokenCache_usesTheCLIsTokenWhileFresh() async throws {
        let cache = AntigravityTokenCache()
        let token = try await cache.accessToken(for: fresh) { _ in
            XCTFail("must not refresh")
            return AntigravityAccessToken(value: "x", expiry: Date())
        }
        XCTAssertEqual(token, "cli-token")
    }

    func test_tokenCache_refreshesOnceAndReusesTheResult() async throws {
        let cache = AntigravityTokenCache()
        let calls = Counter()
        let refresh: @Sendable (String) async throws -> AntigravityAccessToken = { refreshToken in
            await calls.increment()
            XCTAssertEqual(refreshToken, "r1")
            return AntigravityAccessToken(value: "mine", expiry: Date().addingTimeInterval(3600))
        }
        let first = try await cache.accessToken(for: stale, refresh: refresh)
        let second = try await cache.accessToken(for: stale, refresh: refresh)
        XCTAssertEqual([first, second], ["mine", "mine"])
        let count = await calls.value
        XCTAssertEqual(count, 1)

        // A new agy login (different refresh token) never reuses the old token.
        var relogin = stale
        relogin.refreshToken = "r2"
        let afterRelogin = try await cache.accessToken(for: relogin, refresh: { _ in
            AntigravityAccessToken(value: "new", expiry: Date().addingTimeInterval(3600))
        })
        XCTAssertEqual(afterRelogin, "new")
    }

    // MARK: - Fetcher (stubbed HTTP)

    private let rightClient = AntigravityOAuthClient(id: "right-client", secret: "right-secret")
    private let wrongClient = AntigravityOAuthClient(id: "wrong-client", secret: "wrong-secret")

    private func fetcher(credential: AntigravityCredential?,
                         routes: [String: (Int, String)],
                         clients: [AntigravityOAuthClient]? = nil) -> AntigravityUsageFetcher {
        AntigravityStubProtocol.routes = routes
        AntigravityStubProtocol.binaryRoutes = [:]
        AntigravityStubProtocol.tokenResponder = nil
        AntigravityStubProtocol.requests = []
        let candidates = clients ?? [rightClient]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AntigravityStubProtocol.self]
        return AntigravityUsageFetcher(session: URLSession(configuration: config),
                                       readCredential: { credential },
                                       tokens: AntigravityTokenCache(),
                                       planCache: UsageSideInfoCache<String?>(),
                                       clients: AntigravityOAuthClients(source: { candidates }))
    }

    private let account = UsageAccountConfig(provider: .antigravity, name: "antigravity",
                                             configDir: "/tmp/.gemini/antigravity-cli")
    private let loadCodeAssist = #"{"currentTier":{"id":"free-tier"},"paidTier":{"name":"Google AI Pro"}}"#

    func test_fetch_usesTheCLIsTokenAndAntigravityUserAgent() async throws {
        let sut = fetcher(credential: fresh, routes: [
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (200, loadCodeAssist),
        ])
        let usage = try await sut.fetch(account: account)

        XCTAssertEqual(usage.plan, "GOOGLE AI PRO")
        XCTAssertEqual(usage.metrics.count, 2)
        let quota = try XCTUnwrap(AntigravityStubProtocol.requests.first { $0.url == AntigravityUsageFetcher.quotaURL })
        XCTAssertEqual(quota.httpMethod, "POST")
        XCTAssertEqual(quota.value(forHTTPHeaderField: "Authorization"), "Bearer cli-token")
        XCTAssertTrue(quota.value(forHTTPHeaderField: "User-Agent")?.contains("antigravity") ?? false,
                      "the server 403s other user agents")
        XCTAssertFalse(AntigravityStubProtocol.requests.contains { $0.url == AntigravityUsageFetcher.tokenURL })
    }

    func test_fetch_refreshesAnExpiredTokenInMemory() async throws {
        let sut = fetcher(credential: stale, routes: [
            "token": (200, #"{"access_token":"refreshed","expires_in":3599,"token_type":"Bearer"}"#),
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (200, loadCodeAssist),
        ])
        _ = try await sut.fetch(account: account)

        let refresh = try XCTUnwrap(AntigravityStubProtocol.requests.first { $0.url == AntigravityUsageFetcher.tokenURL })
        let form = String(decoding: refresh.bodyData, as: UTF8.self)
        XCTAssertTrue(form.contains("grant_type=refresh_token"))
        XCTAssertTrue(form.contains("refresh_token=r1"))
        XCTAssertTrue(form.contains("client_id=right-client"))
        XCTAssertTrue(form.contains("client_secret=right-secret"))
        let quota = try XCTUnwrap(AntigravityStubProtocol.requests.first { $0.url == AntigravityUsageFetcher.quotaURL })
        XCTAssertEqual(quota.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed")
    }

    func test_fetch_refreshTriesEachClientUntilGoogleAcceptsOne() async throws {
        let sut = fetcher(credential: stale, routes: [
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (200, loadCodeAssist),
        ], clients: [wrongClient, rightClient])
        AntigravityStubProtocol.tokenResponder = { form in
            form.contains("client_id=right-client")
                ? (200, #"{"access_token":"refreshed","expires_in":3599}"#)
                : (401, #"{"error":"invalid_client"}"#)
        }
        _ = try await sut.fetch(account: account)

        let refreshes = AntigravityStubProtocol.requests.filter { $0.url == AntigravityUsageFetcher.tokenURL }
        XCTAssertEqual(refreshes.count, 2)
        let quota = try XCTUnwrap(AntigravityStubProtocol.requests.first { $0.url == AntigravityUsageFetcher.quotaURL })
        XCTAssertEqual(quota.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed")
    }

    func test_fetch_refreshStopsAtInvalidGrant() async throws {
        let sut = fetcher(credential: stale, routes: ["token": (400, #"{"error":"invalid_grant"}"#)],
                          clients: [rightClient, wrongClient])
        await assertFetchError(sut, contains: "run agy to sign in again")
        XCTAssertEqual(AntigravityStubProtocol.requests.filter { $0.url == AntigravityUsageFetcher.tokenURL }.count, 1,
                       "a mismatched client answers invalid_client/unauthorized_client, never invalid_grant")
    }

    func test_oauthClients_putTheWorkingClientFirst() async throws {
        let clients = AntigravityOAuthClients(source: { [self] in [wrongClient, rightClient] })
        let initial = try await clients.candidates()
        XCTAssertEqual(initial, [wrongClient, rightClient])
        await clients.markWorking(rightClient)
        let reordered = try await clients.candidates()
        XCTAssertEqual(reordered, [rightClient, wrongClient])
    }

    func test_oauthClients_scanFindsIdsAndSecretsInABinary() {
        // Built at runtime so the fixture never reads like a real credential.
        let hash = String(repeating: "a1", count: 16)
        let domain = ".apps.googleusercontent.com"
        let secret = "GOCSPX" + "-" + String(repeating: "Ab_-", count: 7)
        let other = "GOCSPX" + "-" + String(repeating: "zZ90", count: 7)
        let binary = "\u{0}junk123456789012-\(hash)\(domain)GOCSPX-short!\(secret)Trailing"
            + "\(secret)abc7771234567890123-\(hash.uppercased())\(domain)"
            + "go9991234567890123-\(String(repeating: "b2", count: 16))\(domain)\(other)"
        let found = AntigravityOAuthClients.scan(Data(binary.utf8))

        XCTAssertEqual(found.secrets, [secret, other], "28 characters each, duplicates dropped")
        XCTAssertEqual(found.ids, [
            "123456789012-\(hash)\(domain)",
            "1234567890123-\(String(repeating: "b2", count: 16))\(domain)",
            "234567890123-\(String(repeating: "b2", count: 16))\(domain)",
        ], "an upper-case hash isn't an id; a long digit run yields 13- and 12-digit tails")
        XCTAssertEqual(AntigravityOAuthClients.pairs(in: Data(binary.utf8)).count, 6)
    }

    func test_fetch_refreshesARejectedCLITokenOnTheNextPoll() async throws {
        let sut = fetcher(credential: fresh, routes: [
            "token": (200, #"{"access_token":"refreshed","expires_in":3599}"#),
            "retrieveUserQuotaSummary": (401, "{}"),
        ])
        await assertFetchError(sut, contains: "run agy to sign in again")
        AntigravityStubProtocol.routes["retrieveUserQuotaSummary"] = (200, observedSummary)

        _ = try await sut.fetch(account: account)
        let quota = AntigravityStubProtocol.requests.last { $0.url == AntigravityUsageFetcher.quotaURL }
        XCTAssertEqual(quota?.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed")
    }

    func test_fetch_prefersAICodeOverGRPC() async throws {
        let sut = fetcher(credential: fresh, routes: [
            "FetchQuotaStatus": (200, ""),
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (200, loadCodeAssist),
        ])
        AntigravityStubProtocol.binaryRoutes = ["FetchQuotaStatus": aiCodeResponse()]
        let usage = try await sut.fetch(account: account)

        XCTAssertEqual(usage.metrics.map(\.label), ["GEMINI 5H", "GEMINI WEEKLY", "CLAUDE/GPT 5H", "CLAUDE/GPT WEEKLY"])
        let grpc = try XCTUnwrap(AntigravityStubProtocol.requests.first { $0.url == AntigravityUsageFetcher.aiCodeQuotaURL })
        XCTAssertEqual(grpc.value(forHTTPHeaderField: "Content-Type"), "application/grpc")
        XCTAssertEqual(grpc.value(forHTTPHeaderField: "Authorization"), "Bearer cli-token")
        XCTAssertEqual(grpc.bodyData, Data([0, 0, 0, 0, 0]))
        XCTAssertFalse(AntigravityStubProtocol.requests.contains { $0.url == AntigravityUsageFetcher.quotaURL },
                       "no Code Assist call when AICode answered")
    }

    func test_fetch_fallsBackToCodeAssistWhenAICodeIsEmpty() async throws {
        let sut = fetcher(credential: fresh, routes: [
            "FetchQuotaStatus": (200, ""), // a gRPC error arrives as an empty body
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (200, loadCodeAssist),
        ])
        let usage = try await sut.fetch(account: account)
        XCTAssertEqual(usage.metrics.map(\.label), ["SESSION", "WEEKLY"])
        XCTAssertEqual(usage.note, "Claude and GPT models")
    }

    func test_fetch_planFailureDoesNotFailTheRow() async throws {
        let sut = fetcher(credential: fresh, routes: [
            "retrieveUserQuotaSummary": (200, observedSummary),
            "loadCodeAssist": (500, "{}"),
        ])
        let usage = try await sut.fetch(account: account)
        XCTAssertEqual(usage.status, "ok")
        XCTAssertEqual(usage.plan, "")
    }

    func test_fetch_reportsActionableErrors() async throws {
        await assertFetchError(fetcher(credential: nil, routes: [:]), contains: "run agy to sign in")
        XCTAssertTrue(AntigravityStubProtocol.requests.isEmpty, "no login, no request")

        await assertFetchError(fetcher(credential: stale, routes: ["token": (400, #"{"error":"invalid_grant"}"#)]),
                               contains: "run agy to sign in again")
        await assertFetchError(fetcher(credential: stale, routes: ["token": (401, #"{"error":"invalid_client"}"#)]),
                               contains: "update Claude Monitor")
        await assertFetchError(fetcher(credential: stale, routes: ["token": (500, "secret-body")]),
                               contains: "refresh HTTP 500")
        await assertFetchError(fetcher(credential: fresh, routes: ["retrieveUserQuotaSummary": (401, "{}")]),
                               contains: "run agy to sign in again")
        await assertFetchError(fetcher(credential: fresh, routes: ["retrieveUserQuotaSummary": (500, "secret-body")]),
                               contains: "HTTP 500")
        await assertFetchError(fetcher(credential: fresh, routes: ["retrieveUserQuotaSummary": (200, "<html>")]),
                               contains: "unexpected")
    }

    private func assertFetchError(_ sut: AntigravityUsageFetcher, contains text: String,
                                  line: UInt = #line) async {
        do {
            _ = try await sut.fetch(account: account)
            XCTFail("expected an error", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, line: line)
            XCTAssertFalse(error.localizedDescription.contains("secret-body"), line: line)
        }
    }

    // MARK: - Live smoke test (opt-in)

    /// Reads agy's real Keychain login and hits the quota endpoint (refreshing
    /// in memory if agy's token has expired). Run with
    /// `TEST_RUNNER_ANTIGRAVITY_USAGE_INTEGRATION=1`.
    func test_liveFetch() async throws {
        guard ProcessInfo.processInfo.environment["ANTIGRAVITY_USAGE_INTEGRATION"] == "1" else {
            throw XCTSkip("set TEST_RUNNER_ANTIGRAVITY_USAGE_INTEGRATION=1 to run")
        }
        let dir = try XCTUnwrap(ConfigDirectoryDiscovery.scanAntigravity().first)
        let fetcher = AntigravityUsageFetcher(tokens: AntigravityTokenCache(), planCache: UsageSideInfoCache<String?>())
        let usage = try await fetcher.fetch(account: UsageAccountConfig(provider: .antigravity, name: "antigravity",
                                                                         configDir: dir.path))
        XCTAssertEqual(usage.status, "ok")
        XCTAssertFalse(usage.metrics.isEmpty)
        print("LIVE \(usage.provider.rawValue) [\(usage.plan)]: \(usage.metrics.map { "\($0.label)=\($0.usedPct)% \($0.resets)" })")

        // Same login with agy's access token treated as expired: exercises the
        // real in-memory refresh (the Keychain item is never written).
        let expired = AntigravityUsageFetcher(
            readCredential: {
                var credential = try AntigravityKeychain.read()
                credential?.expiry = Date(timeIntervalSince1970: 0)
                return credential
            },
            tokens: AntigravityTokenCache(), planCache: UsageSideInfoCache<String?>())
        let refreshed = try await expired.fetch(account: UsageAccountConfig(provider: .antigravity, name: "antigravity",
                                                                            configDir: dir.path))
        XCTAssertEqual(refreshed.metrics.map(\.id), usage.metrics.map(\.id))
    }
}

/// Tiny protobuf encoder for building AICode fixtures.
private struct PB {
    var bytes: [UInt8] = []

    func varint(_ field: Int, _ value: UInt64) -> PB {
        var out = self
        out.appendVarint(UInt64(field << 3))
        out.appendVarint(value)
        return out
    }

    func float(_ field: Int, _ value: Float) -> PB {
        var out = self
        out.appendVarint(UInt64(field << 3 | 5))
        withUnsafeBytes(of: value.bitPattern.littleEndian) { out.bytes.append(contentsOf: $0) }
        return out
    }

    func string(_ field: Int, _ value: String) -> PB { raw(field, Array(value.utf8)) }
    func message(_ field: Int, _ value: PB) -> PB { raw(field, value.bytes) }

    var grpcFrame: Data {
        let length = UInt32(bytes.count).bigEndian
        return Data([0]) + withUnsafeBytes(of: length) { Data($0) } + Data(bytes)
    }

    private func raw(_ field: Int, _ payload: [UInt8]) -> PB {
        var out = self
        out.appendVarint(UInt64(field << 3 | 2))
        out.appendVarint(UInt64(payload.count))
        out.bytes += payload
        return out
    }

    private mutating func appendVarint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }
}

private actor Counter {
    var value = 0
    func increment() { value += 1 }
}

private extension URLRequest {
    /// URLProtocol sees bodies as a stream.
    var bodyData: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private final class AntigravityStubProtocol: URLProtocol {
    /// Keyed by the last path component's method (`retrieveUserQuotaSummary`,
    /// `loadCodeAssist`) or `token`.
    nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
    /// Overrides a route's body with raw bytes (gRPC responses).
    nonisolated(unsafe) static var binaryRoutes: [String: Data] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []
    /// Answers `token` requests from their form body, overriding `routes["token"]`.
    nonisolated(unsafe) static var tokenResponder: ((String) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var captured = request
        captured.httpBody = request.bodyData
        Self.requests.append(captured)
        let key = request.url?.lastPathComponent.split(separator: ":").last.map(String.init) ?? ""
        let (status, body) = key == "token"
            ? (Self.tokenResponder?(String(decoding: captured.httpBody ?? Data(), as: UTF8.self))
                ?? Self.routes[key] ?? (404, "{}"))
            : (Self.routes[key] ?? (404, "{}"))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.binaryRoutes[key] ?? Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
