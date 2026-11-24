# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

`ClaudeMonitor` is a native macOS 14+ SwiftUI app that shows the live state of every local Claude Code CLI session (and, since the Codex and pi integrations, OpenAI Codex CLI and pi coding agent sessions) as colored tiles. Its optional usage panel also covers Kimi Code, ZCode (Z.ai Coding Plan), OpenCode Go and Antigravity CLI logins. Each session reports transitions through agent lifecycle hooks; clicking a tile focuses the hosting terminal tab. Terminal.app, iTerm2, Orca, and Chauffeur are supported; other terminals (Ghostty, WezTerm, VS Code's integrated terminal) are not.

## Build / test

The Xcode project is **generated** — `ClaudeMonitor.xcodeproj/` and `App/Info.plist` are gitignored. Run `make gen` (wraps `xcodegen`) before opening in Xcode or running any `xcodebuild` command after pulling or editing `project.yml`.

```
make gen             # regenerate ClaudeMonitor.xcodeproj from project.yml
make open            # gen + open in Xcode
make test            # unit tests: scheme ClaudeMonitorTests, destination macOS
make test-integration  # integration tests (ClaudeMonitorIntegrationTests) — hits real AppleScript / Terminal.app
make clean           # remove generated .xcodeproj
```

Run a single test from the CLI:

```
xcodebuild test -project ClaudeMonitor.xcodeproj -scheme ClaudeMonitor \
  -destination 'platform=macOS' \
  -only-testing:ClaudeMonitorTests/StateMachineTests/testTransitionFromWorkingOnStop
```

The UI test target (`ClaudeMonitorUITests`) is currently skipped on Xcode 26.3 beta — see commit `d4441dd`.

`xcodebuild test` runs the unit tests inside the real app binary. `AppDelegate.applicationDidFinishLaunching` bails out
immediately when it detects XCTest (`AppDelegate.isUnitTestHost`), so the test host never takes the single-instance lock,
starts the event server, rewrites `~/.claude-monitor/port`, refreshes hooks in the user's config dirs, or polls usage.
Before that guard existed, `make test` silently pointed every running Claude Code session's hooks at a dead port until the
production app was relaunched. Keep any new launch-time side effect below that guard; `AppDelegateTestHostTests` checks it.

## Architecture

### Event pipeline

```
Claude Code fires hook
  → scripts/hook.sh (installed to ~/.claude-monitor/hook.sh)
    reads stdin JSON, enriches with tty/pid/cwd/ts
  → curl -m 2 POST http://127.0.0.1:<port>/event
  → EventServer (Network.framework NWListener, bound to 127.0.0.1:0)
  → SessionStore.apply(_: HookEvent)
  → StateMachine.transition(from:for:)
  → @Published orderedSessions → SwiftUI
```

Events are decoded on the server's private queue, then dispatched onto the main queue before touching `SessionStore` (see `AppDelegate.applicationDidFinishLaunching`). Keep it that way — `SessionStore` is not thread-safe.

### Usage-limits pipeline (opt-in, Settings → Usage)

```
UsageAccountConfig.discover() — Claude dirs via ConfigDirectoryDiscovery.scan(),
    Codex dirs via scanCodex(); provider-tagged accounts
  → UsagePoller (@MainActor: timer, ordering, updatedAt, publish) — every 180s
    dispatches per provider to a UsageFetching impl; per-account error isolation
      .claude → ClaudeUsageFetcher — ClaudeCodeKeychain (Claude Code's
        "Claude Code-credentials-<sha256(configDir)[:8]>" items) +
        https://api.anthropic.com/api/oauth/usage; refreshes OAuth tokens and
        writes them back so Claude Code stays logged in
      .codex → CodexUsageFetcher — CodexAppServerClient launches a short-lived
        `codex app-server --listen stdio://` with CODEX_HOME=<configDir>,
        calls account/rateLimits/read (JSONL, 10s timeout), maps via
        CodexUsageMapper; never reads/refreshes Codex credentials
      .kimi → KimiUsageFetcher — Kimi Code CLI's OAuth file
        (~/.kimi-code/credentials/<slot>.json) + GET <base_url>/usages;
        refreshes + writes back under the CLI's own lock
      .zcode → ZCodeUsageFetcher — decrypts the Z.ai Coding Plan key from
        ZCode's ~/.zcode/v2/credentials.json (read-only) +
        GET https://api.z.ai/api/monitor/usage/quota/limit
      .opencode → OpenCodeUsageFetcher — the `opencode-go` key in OpenCode's
        ~/.local/share/opencode/auth.json (read-only) +
        GET https://opencode.ai/zen/go/v1/usage
      .antigravity → AntigravityUsageFetcher — agy's Google login from the
        Keychain (service `gemini`, account `antigravity`; refreshed in memory,
        never written) + gRPC google.gca.aicode.v1alpha.PredictionService/
        FetchQuotaStatus on aicode.googleapis.com, falling back to POST
        https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary
  → UsagePanelView (menu bar → "Open Usage Panel") — every polled account
    (`poller.accounts`); Settings → Usage "Compact layout" flips it to a
    one-row-per-account rendering (`usagePanelCompact`)
  → UsageBridgeServer — GET /usage + /display on LAN port 8737 (default) for
    the ESP32 desk panel (esp32-claude-monitor firmware); serves
    `poller.externalSnapshot()`. GET /panel serves `poller.snapshot()` (every
    account) for the iOS app, GET /sessions the dashboard's sessions
    (`SessionFeed`); the listener advertises `_claudemonitor._tcp` over Bonjour
  → UsageSnapshotStore — usage-snapshot.json in the App Group container,
    written after each poll (UsagePoller's injected `publish` hook, which
    also receives the external snapshot)
  → ClaudeMonitorWidget.appex — sandboxed WidgetKit extension; TimelineProvider
    reads the snapshot file, WidgetCenter reloads are triggered by the app
```

The Anthropic usage endpoint is undocumented/community-discovered: it requires a `claude-code/…` User-Agent and a ≥180s interval, otherwise it 429s. `ClaudeCodeKeychain` goes through the `security` CLI (not SecItemCopyMatching) because Claude Code creates its items with that binary, so `security` is on their ACL and access never prompts. The credential payload holds more than `claudeAiOauth` (e.g. `mcpOAuth`) — only the three token fields are mutated on refresh; round-trip everything else verbatim. `AccountUsage`'s snake_case coding keys are the wire schema the ESP32 firmware parses **and** the widget's snapshot file — never rename or remove keys, additive changes only (`*_resets_at`, `schema_version`, and the v2 `provider`/`metrics` keys were added this way; the firmware's per-key parser ignores unknown keys). `UsagePoller.summarize`/`formatReset` forward to the pure statics in `UsageFormat` (`App/Core/Usage/UsageFormatting.swift`); keep all of them (and `CodexUsageMapper`) `nonisolated` pure for the tests.

Codex specifics: `AccountUsage.metrics` (`[UsageMetric]`) is the authoritative list the panel/widget render (`displayMetrics` falls back to the legacy session/weekly/model trio for Claude accounts and schema-v1 snapshots); the flat `session_*`/`weekly_*`/`model_*` fields are populated as an adapter (shortest ordinary window → session, ~7-day window → weekly, monthly/individual spend limit → model). `CodexUsageMapper` labels windows from `limitName` or duration only (named buckets use the last hyphen-separated part of the name — `GPT-5.3-Codex-Spark` → `SPARK 5H` — with the full name on the detail line, via `shortBucketLabel`) — the spend-control `individualLimit` is labelled `SPEND` with a whole-number "used / limit credits" detail and its reset date in the footer — Codex's own status card shows it as "credits used", so never call it tokens, other durations get neutral labels like `30D`, never guessed product names. Plan badges come from `CodexUsageMapper.planLabel`: the app-server's snake_case `planType` ids (e.g. `self_serve_business_prolite`, the Business "premium" seat) map to the names Codex's own TUI shows ("BUSINESS PREMIUM"; consumer `prolite` is the Pro 5x tier → "PRO 5X"); unknown ids pass through uppercased with underscores as spaces — extend the table, don't invent names. The full id set is visible with `strings $(which codex) | grep self_serve_business`. `spendControlReached` alone is **not** an error: Business seats whose admin set a zero extra-spend cap report it permanently while the plan allowance is untouched, so the mapper only sets `status: "error"` when `ordinaryUsageAllowed == false` (or a `rateLimitReachedType` is set) (the compact panel layout hides all metrics on `error`, which is what used to mask the weekly bar); the reached cap is already visible as the 100% `SPEND` bar, so it gets no extra text. The additive `note` key carries a purchased-credit balance when there is one. Unredeemed `rateLimitResetCredits` are counted into `reset_credits` with the earliest expiry in `reset_credits_expire_at` (both additive) and only ever displayed — red in the panel when a grant lapses within 7 days. `UsageFormat.formatReset` shows a date (`MMM d HH:mm`) for resets 6+ days out. The app-server response is read via `CodexResponseAccumulator` (fragmented-line/notification/ID-correlation tolerant — tested without spawning processes); stderr and error strings are capped, stdout is never logged wholesale, and the monitor must never redeem Codex reset credits. Codex usage needs a ChatGPT sign-in; API-key logins surface an actionable per-account error. `AccountUsage.id` and `UsageAccountConfig.id` are provider-qualified (same display name across providers must not collide), while preferences stay keyed by `configDir`. An opt-in integration smoke test runs the real CLI: `TEST_RUNNER_CODEX_USAGE_INTEGRATION=1` + `-only-testing:ClaudeMonitorTests/CodexUsageTests`.

Kimi specifics (`App/Core/Usage/KimiUsageFetcher.swift`): `KimiCodeConfig` reads only the `[providers."managed:kimi-code"]` `base_url` and its `.oauth` `key`/`oauth_host` out of `config.toml` (line-based, not a TOML parser); the key's `oauth/` prefix stripped is the credential slot. Access tokens live 900s and **every refresh rotates the refresh token**, so `KimiTokenStore` follows the CLI's multi-process contract exactly: refresh only inside the CLI's threshold (`max(300, expires_in/2)`), take the proper-lockfile lock by `mkdir <home>/oauth/<slot>.lock` (reclaim only if its mtime is >5s old; heartbeat the mtime while holding it; never wait — skip and use the still-valid token), re-read the file after locking, write back via temp file + rename at 0600. If the monitor stalls >5s mid-refresh a CLI may reclaim the lock; the loser of that rotation re-reads and recovers — the same race two CLIs have with each other, so don't "harden" it by blocking on the lock. On a rejected refresh it re-reads once to adopt a token another process rotated, and otherwise only reports "run `kimi login`" — it must never write the CLI's revoked tombstone or delete the file. No `X-Msh-*` identity headers are needed; the monitor sends its own User-Agent. `KimiUsageMapper` follows Kimi's own `/usage` rows: `limit_5h` → SESSION, `limit_7d` → WEEKLY (only when served — not every plan has it), `limit_month_total` → MONTH with the `limit_month_code` split in the detail (flat adapter: month → model slot); a positive booster-wallet balance becomes the `note`; the plan badge is `user_level_name` from `<base_url>/me` (that profile also holds phone/nickname — decode only the level name). Opt-in live test: `TEST_RUNNER_KIMI_USAGE_INTEGRATION=1` (it rotates the real token when due).

ZCode specifics (`App/Core/Usage/ZCodeUsageFetcher.swift`): ZCode (Z.ai's desktop agent) stores credentials as `enc:v1:<nonce>.<tag>.<ciphertext>` (base64url AES-256-GCM, key = SHA-256 of `zcode-credential-fallback:darwin:<home>:<user>`, or of `ZCODE_CREDENTIAL_SECRET`, which a GUI app can't see — decryption then fails with a per-account error). Only the `account:zai-individual-coding-plan` key is used, sent raw in `Authorization` (no `Bearer`); team/start/BigModel plans need other hosts/headers and get an explicit "not supported" rather than a guessed endpoint. `ZaiUsageMapper` uses the windows ZCode's UI reads: `TOKENS_LIMIT`/`CREDIT_LIMIT` unit 3 (hours, ≤6) → SESSION, unit 6 number 1 → WEEKLY, `TIME_LIMIT` → TOOLS ("tool calls", ZCode's term) — other unit codes get neutral labels; credit amounts carry no unit word. The plan badge is the active coding product's name from `GET https://api.z.ai/api/biz/subscription/list` (same raw key; `level` is the fallback), with "renews/expires <day>" as the `note` per ZCode's renew-vs-expire rule — the list also carries order/payment data, decode only plan fields. Banked resets come from `GET https://zcode.z.ai/api/v1/coding-plan/reset/status`, which needs ZCode's session tokens (`zcodejwttoken` as Bearer + `oauth:zai:access_token` as `X-Bigmodel-Authorization`, kept fresh by the ZCode app, never refreshed by us); unexpired grants feed `reset_credits`/`reset_credits_expire_at` (`expire_at` is ms; seconds accepted). Both side lookups go through `UsageSideInfoCache` (1h / 10min TTL): a failure serves the last good value or nothing, never an account error. Never write ZCode's store and never call `/api/v1/coding-plan/reset/use` (or anything else that redeems a reset). Opt-in live test: `TEST_RUNNER_ZCODE_USAGE_INTEGRATION=1`. 

OpenCode Go specifics (`App/Core/Usage/OpenCodeUsageFetcher.swift`): `ConfigDirectoryDiscovery.scanOpenCode` only reports `~/.local/share/opencode` when `auth.json` has an `opencode-go` entry of type `api`, so OpenCode users without Go get no row. The key goes in as a Bearer token to `GET https://opencode.ai/zen/go/v1/usage`, which OpenCode's own client reads (`packages/core/src/usage-limits.ts`) but the public docs don't list. It returns only `status`/`percent`/`resetsAt` for `rolling`/`weekly`/`monthly`: `OpenCodeUsageMapper` maps those to SESSION/WEEKLY/MONTH (flat adapter: month → model slot) and hardcodes the `GO` badge, since neither the plan tier nor dollars are reported. A `rate-limited` window renders as a full bar, not `status: "error"`, which would hide every metric in the compact layout. 401 → make a new key, 403 → no active Go subscription on the key's workspace; response bodies never reach error strings. Never write OpenCode's `auth.json`. Opt-in live test: `TEST_RUNNER_OPENCODE_USAGE_INTEGRATION=1`.

Antigravity CLI specifics (`App/Core/Usage/AntigravityUsageFetcher.swift`): `ConfigDirectoryDiscovery.scanAntigravity` reports `~/.gemini/antigravity-cli` (the CLI's state dir; the IDE's sibling `~/.gemini/antigravity` is not it) by filesystem only — a missing Keychain login is a per-row "run agy to sign in" error, so discovery never shells out to `security`. `agy` stores its Google OAuth token with go-keyring (`go-keyring-base64:` + base64 JSON; `expiry` is Go RFC 3339 with up to 9 fractional digits) under service `gemini`, account `antigravity`; read it through `/usr/bin/security` (no prompt) and decode only `token.*` — the payload also holds the account email. Access tokens live 1h and only a running `agy` renews them, so `AntigravityTokenCache` uses the CLI's token while it has >2 min left, otherwise refreshes against `oauth2.googleapis.com/token` with Antigravity's installed-app client (the `azp` of agy's tokens) and keeps the result in memory, keyed by the refresh token so a new `agy` login replaces it. Google doesn't rotate refresh tokens, so this never logs `agy` out — **never write the Keychain item** (it carries a `writer_id` the CLI coordinates on). Both quota backends answer 403 "no valid license" unless the User-Agent contains `antigravity` (`AntigravityUsageFetcher.userAgent`). Accounts Google routes to its AICode backend (agy logs "CCPA routed this account to AICode") get their full quota — the **Gemini Models** group as well as "Claude and GPT models", matching Antigravity's Models & Usage screen — only from AICode's `FetchQuotaStatus`, which has no REST/JSON mapping: it's a gRPC unary call (`POST https://aicode.googleapis.com/google.gca.aicode.v1alpha.PredictionService/FetchQuotaStatus`, `application/grpc`, empty 5-byte frame; the `v1main` proto package answers "Method not found", the `v1alpha` service name is the one that returns the summary). URLSession does HTTP/2 but hides trailers, so a gRPC error is just an empty body; `AntigravityAICodeQuota` decodes the frame by hand with `ProtoReader` (no protobuf dependency): response field 2 `QuotaSummary { 2 Group { 1 display_name, 3 Bucket { 1 bucket_id, 4 refresh_window_label, 5 float remaining_fraction, 6 disabled, 7 Timestamp reset_time } } }` — schema from the descriptor embedded in the `agy` binary (`google/gca/aicode/v1main/quota_status.proto`). Here `remaining_fraction` is plain proto3, so absent means 0 (exhausted); disabled buckets are dropped. Anything other than a decodable summary with at least one enabled bucket falls back to Code Assist's `retrieveUserQuotaSummary` (body `{}`, JSON, whose HTTP status carries the actionable errors), which for AICode-routed accounts only returns the Claude/GPT group. Both feed `AntigravityQuotaSummary`; `AntigravityUsageMapper` turns `5h`/`weekly` buckets into bars (session first; other windows get their own name uppercased), `usedPct = (1 − fraction) × 100`. With one group the bars are SESSION/WEEKLY and the group name is the account `note`; with several, every bar is prefixed with its group's short name — the display name minus a trailing "models", "and" as a slash (`GEMINI 5H`, `CLAUDE/GPT WEEKLY`) — and there is no note. An untouched window (`remainingFraction` 1) reports `resetTime` = now + window, sliding on every poll, so its reset is dropped (it would also change the widget's reload hash every poll). A quota HTTP 401 discards the rejected access token in memory and skips it on the next poll. That client is never written into this repo (GitHub push protection rejects Google client secrets): `AntigravityOAuthClients` memory-maps the `agy` binary (`~/.local/bin/agy`, then Homebrew paths), collects every `<n>-<32>.apps.googleusercontent.com` id and `GOCSPX-` secret (Go packs literals back to back and the binary embeds three Google clients, not stored side by side), and tries each id × secret pairing; Google answers `invalid_client`/`unauthorized_client` to every pairing but the right one, so those move on, and the working pairing goes first afterwards (rescanned only when the binary's size/mtime changes). A failed refresh reads only the OAuth `error` code: `invalid_grant` → "run agy to sign in again" (it stops the search: a mismatched client never answers it); no pairing accepted → "update Claude Monitor". The first group with a drawable percentage is primary (always shown, feeds the flat `session_*`/`weekly_*` slots); further groups are optional metric groups keyed by display name. In Code Assist's JSON `remaining` is a proto oneof — buckets with only `remainingAmount` or neither are skipped, never drawn as 0%. The plan badge is `loadCodeAssist`'s `paidTier.name` uppercased (`GOOGLE AI PRO`), `FREE` for a `free-tier` account without one, via `UsageSideInfoCache` (1h). Opt-in live test: `TEST_RUNNER_ANTIGRAVITY_USAGE_INTEGRATION=1` (also forces one in-memory refresh).

These are usage-only providers: `AgentProvider.kimi`/`.zcode`/`.opencode`/`.antigravity` never arrive from hooks, `ConfigDirectoryDiscovery.scanKimi`/`scanZCode`/`scanOpenCode`/`scanAntigravity` stay separate from `scan()`, and iOS/widget builds that predate them decode the unknown provider as `.claude`.

Optional metrics: `CodexUsageMapper` tags named model buckets (`group` = bucket `limitId`, `groupLabel` = `limitName`) and the spend limit (`group` = `"individual"`) on each `UsageMetric` (additive `group`/`group_label` keys); ungrouped metrics are always shown. Settings → Usage lists one checkbox per group under "Optional metrics", sourced from `preferences.knownUsageMetricGroups` (which `AppDelegate` fills from `UsagePoller.metricGroupsByDir`, computed from the *unfiltered* results so hidden groups stay re-enableable). Unchecked groups land in `hiddenUsageMetricGroups` (configDir → keys, disabled-list semantics), flow through `UsageAccountConfig.resolve` → `hiddenMetricGroups`, and `UsagePoller.apply` strips them with `AccountUsage.hidingMetricGroups` for the panel, widget and bridge alike — hiding the spend limit also idles the legacy model slot. Flipping a checkbox goes through `republish()`, never a re-poll.

External displays (widget + bridge/ESP32) only receive accounts the user has
checked in the "Widget · ESP32" column of Settings → Usage. The preference is
`externalHiddenUsageAccountDirs` (disabled-list semantics, so the default shows
everything and the widget/firmware still cap at three rows themselves);
`UsageAccountConfig.resolve` turns it into `showOnExternalDisplays`, and
`UsagePoller` keeps the full list in `accounts` while `externalSnapshot()`
filters. Flipping that checkbox calls `UsagePoller.republish()`, which re-applies
the current configs to the cached results without fetching — never route it
through `pollAll()`, the Anthropic endpoint 429s on rapid re-polls.

### Usage widget

The widget never polls or touches the keychain: it renders the last `UsageSnapshot` the app published. `UsagePoller` gets an injected `publish:` closure (called at the end of `pollAll()`, when `accounts` and `updatedAt` are consistent — don't replace it with a Combine sink; `@Published` emits on willSet and would pair new accounts with the old timestamp). `AppDelegate` wires it to `UsageSnapshotStore.write` + a hash-throttled `WidgetCenter.reloadTimelines`; disabling usage monitoring clears the file so the widget shows its "monitoring off" state.

- The App Group is team-prefixed: `APP_GROUP_ID = $(DEVELOPMENT_TEAM).com.cliqconsulting.claudemonitor` in `Configuration/Base.xcconfig`, surfaced to code via the `AppGroupIdentifier` Info.plist key on both targets. Team-prefixed groups are authorized by the code signature alone — no provisioning profile needed for Developer ID, no macOS 15 TCC prompt.
- Everything in `UsageSnapshotStore` is nil-safe by design: with an empty `DEVELOPMENT_TEAM` (contributors without signing) or an ad-hoc signature the group container is unavailable and the publish path silently no-ops — the app, panel, ESP32 bridge, and `make test` must keep working.
- **Ad-hoc builds cannot exercise the widget** (`make install` signs with `CODE_SIGN_IDENTITY=-`; no team ID → the group entitlement doesn't validate). Test widgets from a team-signed build installed in `/Applications` — widget registration is path-sensitive, and a DerivedData copy makes `pluginkit` register a stale path so `WidgetCenter` reloads appear to do nothing.
- Files shared into the widget target are listed explicitly in `project.yml` (`UsageModels`, `AgentProvider`, `RGB`, `UsagePalette`, `UsageFormatting`, `UsageSnapshotStore`). They must stay Foundation/SwiftUI-pure: no AppKit windows, keychain, discovery, or `Bundle.main` resource lookups. The widget kind string `"UsageWidget"` (`UsageSnapshotStore.widgetKind`) must never change — it's how the app targets reloads and how macOS tracks placed widgets.
- Widget views must derive "now" from `entry.date`, never `Date()`, so archived timeline entries render honestly; staleness threshold is the shared `UsageFormat.staleAfter` (= `UsagePoller.pollInterval * 3`).

### iOS app

`ClaudeMonitorMobile` (scheme of the same name, sources in `iOS/`, tests in `iOSTests/`) is an iPhone/iPad app with two
tabs: Sessions and Usage. Sessions polls the bridge's `GET /sessions` every 3s while in the foreground (`SessionsStore`)
and renders `SessionsSnapshot` tiles colored by the shared `Palette`. `SessionFeed` builds that snapshot on the Mac from
`store.visibleSessions` as the wire DTO `RemoteSession`, never `Session` itself (ttys/transcript paths stay on the Mac; dates are ISO
8601 strings; snake_case keys are additive-only). Sessions hosted by Chauffeur carry `chauffeur_url`, read from the agent
process's `CHAUFFEUR_SESSION_URL` with `ps eww` (cached per pid, validated like `ChauffeurProvider`); tapping such a tile
opens it in the Chauffeur iPhone app, which registers the same per-build scheme as the Mac (`chauffeur`, or `chauffeur-debug` in Debug)
(`LSApplicationQueriesSchemes` in `project.yml` lets the tile check it's installed). A Mac that predates `/sessions` answers 404 →
"Update Claude Monitor on the Mac". `/sessions` shares the bridge, so it only runs while usage monitoring and "Serve usage
to external displays" are on. The Usage tab never polls Anthropic/Codex itself: it reads the Mac's cached snapshot from
`UsageBridgeServer` `/panel` (falling back to `/usage` on 404 for Mac builds that predate it) every 30s while in the
foreground. Macs are found with `NWBrowser` on `_claudemonitor._tcp` or typed as `host[:port]`; requests are raw HTTP over
`NWConnection` (`BridgeClient`), so Bonjour endpoints need no resolve step and ATS doesn't apply. The service type must stay
in sync across `UsageBridgeServer.bonjourServiceType`, `BridgeEndpoint.serviceType` and `NSBonjourServices` in `project.yml`.

The account rows are the shared `App/UI/UsageAccountRow.swift` (also used by the macOS `UsagePanelView`) — keep it pure
SwiftUI. Shared model files are listed explicitly in the iOS target in `project.yml`, same rule as the widget. Signing and
the bundle id come from `Configuration/iOS.xcconfig` → `Base.xcconfig` (`IOS_APP_BUNDLE_ID`, default
`$(APP_BUNDLE_ID).ios`, overridable in `LocalSigning.xcconfig`). `make test-ios IOS_DESTINATION='platform=iOS
Simulator,id=<udid>'` runs its tests.

`ClaudeMonitorMobileWidget` (sources in `iOSWidget/`) is the Home Screen widget. It reuses the Mac widget's
`UsageWidgetView`/`UsageEntry` (`Widget/`), but since the iOS app only runs in the foreground, its timeline provider fetches
`/usage` (the Mac's "Widget · ESP32" selection) from the Mac itself on each reload and caches the last good snapshot with
`UsageSnapshotStore` for when the Mac is unreachable. The app's toolbar widget menu can instead pin the widget to one of the
accounts the app lists (`WidgetAccountStore`, keyed by the provider-qualified `AccountUsage.id`, cleared when the Mac
changes): the widget then reads `/panel` and filters to it after the cache read, falling back to every account if the Mac
no longer reports it. The widget's up/down chevrons (`SwitchWidgetAccountIntent`, an `AppIntent` button run in the
extension) pick the account before/after the one on screen (not the stored pick — an unpicked widget shows the Mac's
selection) among the accounts the app lists, read from a second App Group cache
(`WidgetAccountStore.panelCacheName`, written by the app on each refresh and by a picked widget) so taps work offline and
the `/usage` cache keeps meaning "the Mac's selection"; WidgetKit reloads the timeline after the intent, and the app re-reads
the pick when it becomes active. The shared `UsageWidgetView` takes the buttons as an injected `accountSwitcher` view so
the Mac widget target never sees the intent; they sit right-aligned above and below the account rows, each labelled with
the account a tap will show (`UsageEntry.switchableAccounts`). The selected Mac is shared through `BridgeEndpointStore` in the App Group's
defaults. The iOS group is `IOS_APP_GROUP_ID = group.$(IOS_APP_BUNDLE_ID)` — not team-prefixed like the Mac one; automatic signing registers it.
The app only calls `reloadTimelines` when the Mac's `updated_at` changes, or the Mac or widget account is changed.

### Update checks

`App/Core/UpdateChecker.swift` polls the GitHub `releases/latest` API (repo hardcoded in `latestReleaseURL`) at launch and every 24h, gated by the `updateCheckEnabled` preference (default on). It only surfaces a menu-bar item + a line in Settings → General — nothing downloads. Checks are ETag-conditional and failures are silent. `isNewer`/`parseLatestRelease` are `nonisolated` pure statics; keep them that way for the tests.

### Runtime filesystem layout

Everything the app writes outside the sandbox goes under `~/.claude-monitor/`:

- `hook.sh` — copied from the app bundle by `HookScriptDeployer`. Must be `0755`.
- `port` — ephemeral TCP port the server is listening on, written atomically (`.tmp` + rename) by `PortFileWriter`.
- `pid` — single-instance lockfile checked by `SingleInstanceGuard` with `kill(pid, 0)`.
- `sessions.json` — dashboard snapshot written by `SessionPersistence` (1s-debounced on store changes, and on quit), so
  restarts keep sessions that won't fire another hook soon (e.g. `needsYou`). Each entry records its process's kernel
  start time (`ProcessProbe`), and launch restores only sessions whose exact process still runs; `pid <= 0` sessions are
  never saved. Launch also seeds Claude sessions from Claude Code's own `<configDir>/sessions/<pid>.json` records
  (`ClaudeSessionSeeder`: `busy` → working, `idle` → needsYou after 60s, `procStart` is UTC) for managed dirs, which
  covers a first run without a snapshot and state changes while the app was down. Restores go through
  `SessionStore.restore`, never `apply` — the state machine would reset them to `waiting`.

Hook entries are installed **into the user's Claude config directories**, not this one. `HookInstaller` edits `<configDir>/settings.json` (e.g. `~/.claude/settings.json`, `~/.claudewho-work/settings.json`) and only touches objects tagged `"_managedBy": "claude-monitor"`. `ConfigDirectoryDiscovery` auto-finds these by matching `.claude` or `.claudewho-*`.

### State machine

`App/Core/StateMachine.swift` is a pure function — keep it that way so the table-driven tests stay meaningful. States are `working | waiting | needsYou | finished`. `finished` is absorbing and triggers removal from the store. Unknown sessions synthesize `SessionStart` (→ `waiting`) so the tile still appears when the app launches after Claude sessions are already running.

Both providers report `PostToolUse`, which restores `working` after an answered question or a completed approved tool without replacing the user's prompt preview. Both hook scripts forward the optional `SessionStart.source`; `compact` preserves the current state, elapsed timer, and background task count (manual compaction of a waiting session must stay waiting). Tool payloads go to Python over stdin, never via the environment: large tool results exceed the OS environment-size limit.

### Codex support

Codex CLI sessions flow through the same pipeline via `scripts/codex-hook.sh` (installed to `~/.claude-monitor/codex-hook.sh`), which **normalizes** Codex events into the existing closed vocabulary before POSTing: `PermissionRequest` becomes `Notification` with `notification_type=permission_prompt`, so `StateMachine` and `PushNotifier` have zero Codex-specific code. Session IDs are namespaced `codex:<uuid>` in the script (Claude IDs stay raw — no migration), and the payload carries `provider: "codex"`; `HookEvent`/`Session` decode a missing `provider` as `.claude`. The script must never write to stdout (Codex would read JSON from a `PermissionRequest` hook as an allow/deny decision). Its Python `-c` program is shell-single-quoted; use double quotes inside it.

Since Codex 0.159 the TUI is a client of a shared `codex app-server --managed-daemon` (one per `CODEX_HOME`, started by whichever session came first) and hooks run as the daemon's children, so `$PPID` is not the session: it is shared, never exits, has no tty, and carries the *first* session's environment (a stale `CHAUFFEUR_SESSION_URL` sent clicks to a closed Chauffeur session). Neither the hook payload nor the environment identifies the client, so the script resolves the one `…/codex` process with the daemon's `CODEX_HOME` and the hook's cwd; zero or several matches report `pid: 0` (never guess — a wrong pid focuses another session). No `SessionEnd` was observed when a TUI exits (the daemon keeps the thread loaded), so the sweeper's pid check is what clears those tiles; `pid: 0` tiles can stay until the app relaunches. Per-task stdio app-servers (the Codex companion plugin) report the Claude CLI that started them (`CLAUDE_PID`, kept only while that pid is gone or still a `claude` process) and otherwise `$PPID`: their broker is detached and only stopped by the Claude session's `SessionEnd`, so a session that dies without one leaves an idle app-server that would keep the tile alive. Each companion task is a one-shot thread that never sends `SessionEnd`, so when the plugin's `CODEX_COMPANION_SESSION_ID` is set the script reports its `Stop` as `SessionEnd` — otherwise a long-lived Claude session collects one Waiting tile per review; a resumed thread reappears on its next prompt. That also skips the task's "Done" push (the Claude session pushes when it consumes the result). Other stdio app-servers keep `Stop`, even when started from Claude Code.

`HookInstaller`'s `codexKind` targets `<configDir>/hooks.json` (marker files `config.toml`/`auth.json` via `ConfigDirectoryDiscovery.scanCodex`; dirs named `.codex`/`.codexwho-*`), keeps entries schema-minimal (no matcher/sidecar keys — ownership is the arg-encoded command tag only), pins `timeout: 3` on `SessionEnd` (Codex kills those hooks after 1s by default, 3s max), and backs up to `hooks.json.claude-monitor.bak` because other tools (Orca) already own `hooks.json.bak`. Foreign entries in `hooks.json` must survive install/uninstall — see `Tests/Fixtures/codex-hooks-with-foreign-entries.json`. After installation Codex requires the user to trust the hooks via `/hooks` (trust is recorded against the hook definition's hash, so changing the command string re-triggers review); the settings UI surfaces this. `scanCodex` is deliberately separate from `scan()` — Claude-only consumers must never see Codex dirs (`UsageAccountConfig.discover()` combines both on purpose, tagging each account with its provider).

### pi support

pi (the `pi` coding agent, https://github.com/earendil-works/pi) has no shell hooks; it loads TypeScript extensions from
`<agentDir>/extensions/` (default `~/.pi/agent`, overridable with `PI_CODING_AGENT_DIR`, which a GUI app can't see — such
dirs are added by hand). `scripts/pi-extension.ts` is bundled as a resource and `PiExtensionInstaller` writes it verbatim to
`<agentDir>/extensions/claude-monitor.ts` — a file the app owns outright, so there's no JSON merging or backup. Ownership and
schema come from its first line, `// claude-monitor pi-extension v<N>` (`PiExtensionInstaller.currentVersion`); a file
without that header is `modifiedExternally` and never deleted. On a build change `refreshInstalled` rewrites every copy that
carries our header, so editing the extension only needs a `CURRENT_PROJECT_VERSION` bump. pi has no trust flow for user
extensions; open sessions pick changes up on `/reload`.

The extension normalizes pi events into the closed vocabulary, like `codex-hook.sh`: `session_start` → `SessionStart`
(`source` = pi's reason), `before_agent_start` → `UserPromptSubmit`, `ui_prompt_start` → `Notification`
(`permission_prompt` for `confirm`, otherwise `elicitation_dialog`), `ui_prompt_end` → `PostToolUse` — both only while a
run is active (idle prompts come from slash commands the user just typed; reporting them would push twice), `agent_settled` (not `agent_end`, which retries/compaction/follow-ups can outlive) → `Stop`,
`session_shutdown` → `SessionEnd`. `reload` start/shutdown pairs are ignored so `/reload` doesn't reset the tile. Only
`ctx.mode === "tui"` sessions report (subagents run `pi --mode json -p`). Session ids are `pi:<id>`, `pid` is the pi node
process itself (so `kill(pid, 0)` and the Orca/Chauffeur `ps eww` lookups work), and `tty` comes from `ps -o tty=`. It runs
inside pi's TUI, so it must never write to stdout/stderr or throw. It imports nothing from the pi package (structural
types only), so Node's own type stripping can load it: `PiExtensionScriptTests` runs it under `node` against a fake
`ExtensionAPI` and a real `EventServer` (skipped without node). pi has no usage monitoring.

### Hook schema versioning

`HookInstaller.currentVersion` gates the schema of the managed block in `settings.json`. Bumping it flips previously-installed directories to `.outdated`, surfacing a one-click reinstall in Settings. **When changing what the installer writes, bump this number** and make sure the comparison in `inspect(configDir:)` still only compares commands at the current version. Schema history: v1 used a flat `{command}` shape, v2 moved to Claude Code's real `{matcher, hooks: [{type, command}]}` schema (commit `989c15e`), v3 moved the managed tag *into* the command string as `--managed-by=claude-monitor --version=3`. The arg-encoded tag is the load-bearing signal — some tools re-serialize `settings.json` and drop unknown sidecar keys like `_managedBy`/`_version`, which used to leave real installs looking "Not installed". `inspect` and `uninstall` identify our entries by the `.claude-monitor/hook.sh` path in the command as a fallback.

`HookInstaller` always copies `<path>/settings.json` to `settings.json.bak` before writing (single rolling backup).

Claude schema v4 and Codex schema v2 add `PostToolUse`. Older schemas missing this new event must inspect as `outdated` so `HookMaintenance` can migrate them; a missing event at the current version still means `modifiedExternally`. Bump `CURRENT_PROJECT_VERSION` when changing the bundled hooks so launch maintenance deploys the scripts and upgrades already-managed directories. Codex requires `/hooks` review after its hook definitions change; do not bypass its trust flow.

### Terminal dispatch

Click handling goes through `App/Core/Terminal/CompositeTerminalBridge.swift`,
which fans `focus(tty:expectedPid:)` out across a list of `TerminalProvider`s
in registry order (`TerminalRegistry.all`). The first provider that reports
`.focused` wins.

The composite owns two guards that used to live in `TerminalBridge`:

1. `NSWorkspace.runningApplications` — skip providers whose app isn't running.
2. `kill(expectedPid, 0)` with ESRCH — short-circuit when the Claude process is
   truly gone (macOS recycles `/dev/ttysNNN` when tabs close).

`AppleTerminalProvider` and `ITerm2Provider` are thin AppleScript wrappers.
The third guard — matching on `tty` inside the AppleScript — is per-provider
because Terminal.app puts `tty` on tabs while iTerm2 puts it on sessions.

`OrcaProvider` (Orca, https://onorca.dev) has no AppleScript path. Orca exports
`TERM_PROGRAM=Orca` and `ORCA_TERMINAL_HANDLE` into every pty; the provider
reads the Claude process's environment via `ps eww -p <pid>`, then runs the
bundled CLI (`Orca.app/Contents/Resources/bin/orca terminal switch --terminal
<handle>`) and activates the app itself — the CLI selects the tab but never
raises the window. If the handle is stale (Orca restart) it still activates the
app and returns `.focused`, because the env already proved no other provider
can match.

`ChauffeurProvider` (Chauffeur, bundle id `dev.cliq.chauffeur`, debug builds
`dev.cliq.chauffeur.debug`) also has no AppleScript path and no tty mapping —
sessions run in private tmux panes, so `TERM_PROGRAM` is `tmux`. Chauffeur
exports `CHAUFFEUR_SESSION_URL` (a `chauffeur://session/<project>/<session>`
deep link; `chauffeur-debug://` in debug builds) into every process it launches.
The provider reads it via `ps eww`, accepts only those two schemes with host
`session`, and opens the URL verbatim with `NSWorkspace` — never rebuild it
from `CHAUFFEUR_SESSION_ID`. Opening the link launches Chauffeur if needed and
focuses the session, so the provider declares `launchesOnFocus` (a
`TerminalProvider` requirement defaulting to `false`) and the composite
consults it even while the app is closed. It sits first in `TerminalRegistry.all`
so Chauffeur-hosted sessions never fall through to tty scanning.
`IntegrationTests/ChauffeurProviderIntegrationTests` drives the real provider and
the real registry against a live Chauffeur-hosted agent process (run with
`TEST_RUNNER_RUN_TERMINAL_INTEGRATION=1`, optionally `TEST_RUNNER_CHAUFFEUR_TEST_PID`);
note `ps eww` cannot read a zsh login shell's environment, only the agent
process itself, so target the `claude`/`codex` pid.

User-disabled terminals come from `preferences.disabledTerminalBundleIDs`
(Settings: "Terminal applications" section). Disabled-list semantics mean the
default empty set opts every installed terminal in.

Unit tests drive the composite with `FakeTerminalProvider`. Real AppleScript
integration tests for each provider run only under `make test-integration`.

### SwiftUI layout

The grid is a **custom SwiftUI `Layout`** (`VerticalFirstGridLayout`), not `LazyVGrid` — tiles flow column-major (top-to-bottom then wrap right), which `LazyVGrid` can't do. Don't replace it with a stock grid.

The dashboard uses a single 1 Hz `Timer.publish` in `DashboardView` to drive all tile elapsed-time labels. Don't add per-tile timers.

## Conventions particular to this repo

- `scripts/hook.sh` is a **build resource** (see `project.yml`) for both the app and the test bundle — `HookScriptDeployer` finds it via `Bundle.main` first, then falls back to the test bundle. Don't inline its contents into Swift; edit the file.
- Set `CLAUDE_MONITOR_SKIP_ONBOARDING=1` in a scheme's environment (or `launchEnvironment`) to skip the first-run sheet in UI tests.
- Hardened runtime is **off** by default (fast local iteration; no TCC prompt on every fresh build). The release workflow (`.github/workflows/release.yml`) overrides `ENABLE_HARDENED_RUNTIME=YES` for notarization. Apple-event access to Terminal.app is plumbed through `App/ClaudeMonitor.entitlements` (`com.apple.security.automation.apple-events`) so the hardened-runtime build still works; new entitlements must be added there. Signing identity is configured via `Configuration/LocalSigning.xcconfig` (gitignored).
- Fixture JSON for `HookInstallerTests` lives at `Tests/Fixtures/` and is bundled into the test target.
