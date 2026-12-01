// X mode — Scheduled Tasks menu: a read-only status mirror of Wesley's Claude scheduled
// tasks (routines) — Rat Hunt, Rat Board, refund batch, Endless intake, Podia export,
// business pulse, morning brief, heartbeat. X mode has no API access of its own to list
// or fire these (that lives in the Claude account, not on this Mac), so this reads a
// snapshot file that Claude writes when asked to refresh it. Not live; a mirror.
import Cocoa

struct ScheduledTaskInfo: Codable, Identifiable {
    var id: String
    var name: String
    var schedule: String
    var enabled: Bool
    var nextRunAt: String?
    var lastRunAt: String?
    var lastRunStatus: String   // "succeeded" | "failed" | "unknown"
    var note: String
    var url: String?
}

struct ScheduledTasksSnapshot: Codable {
    var generatedAt: String
    var tasks: [ScheduledTaskInfo]
}

final class TasksStore {
    static let fileURL = Store.url("scheduled-tasks.json")
    private(set) var snapshot: ScheduledTasksSnapshot?

    func load() {
        guard let data = try? Data(contentsOf: Self.fileURL) else { snapshot = nil; return }
        snapshot = try? JSONDecoder().decode(ScheduledTasksSnapshot.self, from: data)
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoNoFrac: ISO8601DateFormatter = ISO8601DateFormatter()

    private static func parse(_ s: String) -> Date? {
        iso.date(from: s) ?? isoNoFrac.date(from: s)
    }

    private static let localFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE HH:mm"
        return f
    }()

    /// "Tue 07:40" in the Mac's local time zone, for a next-run timestamp.
    func whenText(_ s: String?) -> String? {
        guard let s = s, let d = Self.parse(s) else { return nil }
        return Self.localFmt.string(from: d)
    }

    /// "3h ago" / "2d ago" / "never" for a last-run timestamp.
    func ageText(_ s: String?) -> String {
        guard let s = s, let d = Self.parse(s) else { return "never run yet" }
        let mins = Int(max(0, -d.timeIntervalSinceNow / 60))
        if mins < 60 { return "\(mins)m ago" }
        let hrs = mins / 60
        if hrs < 48 { return "\(hrs)h ago" }
        return "\(hrs / 24)d ago"
    }

    func icon(_ t: ScheduledTaskInfo) -> String {
        if !t.enabled { return "⏸" }
        switch t.lastRunStatus {
        case "failed": return "⚠︎"
        case "succeeded": return "✓"
        default: return "•"
        }
    }

    var failingCount: Int { snapshot?.tasks.filter { $0.enabled && $0.lastRunStatus == "failed" }.count ?? 0 }
    var generatedAgo: String { ageText(snapshot?.generatedAt) }
}
