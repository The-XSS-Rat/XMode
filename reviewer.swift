// X mode — AI reviewer: local, zero-token watcher. It reads only the frontmost app and the
// active Chrome tab's URL/title (no screenshots, nothing leaves the Mac) and raises
// macOS notifications from the rules in ~/Library/Application Support/XMode/reviewer.json.
import Cocoa
import UserNotifications

struct TabRule: Codable {
    var name: String
    var enabled: Bool
    var urlContains: [String]
    var message: String
    var cooldownMinutes: Int
    /// Rule stays silent if a tab/document whose title contains one of these was read recently.
    var unlessRecentlyViewed: [String]?
}
struct MonthlyReminder: Codable { var day: Int; var title: String; var detail: String }

struct ReviewerConfig: Codable {
    var enabled = false
    var pollSeconds = 20
    var viewedWindowHours = 3
    var viewedMinSeconds = 20
    var reminderHour = 9
    var claudeCodeSessionWarnMB = 4
    var rules: [TabRule] = [
        TabRule(name: "CV not read before applying", enabled: true,
                urlContains: ["linkedin.com/jobs", "easy-apply", "/apply", "greenhouse.io", "lever.co",
                              "workable.com", "smartrecruiters.com", "myworkdayjobs.com", "recruitee.com",
                              "prounity", "connecting-expertise", "freelancenetwork.be"],
                message: "This looks like a job application. You have not had your CV open in the last 3 hours — read it before you send it.",
                cooldownMinutes: 30, unlessRecentlyViewed: ["CV", "resume", "curriculum"]),
        TabRule(name: "CV mail check (Gmail compose) — off by default, fires on every compose", enabled: false,
                urlContains: ["mail.google.com/mail/u/0/#inbox?compose", "compose=new"],
                message: "If this mail carries your CV: open and read the attachment first.",
                cooldownMinutes: 240, unlessRecentlyViewed: ["CV", "resume", "curriculum"]),
    ]
    var monthly: [MonthlyReminder] = [
        MonthlyReminder(day: 1, title: "Submit timesheets for QA clients",
                        detail: "New month: submit last month's timesheets. Mark done in the X mode menu."),
        MonthlyReminder(day: 1, title: "Send monthly invoices",
                        detail: "New month: send the invoices for last month. Mark done in the X mode menu."),
    ]
}
struct ReviewerState: Codable {
    var done: [String] = []
    var lastFired: [String: Date] = [:]
}

final class Reviewer: NSObject, UNUserNotificationCenterDelegate {
    var cfg: ReviewerConfig
    var st: ReviewerState
    let engine: Engine
    private var timer: Timer?
    private var viewed: [String: (seconds: Double, last: Date)] = [:]
    private var ticks = 0
    var dry: [String]? = nil   // when non-nil, notifications are collected instead of shown

    init(engine: Engine) {
        self.engine = engine
        if let c = Store.load("reviewer.json", as: ReviewerConfig.self) { cfg = c }
        else {
            cfg = ReviewerConfig()
            if !FileManager.default.fileExists(atPath: Store.url("reviewer.json").path) { Store.save(cfg, "reviewer.json") }
        }
        if let saved = Store.load("reviewer-state.json", as: ReviewerState.self) { st = saved }
        else {
            // First run: the current month counts as handled, reminders start with the next one.
            st = ReviewerState()
            st.done = cfg.monthly.map { Reviewer.monthKey($0, Date()) }
            Store.save(st, "reviewer-state.json")
        }
    }

    func start() {
        UNUserNotificationCenter.current().delegate = self
        apply()
    }
    func setEnabled(_ on: Bool) {
        cfg.enabled = on
        Store.save(cfg, "reviewer.json")
        if on {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        apply()
    }
    private func apply() {
        timer?.invalidate(); timer = nil
        guard cfg.enabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(10, cfg.pollSeconds)), repeats: true) { [weak self] _ in
            self?.tick()
        }
        tick()
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    private func notify(_ key: String, _ title: String, _ body: String, cooldownMinutes: Int) {
        if let last = st.lastFired[key], Date().timeIntervalSince(last) < Double(cooldownMinutes) * 60 { return }
        if dry != nil { dry!.append("\(title): \(body)"); return }
        st.lastFired[key] = Date()
        Store.save(st, "reviewer-state.json")
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key + "-\(Int(Date().timeIntervalSince1970))",
                                                                     content: c, trigger: nil))
    }

    // MARK: Monthly reminders

    private static func monthKey(_ r: MonthlyReminder, _ now: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month], from: now)
        return "\(c.year!)-\(c.month!)|\(r.title)"
    }
    func pendingMonthly(now: Date = Date()) -> [(key: String, title: String)] {
        let day = Calendar.current.component(.day, from: now)
        return cfg.monthly.filter { day >= $0.day }.map { (Reviewer.monthKey($0, now), $0.title) }.filter { !st.done.contains($0.0) }
    }
    func markDone(_ key: String) {
        st.done.append(key)
        st.done = Array(st.done.suffix(48))
        Store.save(st, "reviewer-state.json")
    }

    // MARK: Tick

    func tick(now: Date = Date(), fakeURL: String? = nil, fakeTitle: String? = nil) {
        guard engine.state.mode != .presentation else { return }   // never interrupt a presentation
        ticks += 1
        var url = fakeURL ?? "", title = fakeTitle ?? ""
        if fakeURL == nil, let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            if front == chromeID {
                let r = runAppleScript("tell application id \"\(chromeID)\" to return (URL of active tab of front window) & linefeed & (title of active tab of front window)")
                let parts = (r.out ?? "").split(separator: "\n", maxSplits: 1).map(String.init)
                url = parts.first ?? ""; title = parts.count > 1 ? parts[1] : ""
            } else if front == "com.apple.Preview" {
                title = runAppleScript("tell application id \"com.apple.Preview\" to return name of front document").out ?? ""
            }
        }

        // Track what has actually been on screen (e.g. the CV) and for how long.
        let hay = title + " " + url
        for kw in Set(cfg.rules.flatMap { $0.unlessRecentlyViewed ?? [] }) {
            let hit = kw == kw.uppercased() ? hay.contains(kw) : hay.localizedCaseInsensitiveContains(kw)
            guard hit else { continue }
            var v = viewed[kw] ?? (0, now)
            if now.timeIntervalSince(v.last) > Double(cfg.viewedWindowHours) * 3600 { v.seconds = 0 }
            v.seconds += Double(cfg.pollSeconds); v.last = now
            viewed[kw] = v
        }
        func recentlyViewed(_ kws: [String]) -> Bool {
            kws.contains { kw in
                guard let v = viewed[kw] else { return false }
                return v.seconds >= Double(cfg.viewedMinSeconds) && now.timeIntervalSince(v.last) < Double(cfg.viewedWindowHours) * 3600
            }
        }

        for rule in cfg.rules where rule.enabled && !url.isEmpty {
            guard rule.urlContains.contains(where: { url.localizedCaseInsensitiveContains($0) }) else { continue }
            if let kws = rule.unlessRecentlyViewed, recentlyViewed(kws) { continue }
            notify("rule|" + rule.name, "X mode reviewer", rule.message, cooldownMinutes: rule.cooldownMinutes)
        }

        // Monthly admin: once a day from the due day until marked done.
        if Calendar.current.component(.hour, from: now) >= cfg.reminderHour {
            for r in cfg.monthly where Calendar.current.component(.day, from: now) >= r.day {
                let key = Reviewer.monthKey(r, now)
                if !st.done.contains(key) { notify("monthly|" + key, r.title, r.detail, cooldownMinutes: 20 * 60) }
            }
        }

        // Token saving: a Claude Code session that keeps growing resends its whole context every turn.
        if ticks % 15 == 1 || dry != nil { checkClaudeCodeSessions(now) }
    }

    private func checkClaudeCodeSessions(_ now: Date) {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let projects = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for p in projects {
            let files = (try? FileManager.default.contentsOfDirectory(at: p, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
            for f in files where f.pathExtension == "jsonl" {
                guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = v.fileSize, let mod = v.contentModificationDate,
                      now.timeIntervalSince(mod) < 600, size > cfg.claudeCodeSessionWarnMB * 1_048_576 else { continue }
                notify("tokens|" + f.lastPathComponent, "Token saver",
                       "An active Claude Code session in \(p.lastPathComponent.suffix(40)) has grown to \(size / 1_048_576) MB. Run /compact or start a fresh session — every turn resends that history.",
                       cooldownMinutes: 120)
            }
        }
    }
}
