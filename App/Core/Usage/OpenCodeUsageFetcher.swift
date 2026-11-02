import Foundation

/// Fetches OpenCode Go allowance for the key OpenCode keeps in
/// `<data dir>/auth.json`. The endpoint is the one OpenCode's own client reads
/// (`packages/core/src/usage-limits.ts`); it isn't in the public docs. It only
/// reports percentages — no dollars, per-model split or plan name. Read-only:
/// the key doesn't expire, so the monitor never writes OpenCode's auth file.
struct OpenCodeUsageFetcher: UsageFetching {
    var session: URLSession = .shared

    static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

    func fetch(account: UsageAccountConfig) async throws -> AccountUsage {
        let file = URL(fileURLWithPath: account.configDir).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: file), let apiKey = OpenCodeAuthFile.goAPIKey(in: data) else {
            throw OpenCodeUsageError("OpenCode Go key not found — connect it in OpenCode with /connect")
        }

        var req = URLRequest(url: Self.usageURL)
        req.timeoutInterval = 15
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(UsageHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let (body, resp) = try await session.data(for: req)

        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            break
        case 401:
            throw OpenCodeUsageError("OpenCode rejected the Go key — create a new one under Account → Personal API keys")
        case 403:
            throw OpenCodeUsageError("no active OpenCode Go subscription for this key's workspace")
        default:
            throw OpenCodeUsageError("OpenCode Go usage HTTP \(status)")
        }
        guard let response = try? JSONDecoder().decode(OpenCodeGoUsageResponse.self, from: body) else {
            throw OpenCodeUsageError("unexpected OpenCode Go usage response")
        }
        return OpenCodeUsageMapper.summarize(response, name: account.name)
    }
}

struct OpenCodeUsageError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = String(message.prefix(200)) }
    var errorDescription: String? { message }
}

/// OpenCode's `auth.json`: provider id → `{type, key}` (or OAuth fields).
enum OpenCodeAuthFile {
    static let goProviderID = "opencode-go"

    nonisolated static func goAPIKey(in data: Data) -> String? {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entry = raw[goProviderID] as? [String: Any],
              entry["type"] as? String == "api",
              let key = (entry["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        return key
    }
}

/// `GET /zen/go/v1/usage` — `{usage: {rolling, weekly, monthly}}`.
struct OpenCodeGoUsageResponse: Decodable, Equatable {
    struct Meter: Decodable, Equatable {
        /// "ok" or "rate-limited" (Go refuses requests until the window resets).
        var status: String?
        var percent: Double?
        /// ISO 8601 with fractional seconds.
        var resetsAt: String?
    }

    struct Usage: Decodable, Equatable {
        var rolling: Meter?
        var weekly: Meter?
        var monthly: Meter?
    }

    var usage: Usage
}

/// Pure mapping onto the display model: the three windows the OpenCode Console
/// shows. A rate-limited window is a full bar rather than `status: "error"`,
/// which would hide every metric in the compact panel — including which window
/// ran out.
enum OpenCodeUsageMapper {
    nonisolated static func summarize(_ response: OpenCodeGoUsageResponse, name: String,
                                      now: Date = Date()) -> AccountUsage {
        var out = AccountUsage(provider: .opencode, name: name, status: "ok")
        out.plan = "GO"

        let session = response.usage.rolling.map { metric("rolling", "SESSION", $0, now: now) }
        let weekly = response.usage.weekly.map { metric("weekly", "WEEKLY", $0, now: now) }
        let month = response.usage.monthly.map { metric("monthly", "MONTH", $0, now: now) }
        out.metrics = [session, weekly, month].compactMap { $0 }

        // Legacy ESP32 adapter: 5h → session, week → weekly, month → model slot.
        if let session {
            out.sessionPct = session.usedPct
            out.sessionResets = session.resets
            out.sessionResetsAt = session.resetsAt
        }
        if let weekly {
            out.weeklyPct = weekly.usedPct
            out.weeklyResets = weekly.resets
            out.weeklyResetsAt = weekly.resetsAt
        }
        if let month {
            out.modelPct = month.usedPct
            out.modelResets = month.resets
            out.modelResetsAt = month.resetsAt
            out.modelLabel = month.label
        }
        return out
    }

    private static func metric(_ id: String, _ label: String, _ meter: OpenCodeGoUsageResponse.Meter,
                               now: Date) -> UsageMetric {
        let percent = meter.status == "rate-limited" ? 100 : meter.percent
        let iso = wholeSecondISO(meter.resetsAt)
        return UsageMetric(id: id, label: label, usedPct: clampPct(percent),
                           resets: UsageFormat.formatReset(iso, now: now), resetsAt: iso)
    }

    /// The server sends fractional seconds; `*_resets_at` is wire schema, so it
    /// gets the same whole-second shape the other mappers emit.
    private static func wholeSecondISO(_ text: String?) -> String? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: text) else { return nil }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func clampPct(_ value: Double?) -> Int {
        guard let value, value.isFinite else { return 0 }
        return Int(min(100, max(0, value)).rounded())
    }
}
