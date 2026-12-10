import Foundation

/// How the dashboard (and the menu-bar session list that replaces it when the
/// window is hidden) orders session tiles. Display-only: `SessionStore` keeps
/// arrival order, which is what gets persisted.
enum SessionSortOrder: String, CaseIterable {
    /// Order the monitor first saw each session — the historical behavior.
    case arrival
    /// Active sessions first (arrival order), then idle sessions (`waiting`,
    /// `needsYou`) by when they entered their current state (the tile's timer),
    /// most recent first — so the stalest sessions sink to the bottom. The
    /// timer restarts on `waiting` → `needsYou`, so that hop moves a tile up once.
    case recentlyIdleFirst

    var displayName: String {
        switch self {
        case .arrival:           return "Order added"
        case .recentlyIdleFirst: return "Recently idle first"
        }
    }
}

enum SessionOrdering {
    static func sorted(_ sessions: [Session], by order: SessionSortOrder) -> [Session] {
        switch order {
        case .arrival:
            return sessions
        case .recentlyIdleFirst:
            // Tie-break on the original index so equal timestamps never shuffle.
            return sessions.enumerated().sorted { a, b in
                let aIdle = isIdle(a.element.state), bIdle = isIdle(b.element.state)
                if aIdle != bIdle { return !aIdle }
                if aIdle, a.element.enteredStateAt != b.element.enteredStateAt {
                    return a.element.enteredStateAt > b.element.enteredStateAt
                }
                return a.offset < b.offset
            }.map(\.element)
        }
    }

    private static func isIdle(_ state: SessionState) -> Bool {
        switch state {
        case .waiting, .needsYou, .finished: return true
        case .working, .backgroundWorking:   return false
        }
    }
}
