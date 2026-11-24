import Foundation

enum ConfigDirectoryDiscovery {
    /// Returns all directories under `home` whose name is `.claude` or `.claudewho-*`
    /// AND which contain a `settings.json`.
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home, names: { $0 == ".claude" || $0.hasPrefix(".claudewho-") },
             markerFiles: ["settings.json"])
    }

    /// Returns all directories under `home` whose name is `.codex` or `.codexwho-*`
    /// AND which look like a Codex home (`config.toml` or `auth.json` inside — Codex
    /// dirs have no settings.json). Kept separate from `scan()` on purpose: Claude-only
    /// consumers such as `UsageAccountConfig` must never see Codex directories.
    static func scanCodex(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home, names: { $0 == ".codex" || $0.hasPrefix(".codexwho-") },
             markerFiles: ["config.toml", "auth.json"])
    }

    /// Returns pi's agent directory (`~/.pi/agent`) when it exists and holds any of
    /// pi's config files. A custom `PI_CODING_AGENT_DIR` is invisible to a GUI app,
    /// so such directories are added by hand. Kept separate from `scan()` like
    /// `scanCodex()`.
    static func scanPi(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home.appendingPathComponent(".pi"), names: { $0 == "agent" },
             markerFiles: ["settings.json", "auth.json", "models.json"])
    }

    /// Returns Kimi Code CLI's home (`~/.kimi-code`) when it holds a config or
    /// stored OAuth credentials. A custom `KIMI_CODE_HOME` is invisible to a GUI
    /// app. Usage-only, kept separate from `scan()` like `scanCodex()`.
    static func scanKimi(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home, names: { $0 == ".kimi-code" },
             markerFiles: ["credentials", "config.toml"])
    }

    /// Returns ZCode's data directory (`~/.zcode`) when it holds the desktop app's
    /// credential store. Usage-only, kept separate from `scan()` like `scanCodex()`.
    static func scanZCode(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home, names: { $0 == ".zcode" },
             markerFiles: ["v2/credentials.json"])
    }

    /// Returns OpenCode's data directory (`~/.local/share/opencode`) when its
    /// `auth.json` holds an OpenCode Go key, so OpenCode users without Go don't get
    /// a permanently failing row. A custom `XDG_DATA_HOME` is invisible to a GUI app.
    /// Usage-only, kept separate from `scan()` like `scanCodex()`.
    static func scanOpenCode(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home.appendingPathComponent(".local/share"), names: { $0 == "opencode" },
             markerFiles: ["auth.json"])
            .filter { dir in
                guard let data = try? Data(contentsOf: dir.appendingPathComponent("auth.json")) else { return false }
                return OpenCodeAuthFile.goAPIKey(in: data) != nil
            }
    }

    /// Returns the Antigravity CLI's (`agy`) state directory
    /// (`~/.gemini/antigravity-cli`). The login itself lives in the Keychain and
    /// isn't checked here — discovery stays a cheap filesystem scan, and a missing
    /// login surfaces as a "run agy to sign in" error on the row. The IDE's
    /// sibling `antigravity` dir is not the CLI's. Usage-only, kept separate from
    /// `scan()` like `scanCodex()`.
    static func scanAntigravity(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        scan(home: home.appendingPathComponent(".gemini"), names: { $0 == "antigravity-cli" },
             markerFiles: ["installation_id", "settings.json"])
    }

    private static func scan(home: URL, names: (String) -> Bool, markerFiles: [String]) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: home.path) else { return [] }

        return entries
            .filter(names)
            .map { home.appendingPathComponent($0) }
            .filter { dir in
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
                    return false
                }
                return markerFiles.contains { marker in
                    fm.fileExists(atPath: dir.appendingPathComponent(marker).path)
                }
            }
            .sorted { $0.path < $1.path }
    }
}
