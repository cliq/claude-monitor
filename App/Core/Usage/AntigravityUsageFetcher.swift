import Foundation

/// Fetches the Antigravity CLI (`agy`) quota for the Google login the CLI keeps
/// in the Keychain (service `gemini`, account `antigravity`, written by
/// go-keyring through `/usr/bin/security`, so reading it never prompts).
///
/// The access token lives an hour and only a running `agy` renews it, so the
/// monitor refreshes it itself — in memory only. Google doesn't rotate refresh
/// tokens, so this never invalidates the CLI's login, and the Keychain item is
/// never written (its payload carries a `writer_id` the CLI coordinates on).
///
/// Quota comes from the CLI's own private, undocumented APIs. Accounts Google
/// routes to its AICode backend (the CLI logs "CCPA routed this account to
/// AICode") report every model group — Gemini as well as Claude/GPT — only
/// through AICode's gRPC `FetchQuotaStatus`; Code Assist's
/// `retrieveUserQuotaSummary` (`cloudcode-pa`, `v1internal`) only knows the
/// Claude/GPT group for them. So AICode is asked first, Code Assist is the
/// fallback. Both only answer clients whose User-Agent mentions "antigravity"
/// (403 "no valid license" otherwise).
struct AntigravityUsageFetcher: UsageFetching {
    var session: URLSession = .shared
    var readCredential: @Sendable () throws -> AntigravityCredential? = { try AntigravityKeychain.read() }
    var tokens = AntigravityUsageFetcher.sharedTokens
    var planCache = AntigravityUsageFetcher.sharedPlanCache
    var clients = AntigravityUsageFetcher.sharedClients

    static let quotaURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    /// gRPC method path: the proto package is `v1main`, but the service is
    /// served under its API version (`v1main` answers "Method not found").
    static let aiCodeQuotaURL = URL(string: "https://aicode.googleapis.com/google.gca.aicode.v1alpha.PredictionService/FetchQuotaStatus")!
    static let loadCodeAssistURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    static let sharedTokens = AntigravityTokenCache()
    static let sharedPlanCache = UsageSideInfoCache<String?>()
    static let sharedClients = AntigravityOAuthClients()

    static var userAgent: String { "\(UsageHTTP.userAgent) antigravity" }

    func fetch(account: UsageAccountConfig) async throws -> AccountUsage {
        guard let credential = try readCredential() else {
            throw AntigravityUsageError("not signed in — run agy to sign in")
        }
        let accessToken = try await tokens.accessToken(for: credential) { refreshToken in
            try await refresh(refreshToken)
        }

        let summary: AntigravityQuotaSummary
        if let aiCode = await fetchAICodeSummary(token: accessToken) {
            summary = aiCode
        } else {
            summary = try await fetchCodeAssistSummary(token: accessToken, cliToken: credential.accessToken)
        }

        let plan = await planCache.value(for: account.configDir, ttl: 3600) {
            try await loadPlan(token: accessToken)
        } ?? nil
        var usage = AntigravityUsageMapper.summarize(summary, name: account.name)
        if let plan { usage.plan = plan }
        return usage
    }

    /// AICode's `FetchQuotaStatus` (empty request) over gRPC. URLSession speaks
    /// HTTP/2 but doesn't expose trailers, so a gRPC error (wrong backend,
    /// rejected token — Google sends those trailers-only) just arrives as an
    /// empty body. Any failure returns nil and the caller falls back to Code
    /// Assist, whose HTTP status carries the actionable error.
    private func fetchAICodeSummary(token: String) async -> AntigravityQuotaSummary? {
        var req = URLRequest(url: Self.aiCodeQuotaURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.httpBody = Data([0, 0, 0, 0, 0]) // uncompressed frame, empty message
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
        req.setValue("trailers", forHTTPHeaderField: "TE")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (body, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let summary = AntigravityAICodeQuota.decode(grpcBody: body),
              summary.groups?.contains(where: { $0.buckets?.isEmpty == false }) == true else { return nil }
        return summary
    }

    private func fetchCodeAssistSummary(token: String, cliToken: String) async throws -> AntigravityQuotaSummary {
        let (body, status) = try await post(Self.quotaURL, json: [:], token: token, timeout: 15)
        switch status {
        case 200:
            break
        case 401:
            await tokens.invalidate(token, cliToken: cliToken)
            throw AntigravityUsageError("Antigravity rejected the login — run agy to sign in again")
        case 403:
            throw AntigravityUsageError("no Antigravity quota for this Google account (HTTP 403)")
        default:
            throw AntigravityUsageError("Antigravity quota HTTP \(status)")
        }
        guard let summary = try? JSONDecoder().decode(AntigravityQuotaSummary.self, from: body) else {
            throw AntigravityUsageError("unexpected Antigravity quota response")
        }
        return summary
    }

    /// The subscription badge from `loadCodeAssist`. Best-effort: a failure
    /// leaves the badge empty, never turns the row red.
    private func loadPlan(token: String) async throws -> String? {
        let (body, status) = try await post(Self.loadCodeAssistURL,
                                            json: ["metadata": ["ideType": "ANTIGRAVITY", "pluginType": "GEMINI"]],
                                            token: token, timeout: 10)
        guard status == 200 else { throw AntigravityUsageError("loadCodeAssist HTTP \(status)") }
        let response = try JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: body)
        return AntigravityUsageMapper.planLabel(response)
    }

    /// Refreshes with Antigravity's installed-app OAuth client, read from the
    /// `agy` binary (see `AntigravityOAuthClients`). The binary embeds several
    /// Google clients; Google answers `invalid_client`/`unauthorized_client`
    /// to every pairing but the one the refresh token was issued to, so those
    /// move on to the next candidate and the one that works is remembered.
    private func refresh(_ refreshToken: String) async throws -> AntigravityAccessToken {
        for client in try await clients.candidates() {
            let (body, status) = try await requestToken(refreshToken, client: client)
            guard status == 200 else {
                // Only the OAuth error code is read; the body never reaches the message.
                let code = (try? JSONDecoder().decode(GoogleTokenError.self, from: body))?.error
                switch code {
                case "invalid_client", "unauthorized_client":
                    continue
                case "invalid_grant":
                    throw AntigravityUsageError("Antigravity login expired — run agy to sign in again")
                default:
                    throw AntigravityUsageError("Antigravity token refresh HTTP \(status)")
                }
            }
            guard let token = try? JSONDecoder().decode(GoogleTokenResponse.self, from: body),
                  !token.accessToken.isEmpty else {
                throw AntigravityUsageError("unexpected Antigravity token response")
            }
            await clients.markWorking(client)
            return AntigravityAccessToken(value: token.accessToken,
                                          expiry: Date().addingTimeInterval(token.expiresIn ?? 3600))
        }
        throw AntigravityUsageError("Antigravity's sign-in client wasn't found in agy — update Claude Monitor")
    }

    private func requestToken(_ refreshToken: String, client: AntigravityOAuthClient) async throws -> (Data, Int) {
        var req = URLRequest(url: Self.tokenURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(UsageHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "client_secret", value: client.secret),
        ]
        // `+` is legal in a query but means space in a form body.
        req.httpBody = Data((form.percentEncodedQuery ?? "")
            .replacingOccurrences(of: "+", with: "%2B").utf8)
        return try await send(req)
    }

    private func post(_ url: URL, json: [String: Any], token: String,
                      timeout: TimeInterval) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return try await send(req)
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            try Task.checkCancellation()
            // A transport error can include a URL or server-supplied text.
            throw AntigravityUsageError("couldn't reach Antigravity")
        }
    }
}

struct AntigravityUsageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = String(message.prefix(200)) }
    var errorDescription: String? { message }
}

private struct GoogleTokenError: Decodable {
    var error: String?
}

private struct GoogleTokenResponse: Decodable {
    var accessToken: String
    var expiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
    }
}

// MARK: - Credentials

/// The token part of the CLI's Keychain payload. The payload also holds the
/// account email — deliberately not decoded, so it can't leak into names,
/// errors or the bridge.
struct AntigravityCredential: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiry: Date?
}

struct AntigravityAccessToken: Equatable, Sendable {
    var value: String
    var expiry: Date
}

enum AntigravityKeychain {
    static let service = "gemini"
    static let account = "antigravity"
    static let goKeyringPrefix = "go-keyring-base64:"

    /// nil when the item doesn't exist (`security` exit 44: not signed in).
    static func read() throws -> AntigravityCredential? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", service, "-a", account, "-w"]
        let stdout = Pipe()
        proc.standardOutput = stdout
        proc.standardError = Pipe()
        try proc.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus == 44 { return nil }
        guard proc.terminationStatus == 0 else {
            throw AntigravityUsageError("couldn't read the Antigravity login from the Keychain (security exit \(proc.terminationStatus))")
        }
        guard let credential = parse(String(decoding: data, as: UTF8.self)) else {
            throw AntigravityUsageError("unrecognized Antigravity login in the Keychain — run agy to sign in again")
        }
        return credential
    }

    /// go-keyring stores `go-keyring-base64:<base64 JSON>` (or the raw JSON);
    /// the JSON is `{token: {access_token, refresh_token, expiry, …}, …}`.
    nonisolated static func parse(_ raw: String) -> AntigravityCredential? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: Data
        if trimmed.hasPrefix(goKeyringPrefix) {
            guard let decoded = Data(base64Encoded: String(trimmed.dropFirst(goKeyringPrefix.count)),
                                     options: .ignoreUnknownCharacters) else { return nil }
            json = decoded
        } else {
            json = Data(trimmed.utf8)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let token = root["token"] as? [String: Any],
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty else { return nil }
        return AntigravityCredential(accessToken: token["access_token"] as? String ?? "",
                                     refreshToken: refresh,
                                     expiry: (token["expiry"] as? String).flatMap(parseGoTime))
    }

    /// Go's RFC 3339 with 0–9 fractional digits and a zone offset
    /// (`2026-11-25T00:07:00.003449+01:00`). The fraction is dropped —
    /// `ISO8601DateFormatter` only handles milliseconds.
    nonisolated static func parseGoTime(_ text: String) -> Date? {
        let stripped = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: stripped)
    }
}

/// Holds the access token the monitor refreshed itself. Uses the CLI's own
/// token while it is fresh (agy may have renewed it since); otherwise one
/// refresh per hour, tied to the refresh token it came from so a new `agy`
/// login replaces it.
actor AntigravityTokenCache {
    private var cached: (refreshToken: String, token: AntigravityAccessToken)?
    private var rejectedCLIToken: String?

    /// Tokens this close to expiry are treated as expired.
    static let margin: TimeInterval = 120

    func accessToken(for credential: AntigravityCredential, now: Date = Date(),
                     refresh: @Sendable (String) async throws -> AntigravityAccessToken) async throws -> String {
        if !credential.accessToken.isEmpty, credential.accessToken != rejectedCLIToken, let expiry = credential.expiry,
           expiry.timeIntervalSince(now) > Self.margin {
            return credential.accessToken
        }
        if let cached, cached.refreshToken == credential.refreshToken,
           cached.token.expiry.timeIntervalSince(now) > Self.margin {
            return cached.token.value
        }
        let token = try await refresh(credential.refreshToken)
        cached = (credential.refreshToken, token)
        return token.value
    }

    func invalidate(_ token: String, cliToken: String) {
        if token == cliToken { rejectedCLIToken = token }
        if cached?.token.value == token { cached = nil }
    }
}

// MARK: - OAuth client

struct AntigravityOAuthClient: Equatable, Sendable {
    var id: String
    var secret: String
}

/// Antigravity's installed-app OAuth client (the `azp` of the CLI's tokens),
/// read from the `agy` binary instead of being copied into this source: Google
/// documents installed-app client secrets as non-confidential, but they are
/// still Antigravity's, and reading them keeps the monitor in step with agy
/// updates. The binary embeds several Google clients whose ids and secrets
/// aren't stored side by side, so every id × secret pairing is a candidate;
/// the one a refresh succeeded with goes first from then on.
///
/// Scanning the (~250 MB, memory-mapped) binary only happens when a refresh is
/// due and the file changed since the last scan.
actor AntigravityOAuthClients {
    typealias Source = @Sendable () throws -> [AntigravityOAuthClient]

    private let source: Source
    private var working: AntigravityOAuthClient?

    init(source: Source? = nil) {
        self.source = source ?? { try AntigravityOAuthClients.scanInstalledBinary() }
    }

    func candidates() throws -> [AntigravityOAuthClient] {
        var clients = try source()
        if let working, let idx = clients.firstIndex(of: working) {
            clients.insert(clients.remove(at: idx), at: 0)
        }
        return clients
    }

    func markWorking(_ client: AntigravityOAuthClient) {
        working = client
    }

    /// Where agy's installer and updater put the binary.
    nonisolated static var binaryPaths: [String] {
        [NSHomeDirectory() + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
    }

    nonisolated static func scanInstalledBinary() throws -> [AntigravityOAuthClient] {
        let fm = FileManager.default
        guard let path = binaryPaths.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw AntigravityUsageError("agy not found — install the Antigravity CLI")
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let key = "\(url.path)|\((attrs?[.size] as? NSNumber)?.int64Value ?? -1)|"
            + "\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1)"
        return try BinaryScanCache.shared.clients(for: key) {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else {
                throw AntigravityUsageError("couldn't read agy to find its sign-in client")
            }
            return pairs(in: data)
        }
    }

    /// Every client id × secret pairing found in `data`, ids and secrets each
    /// in file order, duplicates dropped.
    nonisolated static func pairs(in data: Data) -> [AntigravityOAuthClient] {
        let (ids, secrets) = scan(data)
        return ids.flatMap { id in secrets.map { AntigravityOAuthClient(id: id, secret: $0) } }
    }

    /// Google installed-app credentials: `<project number>-<32 [a-z0-9]>.apps.googleusercontent.com`
    /// and `GOCSPX-<28 [A-Za-z0-9_-]>`. Go packs string literals back to back
    /// with no terminator, so an id's digits are taken as 12- and 13-digit
    /// tails when a longer digit run precedes it (the tail of a neighbor).
    nonisolated static func scan(_ data: Data) -> (ids: [String], secrets: [String]) {
        var ids: [String] = [], secrets: [String] = []
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            let bytes = buf.bindMemory(to: UInt8.self)
            func isLowerAlnum(_ b: UInt8) -> Bool { (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) }
            func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
            func isSecretChar(_ b: UInt8) -> Bool {
                isLowerAlnum(b) || (b >= 0x41 && b <= 0x5A) || b == 0x5F || b == 0x2D
            }
            func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

            for offset in occurrences(of: Array("GOCSPX-".utf8), in: buf) {
                let end = offset + 7 + 28
                guard end <= bytes.count, (offset + 7 ..< end).allSatisfy({ isSecretChar(bytes[$0]) }) else { continue }
                let secret = text(offset ..< end)
                if !secrets.contains(secret) { secrets.append(secret) }
            }
            let suffix = Array(".apps.googleusercontent.com".utf8)
            for offset in occurrences(of: suffix, in: buf) {
                let hashStart = offset - 32
                guard hashStart > 1, (hashStart ..< offset).allSatisfy({ isLowerAlnum(bytes[$0]) }),
                      bytes[hashStart - 1] == 0x2D else { continue }
                var digitsStart = hashStart - 1
                while digitsStart > 0, isDigit(bytes[digitsStart - 1]) { digitsStart -= 1 }
                let digitCount = hashStart - 1 - digitsStart
                guard digitCount >= 6 else { continue }
                let tails = digitCount <= 13 ? [digitCount] : [13, 12]
                for tail in tails {
                    let id = text(hashStart - 1 - tail ..< offset + suffix.count)
                    if !ids.contains(id) { ids.append(id) }
                }
            }
        }
        return (ids, secrets)
    }

    private nonisolated static func occurrences(of needle: [UInt8], in haystack: UnsafeRawBufferPointer) -> [Int] {
        guard let base = haystack.baseAddress, haystack.count >= needle.count else { return [] }
        var found: [Int] = []
        var offset = 0
        needle.withUnsafeBytes { n in
            while offset <= haystack.count - needle.count,
                  let hit = memmem(base + offset, haystack.count - offset, n.baseAddress, needle.count) {
                let position = base.distance(to: UnsafeRawPointer(hit))
                found.append(position)
                offset = position + 1
            }
        }
        return found
    }

    /// One scan per binary version, shared by every fetcher.
    private final class BinaryScanCache: @unchecked Sendable {
        static let shared = BinaryScanCache()
        private let lock = NSLock()
        private var entry: (key: String, clients: [AntigravityOAuthClient])?

        func clients(for key: String, scan: () throws -> [AntigravityOAuthClient]) throws -> [AntigravityOAuthClient] {
            lock.lock(); defer { lock.unlock() }
            if let entry, entry.key == key { return entry.clients }
            let clients = try scan()
            entry = (key, clients)
            return clients
        }
    }
}

// MARK: - Wire models

/// `retrieveUserQuotaSummary`: `{groups: [{displayName, description, buckets:
/// [{bucketId, displayName, window, resetTime, remainingFraction}]}]}`. Every
/// field is optional — only the "Claude and GPT models" group has been
/// observed, and `remaining` is a proto oneof (`remainingFraction` or
/// `remainingAmount`).
struct AntigravityQuotaSummary: Decodable, Equatable {
    struct Bucket: Decodable, Equatable {
        var bucketId: String?
        var displayName: String?
        var window: String?
        var resetTime: String?
        var remainingFraction: Double?
        var remainingAmount: Double?
    }

    struct Group: Decodable, Equatable {
        var displayName: String?
        var description: String?
        var buckets: [Bucket]?
    }

    var groups: [Group]?
}

/// AICode's `FetchQuotaStatusResponse`, decoded by hand (no protobuf
/// dependency) into the same model as Code Assist's JSON. Only
/// `quota_summary` (field 2) is read:
///
///     QuotaSummary { 1 description; 2 repeated Group }
///     Group  { 1 display_name; 2 description; 3 repeated Bucket }
///     Bucket { 1 bucket_id; 2 display_name; 3 description;
///              4 refresh_window_label ("5h"/"weekly"); 5 float remaining_fraction;
///              6 bool disabled; 7 Timestamp reset_time }
///
/// `remaining_fraction` is a plain proto3 float, so an absent value is 0 —
/// an exhausted bucket — unlike Code Assist's oneof. Disabled buckets are
/// dropped. Unknown fields are skipped, so additions don't break decoding.
enum AntigravityAICodeQuota {
    private enum DecodeError: Error { case malformed }

    nonisolated static func decode(grpcBody: Data) -> AntigravityQuotaSummary? {
        let bytes = [UInt8](grpcBody)
        // gRPC frame: 1 byte compressed flag (must be 0), 4 bytes big-endian length.
        guard bytes.count >= 5, bytes[0] == 0 else { return nil }
        let length = bytes[1...4].reduce(0) { $0 << 8 | Int($1) }
        guard bytes.count == 5 + length else { return nil }
        var response = ProtoReader(bytes[5...])
        var groups: [AntigravityQuotaSummary.Group] = []
        while let field = response.next() {
            guard field.number == 2, case .bytes(let summaryBytes) = field.value else { continue }
            var summary = ProtoReader(summaryBytes)
            while let summaryField = summary.next() {
                if summaryField.number == 2, case .bytes(let groupBytes) = summaryField.value {
                    guard let decoded = try? group(groupBytes) else { return nil }
                    groups.append(decoded)
                }
            }
            guard summary.isValid else { return nil }
        }
        guard response.isValid else { return nil }
        return AntigravityQuotaSummary(groups: groups)
    }

    nonisolated private static func group(_ bytes: ArraySlice<UInt8>) throws -> AntigravityQuotaSummary.Group {
        var out = AntigravityQuotaSummary.Group(buckets: [])
        var reader = ProtoReader(bytes)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .bytes(let value)): out.displayName = String(decoding: value, as: UTF8.self)
            case (2, .bytes(let value)): out.description = String(decoding: value, as: UTF8.self)
            case (3, .bytes(let value)): if let bucket = try bucket(value) { out.buckets?.append(bucket) }
            default: break
            }
        }
        guard reader.isValid else { throw DecodeError.malformed }
        return out
    }

    nonisolated private static func bucket(_ bytes: ArraySlice<UInt8>) throws -> AntigravityQuotaSummary.Bucket? {
        var out = AntigravityQuotaSummary.Bucket(remainingFraction: 0)
        var disabled = false
        var reader = ProtoReader(bytes)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .bytes(let value)): out.bucketId = String(decoding: value, as: UTF8.self)
            case (2, .bytes(let value)): out.displayName = String(decoding: value, as: UTF8.self)
            case (4, .bytes(let value)): out.window = String(decoding: value, as: UTF8.self)
            case (5, .fixed32(let bits)): out.remainingFraction = Double(Float(bitPattern: bits))
            case (6, .varint(let value)): disabled = value != 0
            case (7, .bytes(let value)): out.resetTime = try timestamp(value)
            default: break
            }
        }
        guard reader.isValid, out.remainingFraction?.isFinite == true else { throw DecodeError.malformed }
        return disabled ? nil : out
    }

    /// `google.protobuf.Timestamp { 1 int64 seconds; 2 int32 nanos }` → whole-second ISO 8601.
    nonisolated private static func timestamp(_ bytes: ArraySlice<UInt8>) throws -> String? {
        var reader = ProtoReader(bytes)
        var seconds: UInt64?
        while let field = reader.next() {
            if field.number == 1, case .varint(let value) = field.value { seconds = value }
        }
        guard reader.isValid else { throw DecodeError.malformed }
        guard let seconds else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(Int64(bitPattern: seconds))))
    }
}

/// Minimal protobuf wire-format reader: yields fields in order and stops (with
/// `isValid == false`) on anything malformed.
struct ProtoReader {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(ArraySlice<UInt8>)
    }

    private let bytes: ArraySlice<UInt8>
    private var index: Int
    private(set) var isValid = true

    init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        self.index = bytes.startIndex
    }

    mutating func next() -> (number: Int, value: Value)? {
        guard isValid, index < bytes.endIndex else { return nil }
        guard let key = varint() else { return fail() }
        let number = Int(key >> 3)
        guard (1..<(1 << 29)).contains(number) else { return fail() }
        switch key & 7 {
        case 0:
            guard let value = varint() else { return fail() }
            return (number, .varint(value))
        case 1:
            guard let raw = fixed(8) else { return fail() }
            return (number, .fixed64(raw))
        case 5:
            guard let raw = fixed(4) else { return fail() }
            return (number, .fixed32(UInt32(raw)))
        case 2:
            guard let length = varint(), length <= UInt64(bytes.endIndex - index) else { return fail() }
            let end = index + Int(length)
            defer { index = end }
            return (number, .bytes(bytes[index..<end]))
        default:
            return fail()
        }
    }

    private mutating func fail() -> (number: Int, value: Value)? {
        isValid = false
        return nil
    }

    private mutating func varint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.endIndex, shift < 64 {
            let byte = bytes[index]
            index += 1
            guard shift < 63 || byte <= 1 else { return nil }
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }

    /// Little-endian fixed-width value.
    private mutating func fixed(_ width: Int) -> UInt64? {
        guard bytes.endIndex - index >= width else { return nil }
        var result: UInt64 = 0
        for offset in 0..<width { result |= UInt64(bytes[index + offset]) << (8 * UInt64(offset)) }
        index += width
        return result
    }
}

/// `loadCodeAssist`, decoded only for the plan names.
struct AntigravityLoadCodeAssistResponse: Decodable, Equatable {
    struct Tier: Decodable, Equatable {
        var id: String?
        var name: String?
    }

    var currentTier: Tier?
    var paidTier: Tier?
}

// MARK: - Mapping

/// Pure mapping onto the display model, in the server's group order (the
/// order Antigravity's own Models & Usage screen uses). With a single group,
/// its `5h`/`weekly` buckets are SESSION/WEEKLY and the group is named once in
/// the account `note`. With several, every bar is prefixed with its group's
/// short name (`GEMINI 5H`, `CLAUDE/GPT WEEKLY`). The first displayable group is primary:
/// always shown, and the one the legacy flat `session_*`/`weekly_*` slots
/// carry. Further groups are optional metric groups the user can hide.
enum AntigravityUsageMapper {
    nonisolated static func summarize(_ summary: AntigravityQuotaSummary, name: String,
                                      now: Date = Date()) -> AccountUsage {
        var out = AccountUsage(provider: .antigravity, name: name, status: "ok")
        let groups = (summary.groups ?? []).filter {
            $0.buckets?.contains(where: { $0.remainingFraction?.isFinite == true }) == true
        }

        for (index, group) in groups.enumerated() {
            let groupName = group.displayName?.trimmingCharacters(in: .whitespaces) ?? ""
            let groupKey = groupName.isEmpty ? "group-\(index)" : groupName
            let prefix = groups.count > 1 ? shortGroupLabel(groupName, index: index) : nil
            if groups.count == 1, !groupName.isEmpty { out.note = groupName }
            // The server lists weekly first; show SESSION before WEEKLY like the
            // other providers (stable for any other window).
            let buckets = (group.buckets ?? []).enumerated()
                .sorted { (windowRank($0.element.window), $0.offset) < (windowRank($1.element.window), $1.offset) }
            for (bucketIndex, bucket) in buckets {
                // A bucket counted in amounts has no denominator to draw; a
                // bucket with neither arm of the oneof is unknown. Neither is
                // shown as 0%. (An exhausted bucket hasn't been observed; the
                // oneof should still serialize it as `remainingFraction: 0`.)
                guard let remaining = bucket.remainingFraction, remaining.isFinite else { continue }
                let label = prefix.map { "\($0) \(prefixedWindowLabel(bucket.window))" }
                    ?? windowLabel(bucket.window)
                // An untouched window has no real reset: the server reports
                // now + window, which slides on every poll (and would defeat
                // the widget's reload throttle). The window starts on first use.
                let resetTime = remaining >= 1 ? nil : bucket.resetTime
                var metric = UsageMetric(
                    id: bucket.bucketId ?? "\(groupKey)-\(bucketIndex)",
                    label: label,
                    usedPct: Int((min(1, max(0, 1 - remaining)) * 100).rounded()),
                    resets: UsageFormat.formatReset(resetTime, now: now),
                    resetsAt: wholeSecondISO(resetTime))
                if index > 0 {
                    metric.group = groupKey
                    metric.groupLabel = groupName.isEmpty ? label : groupName
                }
                out.metrics.append(metric)

                guard index == 0 else { continue }
                switch bucket.window {
                case "5h":
                    out.sessionPct = metric.usedPct
                    out.sessionResets = metric.resets
                    out.sessionResetsAt = metric.resetsAt
                case "weekly":
                    out.weeklyPct = metric.usedPct
                    out.weeklyResets = metric.resets
                    out.weeklyResetsAt = metric.resetsAt
                default:
                    break
                }
            }
        }
        return out
    }

    /// `paidTier.name` ("Google AI Pro") as the badge; a free account shows
    /// FREE. `currentTier.name` is just "Antigravity", so it's not a plan name.
    nonisolated static func planLabel(_ response: AntigravityLoadCodeAssistResponse) -> String? {
        if let paid = response.paidTier?.name?.trimmingCharacters(in: .whitespaces), !paid.isEmpty {
            return paid.uppercased()
        }
        if response.currentTier?.id == "free-tier" { return "FREE" }
        return nil
    }

    /// `5h` → SESSION, `weekly` → WEEKLY; other windows get their own name
    /// uppercased rather than a guessed label.
    nonisolated static func windowLabel(_ window: String?) -> String {
        switch window {
        case "5h": return "SESSION"
        case "weekly": return "WEEKLY"
        case let other?: return other.uppercased()
        case nil: return "LIMIT"
        }
    }

    /// Shorter window names after a group prefix: `GEMINI 5H`, `CLAUDE/GPT WEEKLY`.
    nonisolated static func prefixedWindowLabel(_ window: String?) -> String {
        window == "5h" ? "5H" : windowLabel(window)
    }

    nonisolated private static func windowRank(_ window: String?) -> Int {
        switch window {
        case "5h": return 0
        case "weekly": return 1
        default: return 2
        }
    }

    /// "Gemini Models" → "GEMINI", "Claude and GPT models" → "CLAUDE/GPT":
    /// the group name minus a trailing "models", with "and" as a slash.
    nonisolated static func shortGroupLabel(_ displayName: String, index: Int) -> String {
        var words = displayName.split(separator: " ").map(String.init)
        if words.last?.lowercased() == "models" { words.removeLast() }
        let parts = words.split { $0.lowercased() == "and" }.map { $0.joined(separator: " ") }
        let label = parts.filter { !$0.isEmpty }.joined(separator: "/").uppercased()
        return label.isEmpty ? "GROUP \(index + 1)" : label
    }

    /// `*_resets_at` is wire schema: whole-second UTC like the other mappers.
    nonisolated private static func wholeSecondISO(_ text: String?) -> String? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: text)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: text)
        }
        guard let date else { return nil }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
