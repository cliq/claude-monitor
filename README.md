<p align="center">
  <img src="docs/images/app-icon.png" alt="Claude Monitor app icon" width="160" />
</p>

# Claude Monitor

A native macOS menu-bar app that shows the live state of every Claude Code, OpenAI Codex CLI and pi coding agent session on your machine as a small grid of colored tiles. Leave it on your aux display and glance over when something needs you.

Each tile represents one session and is one of five states:

| State | Color | Meaning |
|---|---|---|
| Working | blue | Claude is doing work (between `UserPromptSubmit` and `Stop`) |
| Working (background) | dimmed blue | Claude's turn ended but background tasks are still running — the tile shows the count (e.g. `Working · 2 tasks`) and no "waiting" push is sent until they finish |
| Waiting | amber | Claude finished — ball is in your court |
| Needs you | red | Claude is blocked on a permission prompt |
| Finished | grey | Session ended; tile auto-removes shortly after |

<p align="center">
  <img src="docs/images/dashboard-states.png" alt="Three Claude Monitor tiles showing Working, Needs you, and Waiting states" width="227" />
</p>

Clicking a tile brings its Terminal.app, iTerm2, [Orca](https://onorca.dev), or [Chauffeur](https://github.com/cliq/chauffeur) session to the front.

The dashboard and the usage panel float above other windows by default; turn off **Keep dashboard and usage panel above other windows** in Settings → Appearance to let other windows cover them.

Tiles appear in the order the monitor first saw their sessions. Set **Session order** to **Recently idle first** in Settings → Appearance to keep working sessions on top and list idle ones by their tile's timer, shortest first, so the stalest sink to the bottom.

## How it works

1. The app writes a hook script to `~/.claude-monitor/hook.sh` and registers it for six Claude Code hooks (`SessionStart`, `UserPromptSubmit`, `PostToolUse`, `Stop`, `Notification`, `SessionEnd`) in the selected `settings.json` files.
2. When Claude Code fires a hook, the script POSTs an enriched event (session id, tty, pid, cwd) to a local HTTP server the app is running on `127.0.0.1`.
3. The app maps each event through a state machine and updates the tile.
   While a Claude session has background tasks, the app also checks its local transcript every five seconds for task completion or cancellation records. This clears stale task counts even when cancelling a task does not fire another hook.
4. Clicking a tile asks each enabled terminal provider to focus the hosting tab; the first match wins. Terminal.app and iTerm2 are driven over AppleScript by `tty`; Orca is driven through its bundled CLI using the terminal handle found in the session's environment; Chauffeur is driven by opening the `chauffeur://session/…` deep link it exports into the session's environment, which also launches the app if it is closed.

Hook failures always exit 0 — if the app is not running, Claude is unaffected.

Restarting or updating the app keeps your tiles: the dashboard is saved to `~/.claude-monitor/sessions.json` and restored at launch for every session whose process is still running, with its state and timer intact. Claude sessions are also rebuilt from Claude Code's own session records, so they reappear even after the app was closed for a while.

Only hook entries tagged with `--managed-by=claude-monitor` in the command are touched by the installer; your own hooks are left alone, and a rolling `settings.json.bak` is kept before every write.

Codex sessions work the same way: the app installs a second hook script into each Codex directory's `hooks.json`. After installing, run `/hooks` inside Codex once to trust the new entries — Codex will not run them until you do.

pi sessions report through a small extension the app writes to `~/.pi/agent/extensions/claude-monitor.ts`. New pi sessions pick it up automatically; run `/reload` in sessions that were already open. pi has no built-in permission prompts, so a pi tile only turns "needs you" when an extension asks you something mid-run. Usage limits aren't tracked for pi.

## Multiple configurations

Claude Monitor is built around the idea that you may run several Claude Code configurations side by side — for example one per client or per workspace. It auto-discovers `~/.claude` and any `~/.claudewho-*` directory that contains a `settings.json`, and lets you install or uninstall hooks into each one independently from Settings. The same goes for Codex: it finds `~/.codex` and any `~/.codexwho-*` directory, and you can add other locations by hand. Sessions from every managed directory land in the same dashboard.

If you juggle multiple Claude configs, pair it with [claudewho](https://github.com/frisble/claudewho) — the `~/.claudewho-*` layout Claude Monitor discovers is the one `claudewho` creates.

## Push notifications (optional)

Get a phone push every time a session needs your attention or finishes via [Prowl](https://www.prowlapp.com/). Enable it in **Settings → Push Notifications**, paste your Prowl API key, and click **Test** to verify.

## Usage limits (optional)

Claude Monitor can also show your **usage limits** — the 5-hour session window, the weekly limit, and the weekly Opus limit for every Claude Code account it finds, plus rate-limit windows and monthly spend allowances for OpenAI Codex accounts, and plan quotas for Kimi Code, ZCode (Z.ai Coding Plan), OpenCode Go and Antigravity CLI logins. Enable it in **Settings → Usage** and pick the accounts you want to track.

<p align="center">
  <img src="docs/images/usage-panel.png" alt="Claude Usage panel showing session, weekly, and Fable limits for three accounts" width="440" />
</p>

For Claude accounts the app reads each account's OAuth token from the Keychain (the same credentials Claude Code stores) and polls `https://api.anthropic.com/api/oauth/usage` every 180 seconds. Refreshed tokens are written back, so tracking an account here keeps it logged in — it never signs you out of Claude Code.

For Codex accounts (`~/.codex` and `~/.codexwho-*`) the app asks the Codex CLI itself via a short-lived `codex app-server` process — it never reads, refreshes, or copies Codex credentials. This requires the `codex` CLI on your machine and a ChatGPT sign-in (API-key logins are billed separately and expose no plan limits).

For Kimi Code (`~/.kimi-code`) the app uses the OAuth login the Kimi Code CLI stores there and shows the 5-hour, weekly (on plans that have one) and monthly limits plus your membership level. Kimi's tokens expire every 15 minutes, so the app refreshes them using the CLI's own file lock and writes them back — Kimi stays logged in, and if a login is rejected the app only tells you to run `kimi login`, it never signs you out.

For ZCode (`~/.zcode`, Z.ai's desktop coding agent) the app decrypts the Z.ai Coding Plan key that ZCode stores and shows the 5-hour and weekly quotas, the monthly tool-call allowance when your plan has one, the plan name with its renewal date, and any unused quota resets you've been granted. It only reads ZCode's files and never uses a reset for you. Only Z.ai individual Coding Plans are supported (not team, start or BigModel plans).

For OpenCode Go (`~/.local/share/opencode/auth.json`) the app reads the key OpenCode stores and shows the 5-hour, weekly and monthly limits as percentages, which is all the usage endpoint reports — no dollar amounts or per-model split, and Go Plus and Go Teams also show as `GO`. It only reads OpenCode's files, and the endpoint isn't in OpenCode's public docs, so it could change.

For the Antigravity CLI (`agy`, found via `~/.gemini/antigravity-cli`) the app uses the Google login `agy` keeps in the Keychain and shows the 5-hour and weekly limits for each model group Antigravity's Models & Usage screen lists (Gemini models, and Claude and GPT models), plus your Google AI plan. Access tokens last an hour, so when `agy` hasn't renewed one the app renews it itself, in memory only — the Keychain item is never written, and Google doesn't rotate the refresh token, so `agy` stays logged in. The quota endpoint is Antigravity's private API, so it could change. Only the CLI's login is read, not the Antigravity IDE's.

Kimi, ZCode, OpenCode and Antigravity sessions don't get dashboard tiles — they only appear in the usage panel.

Toggle **Open Usage Panel** from the menu bar for a live dashboard of all accounts with reset countdowns. If it takes too much room, **Settings → Usage → Compact layout** collapses each account to a single row.

The same data is served on your LAN as flat JSON (`GET http://<mac>:8737/usage`, port configurable) so an external display can render it — see below. The **Widget · ESP32** checkmarks in Settings → Usage pick which accounts go to the widget and the LAN feed; the in-app panel always shows every polled account.

## iPhone app (optional)

`iOS/` holds an iPhone/iPad app (scheme `ClaudeMonitorMobile`) that shows the same usage panel, read from the Mac over your LAN. With **Serve usage to external displays** on, the Mac advertises itself over Bonjour and the app lists it under *Choose Mac*; you can also type the Mac's address. The phone shows every polled account, not just the Widget · ESP32 selection. Its Home Screen widget (small, medium, large) shows the Widget · ESP32 selection, fetching from the Mac on WidgetKit's refresh schedule and falling back to the last snapshot when you're away from home. The widget can also be pinned to one account from the app's toolbar, and its up/down arrows step through every account the app lists.

## ESP32 desk panel (optional)

<p align="center">
  <img src="docs/images/esp32-panel.jpg" alt="ESP32 desk panel showing Claude usage limits for three accounts" width="440" />
</p>

`firmware/` holds an always-on desk display that renders the same usage limits over WiFi. It targets the **Guition ESP32-S3-4848S040** — a 4" 480×480 IPS panel (ST7701S RGB) with an ESP32-S3 and PSRAM. It polls the macOS app's usage endpoint every 60 s and shows each account's three limits, with a mascot animation when a limit resets.

Enable the usage bridge in the app (**Settings → Usage**), then build and flash with [PlatformIO](https://platformio.org):

```sh
cd firmware
cp include/secrets.h.example include/secrets.h   # set WiFi + your Mac's http://<ip>:8737/usage
make flash        # build + upload over USB
make monitor      # serial console at 115200 baud
```

`make build` compiles without uploading. The panel firmware is a self-contained PlatformIO project — the LVGL, Arduino_GFX, and ArduinoJson dependencies are resolved on first build. The mascot animations ship as a pre-generated header (`src/mascot_gifs.h`); the pipeline that produces them is not included here.

## Requirements

- macOS 14 or later
- [Terminal.app](https://support.apple.com/guide/terminal/welcome/mac), [iTerm2](https://iterm2.com), [Orca](https://onorca.dev), or [Chauffeur](https://github.com/cliq/chauffeur)
- [Claude Code CLI](https://docs.claude.com/en/docs/claude-code), [OpenAI Codex CLI](https://developers.openai.com/codex/cli/) and/or [pi](https://github.com/earendil-works/pi)
- Optional, for usage limits only: [Kimi Code CLI](https://www.kimi.com/code/docs/en/), the ZCode app, [OpenCode](https://opencode.ai) with an OpenCode Go key and/or the [Antigravity](https://antigravity.google) CLI (`agy`)

## Install

### Option A — download the signed DMG

Grab `ClaudeMonitor.dmg` from the [latest release](https://github.com/cliq/claude-monitor/releases/latest), open it, and drag `ClaudeMonitor.app` to `/Applications`. The build is signed with a Developer ID and notarized by Apple, so Gatekeeper won't warn you.

### Option B — build from source

Requires [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
make install
```

This builds a Release with ad-hoc signing, quits any running copy, replaces `/Applications/ClaudeMonitor.app`, and relaunches it.

### First launch

On first launch, the app asks which of your Claude config directories (`~/.claude`, any `~/.claudewho-*`) to install hooks into. Install hooks in the directories you use — nothing shows up in the dashboard until at least one is installed. Codex directories (`~/.codex`, any `~/.codexwho-*`) can be set up the same way in **Settings → Directories**; remember to trust the hooks with `/hooks` inside Codex afterwards.

## Uninstalling

1. In the app, go to Settings and click **Uninstall** next to each managed directory. This removes the hook entries from its `settings.json` (Claude) or `hooks.json` (Codex), or deletes `extensions/claude-monitor.ts` (pi).
2. Quit the app.
3. Remove `~/.claude-monitor/` to clean up the runtime files.
4. Remove `/Applications/ClaudeMonitor.app`.

## License

[MIT](LICENSE) © [Cliq Consulting LLC](https://www.cliqconsulting.com)
