// X mode — Workspace tab watcher: tells Wesley when an Alignerr workspace tab (taiga.ant.dev)
// finishes. Those tabs show a tree icon with a blue dot while a run is going and a green
// check when it is done. Chrome keeps the current icon of every page in the profile's
// "Favicons" database, so this reads a copy of that file every few seconds: no Automation
// permission, no JavaScript in the page, nothing is sent anywhere.
//
// A page that was seen with the blue dot and now has the green check gets one sticky toast
// (through Task alerts) and a line in the menu. Pages first seen already finished are ignored.
// Settings: ~/Library/Application Support/XMode/tabwatch.json
import Cocoa
import SQLite3

struct TabWatchConfig: Codable {
    var enabled = true
    var checkSeconds = 20
    /// A page counts as a workspace tab when its URL contains one of these.
    var urlContains = ["taiga.ant.dev/worlds/"]
}

struct FinishedTab: Codable {
    var title: String
    var url: String
    var at: Double
}

struct TabWatchState: Codable {
    var running: [String: Double] = [:]     // page URL → first seen with the blue dot (epoch)
    var recent: [FinishedTab] = []          // newest first, for the menu
}

enum TabIcon { case running, done, other }

final class TabWatch {
    private(set) var cfg = TabWatchConfig()
    private(set) var st = TabWatchState()
    private(set) var lastError: String?
    private(set) var lastCheck: Date?
    var onChange: (() -> Void)?
    /// Called on the main thread for every tab that finished.
    var onFinished: ((FinishedTab) -> Void)?
    private var timer: Timer?
    private var busy = false
    private var iconCache: [String: TabIcon] = [:]
    private let queue = DispatchQueue(label: "xmode.tabwatch")
    private let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xmode-tabwatch")

    init() {
        if let c = Store.load("tabwatch.json", as: TabWatchConfig.self) { cfg = c } else { Store.save(cfg, "tabwatch.json") }
        st = Store.load("tabwatch-state.json", as: TabWatchState.self) ?? TabWatchState()
    }

    func setEnabled(_ on: Bool) { cfg.enabled = on; Store.save(cfg, "tabwatch.json"); start() }

    func start() {
        timer?.invalidate(); timer = nil
        guard cfg.enabled else { onChange?(); return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(5, cfg.checkSeconds)), repeats: true) { [weak self] _ in self?.tick() }
    }

    var statusLine: String {
        if !cfg.enabled { return "Off" }
        if let e = lastError { return "Problem: \(e)" }
        guard let d = lastCheck else { return "Starting…" }
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let n = st.running.count
        return "Last check \(f.string(from: d)) · \(n) run\(n == 1 ? "" : "s") being followed"
    }

    func tick() {
        if busy { return }
        busy = true
        let patterns = cfg.urlContains
        queue.async { [weak self] in
            guard let self = self else { return }
            let (rows, err) = self.readIcons(patterns)
            // classify off the main thread (decodes small PNGs)
            var states: [String: TabIcon] = [:]
            for (page, icon) in rows { states[page] = self.classify(icon) }
            DispatchQueue.main.async { self.apply(states, err) }
        }
    }

    private func apply(_ states: [String: TabIcon], _ err: String?) {
        busy = false
        lastCheck = Date()
        lastError = err
        guard err == nil else { onChange?(); return }
        var changed = false
        var finished: [String] = []
        let now = Date().timeIntervalSince1970
        for (page, icon) in states {
            switch icon {
            case .running:
                if st.running[page] == nil { st.running[page] = now; changed = true }
            case .done:
                if st.running[page] != nil { st.running[page] = nil; changed = true; finished.append(page) }
            case .other:
                break   // plain icon while the page reloads: keep following it
            }
        }
        // a followed page that Chrome no longer knows (history cleared) can never finish
        for page in st.running.keys where states[page] == nil { st.running[page] = nil; changed = true }
        if !finished.isEmpty {
            let titles = readTitles(finished)
            for page in finished {
                let f = FinishedTab(title: titles[page] ?? "Workspace tab", url: page, at: now)
                st.recent.insert(f, at: 0)
                onFinished?(f)
            }
            st.recent = Array(st.recent.prefix(8))
        }
        if changed { Store.save(st, "tabwatch-state.json") }
        onChange?()
    }

    // MARK: Chrome profile databases (always a private copy, never the live file)

    private func chromeProfiles() -> [URL] {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
        return ((try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("Favicons").path) }
    }

    /// Copies `name` (and its rollback journal) out of a profile and opens the copy.
    private func openCopy(_ profile: URL, _ name: String) -> OpaquePointer? {
        let fm = FileManager.default
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let dst = tmp.appendingPathComponent(name + ".db")
        for suffix in ["", "-journal"] {
            let d = URL(fileURLWithPath: dst.path + suffix)
            try? fm.removeItem(at: d)
            let s = profile.appendingPathComponent(name + suffix)
            if suffix.isEmpty {
                guard (try? fm.copyItem(at: s, to: d)) != nil else { return nil }
            } else if let size = (try? fm.attributesOfItem(atPath: s.path))?[.size] as? Int, size > 0 {
                try? fm.copyItem(at: s, to: d)
            }
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dst.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        sqlite3_busy_timeout(db, 500)
        return db
    }

    private func query(_ db: OpaquePointer?, _ sql: String, _ args: [String], _ row: (OpaquePointer) -> Void) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return false }
        defer { sqlite3_finalize(s) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() { sqlite3_bind_text(s, Int32(i + 1), a, -1, transient) }
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_ROW { row(s) } else { return rc == SQLITE_DONE }
        }
    }

    /// (page URL, icon URL) for every workspace page, newest mapping last.
    private func readIcons(_ patterns: [String]) -> ([(String, String)], String?) {
        let profiles = chromeProfiles()
        if profiles.isEmpty { return ([], "no Chrome profile found") }
        guard !patterns.isEmpty else { return ([], nil) }
        var out: [(String, String)] = []
        var failed = 0
        let cond = patterns.map { _ in "instr(m.page_url, ?) > 0" }.joined(separator: " OR ")
        let sql = "SELECT m.page_url, f.url FROM icon_mapping m JOIN favicons f ON f.id = m.icon_id WHERE \(cond) ORDER BY m.id"
        for p in profiles {
            guard let db = openCopy(p, "Favicons") else { failed += 1; continue }
            let ok = query(db, sql, patterns) { s in
                if let a = sqlite3_column_text(s, 0), let b = sqlite3_column_text(s, 1) {
                    out.append((String(cString: a), String(cString: b)))
                }
            }
            sqlite3_close(db)
            if !ok { failed += 1 }
        }
        try? FileManager.default.removeItem(at: tmp)
        return (out, failed == profiles.count ? "could not read Chrome's icon store" : nil)
    }

    private func readTitles(_ pages: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for p in chromeProfiles() {
            guard let db = openCopy(p, "History") else { continue }
            for page in pages where out[page] == nil {
                _ = query(db, "SELECT title FROM urls WHERE url = ? LIMIT 1", [page]) { s in
                    if let t = sqlite3_column_text(s, 0) {
                        let title = String(cString: t)
                        if !title.isEmpty { out[page] = title }
                    }
                }
            }
            sqlite3_close(db)
        }
        try? FileManager.default.removeItem(at: tmp)
        return out
    }

    // MARK: icon → state

    private func classify(_ iconURL: String) -> TabIcon {
        if let c = iconCache[iconURL] { return c }
        var result = TabIcon.other
        if iconURL.hasPrefix("data:image/"), let comma = iconURL.firstIndex(of: ","),
           let data = Data(base64Encoded: String(iconURL[iconURL.index(after: comma)...])) {
            result = TabWatch.classify(png: data)
        }
        iconCache[iconURL] = result
        return result
    }

    /// Blue badge = a run is going, bright green check = done, neither = plain icon.
    static func classify(png: Data) -> TabIcon {
        let (blue, green) = badgePixels(png)
        if blue >= 0.03 { return .running }
        if green >= 0.03 { return .done }
        return .other
    }

    /// Share of the icon's pixels that are badge-blue and check-green (the tree's own green is darker).
    static func badgePixels(_ png: Data) -> (blue: Double, green: Double) {
        guard let rep = NSBitmapImageRep(data: png), rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return (0, 0) }
        var blue = 0, green = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.8 else { continue }
                let r = c.redComponent, g = c.greenComponent, b = c.blueComponent
                if b > 0.75 && b - r > 0.25 && b > g { blue += 1 }
                if g > 0.62 && g - r > 0.35 && g - b > 0.2 { green += 1 }
            }
        }
        let total = Double(rep.pixelsWide * rep.pixelsHigh)
        return (Double(blue) / total, Double(green) / total)
    }
}
