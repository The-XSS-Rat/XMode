// X mode — menu-bar mode switcher (Presentation/Interview, Deep work, Normal)
// Build: ./build.sh   Config + saved state: ~/Library/Application Support/XMode/
import Cocoa
import ServiceManagement

// MARK: - Model

enum Mode: String, Codable {
    case normal, deepWork, presentation
    var label: String {
        switch self {
        case .normal: return "Normal"
        case .deepWork: return "Deep work"
        case .presentation: return "Presentation / Interview"
        }
    }
}

struct AppRef: Codable, Hashable { var id: String; var name: String }
struct QuitApp: Codable, Hashable { var id: String; var name: String; var path: String }
struct SavedTab: Codable { var url: String; var title: String }
struct SavedWindow: Codable { var windowID: Int; var tabs: [SavedTab] }

struct Config: Codable {
    /// Chat / notification apps: closed in Presentation, left running in Deep work.
    var communicationApps: [AppRef] = [
        AppRef(id: "com.tinyspeck.slackmacgap", name: "Slack"),
        AppRef(id: "com.hnc.Discord", name: "Discord"),
        AppRef(id: "com.apple.MobileSMS", name: "Messages"),
        AppRef(id: "ru.keepcoder.Telegram", name: "Telegram"),
        AppRef(id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
        AppRef(id: "com.microsoft.teams2", name: "Microsoft Teams"),
        AppRef(id: "us.zoom.xos", name: "Zoom"),
        AppRef(id: "com.apple.mail", name: "Mail"),
        AppRef(id: "com.apple.FaceTime", name: "FaceTime"),
    ]
    /// Pure distractions: closed in both Presentation and Deep work.
    var distractionApps: [AppRef] = [
        AppRef(id: "com.valvesoftware.steam", name: "Steam"),
        AppRef(id: "net.runelite.launcher", name: "RuneLite"),
        AppRef(id: "com.jagex.launcher", name: "Jagex Launcher"),
        AppRef(id: "com.apple.Music", name: "Music"),
        AppRef(id: "com.apple.TV", name: "TV"),
        AppRef(id: "com.apple.news", name: "News"),
    ]
    /// RAM-heavy background apps: closed in both modes, relaunched in Normal.
    var heavyBackgroundApps: [AppRef] = [
        AppRef(id: "com.docker.docker", name: "Docker"),
    ]
    /// Bundle IDs of communication apps that stay open while presenting.
    var keepWhilePresenting: [String] = []
    /// A Chrome tab whose URL contains one of these is never closed.
    var keepTabPatterns: [String] = [
        "meet.google.com", "zoom.us/", "teams.microsoft.com", "teams.live.com",
        "docs.google.com/presentation", "whereby.com", "webex.com",
    ]
    /// Background processes (exact name) frozen with SIGSTOP and resumed in Normal.
    var freezeProcessNames: [String] = ["GoogleUpdater"]
    /// Quit the Claude desktop app so scheduled tasks can't touch this Mac.
    var pauseClaudeInPresentation = true
    var pauseClaudeInDeepWork = false
    var closeTabs = true
}

struct State: Codable {
    var mode: Mode = .normal
    var quitApps: [QuitApp] = []
    var windows: [SavedWindow] = []
    var frozen: [Int32] = []
    var dndOn = false
    var freedMB: Int? = nil
    var tabCount: Int { windows.reduce(0) { $0 + $1.tabs.count } }
}

let claudeID = "com.anthropic.claudefordesktop"
let chromeID = "com.google.Chrome"
let dndOnName = "XMode Focus On"
let dndOffName = "XMode Focus Off"

// MARK: - Storage

enum Store {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XMode")
        try? FileManager.default.createDirectory(at: d.appendingPathComponent("tab-history"),
                                                 withIntermediateDirectories: true)
        return d
    }()
    static func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
    static func load<T: Decodable>(_ name: String, as: T.Type) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    static func save<T: Encodable>(_ value: T, _ name: String) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(value) { try? data.write(to: url(name), options: .atomic) }
    }
}

// MARK: - Helpers

func availableMB() -> Int {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    let pages = Int(stats.free_count) + Int(stats.inactive_count) + Int(stats.purgeable_count)
    return pages * Int(vm_kernel_page_size) / 1_048_576
}

func runAppleScript(_ source: String) -> (out: String?, err: String?) {
    var err: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
    if let err = err {
        let code = (err[NSAppleScript.errorNumber] as? Int) ?? 0
        let msg = (err[NSAppleScript.errorMessage] as? String) ?? "AppleScript error"
        return (nil, code == -1743
            ? "Not allowed to control Chrome — enable X mode under System Settings › Privacy & Security › Automation"
            : "\(msg) (\(code))")
    }
    return (result?.stringValue ?? "", nil)
}

@discardableResult
func shell(_ path: String, _ args: [String], wait: Bool = true) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    guard wait else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

func asString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func isRunning(_ bundleID: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
}

// MARK: - Engine

final class Engine {
    var config: Config
    var state: State
    var dryRun = false
    var log: [String] = []
    var lastError: String?
    var onChange: (() -> Void)?

    init() {
        if let c = Store.load("config.json", as: Config.self) {
            config = c
        } else {
            config = Config()
            if !FileManager.default.fileExists(atPath: Store.url("config.json").path) {
                Store.save(config, "config.json")
            }
        }
        state = Store.load("state.json", as: State.self) ?? State()
    }

    func saveConfig() { Store.save(config, "config.json") }
    private func commit(_ st: State) {
        guard !dryRun else { return }
        state = st
        Store.save(st, "state.json")
    }
    private func note(_ s: String) { log.append(s) }

    var dndReady: Bool {
        let list = shell("/usr/bin/shortcuts", ["list"])
        return list.contains(dndOnName) && list.contains(dndOffName)
    }

    // MARK: Enter a focus mode

    func enter(_ mode: Mode) {
        log = []; lastError = nil
        guard mode != .normal else { restore(); return }
        let before = availableMB()
        var st = state

        // Presentation -> Deep work: give chat apps and notifications back.
        if st.mode == .presentation && mode == .deepWork {
            setDND(false, &st)
            let comm = Set(config.communicationApps.map { $0.id })
            for app in st.quitApps where comm.contains(app.id) { relaunch(app) }
            st.quitApps.removeAll { comm.contains($0.id) }
        }

        if config.closeTabs { storeTabs(mode, &st) }
        st.mode = mode
        commit(st)

        if ProcessInfo.processInfo.environment["XMODE_TABS_ONLY"] == nil {
            freeze(&st)
            if mode == .presentation { setDND(true, &st) }

            var targets = config.distractionApps + config.heavyBackgroundApps
            if mode == .presentation {
                targets += config.communicationApps.filter { !config.keepWhilePresenting.contains($0.id) }
            }
            let pauseClaude = mode == .presentation ? config.pauseClaudeInPresentation
                                                    : config.pauseClaudeInDeepWork
            if pauseClaude { targets.append(AppRef(id: claudeID, name: "Claude")) }  // last on purpose

            var running: [(AppRef, NSRunningApplication)] = []
            for t in targets {
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: t.id) {
                    running.append((t, app))
                    note("quit \(t.name)")
                    if !st.quitApps.contains(where: { $0.id == t.id }) {
                        st.quitApps.append(QuitApp(id: t.id, name: t.name, path: app.bundleURL?.path ?? ""))
                    }
                }
            }
            commit(st)  // persist the restore list before anything is closed
            if !dryRun { running.forEach { $0.1.terminate() } }
        }

        guard !dryRun else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self = self, self.state.mode == mode else { return }
            self.state.freedMB = max(0, availableMB() - before) + (self.state.freedMB ?? 0)
            Store.save(self.state, "state.json")
            self.onChange?()
        }
    }

    // MARK: Back to normal

    func restore() {
        log = []; lastError = nil
        var st = state
        restoreTabs(&st)
        for pid in st.frozen { note("resume pid \(pid)"); if !dryRun { kill(pid, SIGCONT) } }
        st.frozen = []
        setDND(false, &st)
        for app in st.quitApps { relaunch(app) }
        st.quitApps = []
        st.mode = .normal
        st.freedMB = nil
        commit(st)
    }

    private func relaunch(_ app: QuitApp) {
        note("reopen \(app.name)")
        guard !dryRun, !isRunning(app.id) else { return }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id)
            ?? URL(fileURLWithPath: app.path)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
    }

    private func freeze(_ st: inout State) {
        for name in config.freezeProcessNames {
            let pids = shell("/usr/bin/pgrep", ["-x", name]).split(separator: "\n").compactMap { Int32($0) }
            for pid in pids where !st.frozen.contains(pid) {
                note("freeze \(name) (pid \(pid))")
                if !dryRun, kill(pid, SIGSTOP) == 0 { st.frozen.append(pid) }
            }
        }
    }

    private func setDND(_ on: Bool, _ st: inout State) {
        guard on != st.dndOn else { return }
        guard dndReady else {
            if on { note("Do Not Disturb skipped — shortcuts not installed yet") }
            return
        }
        note("Do Not Disturb \(on ? "on" : "off")")
        st.dndOn = on
        if !dryRun { shell("/usr/bin/shortcuts", ["run", on ? dndOnName : dndOffName], wait: false) }
    }

    // MARK: Chrome tabs

    private func storeTabs(_ mode: Mode, _ st: inout State) {
        guard isRunning(chromeID) else { return }
        let snapshot = """
        tell application id "\(chromeID)"
            set out to ""
            set sep to (character id 9)
            repeat with w in (every window whose mode is "normal")
                set wid to id of w
                set aid to id of active tab of w
                repeat with t in tabs of w
                    set out to out & wid & sep & (id of t) & sep & ((id of t) = aid) & sep & (URL of t) & sep & (title of t) & linefeed
                end repeat
            end repeat
            return out
        end tell
        """
        let (out, err) = runAppleScript(snapshot)
        guard let out = out else { lastError = err; note("tabs: \(err ?? "failed")"); return }

        var order: [Int] = []
        var byWindow: [Int: [(id: Int, active: Bool, url: String, title: String)]] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4, let wid = Int(f[0]), let tid = Int(f[1]) else { continue }
            if byWindow[wid] == nil { order.append(wid); byWindow[wid] = [] }
            byWindow[wid]!.append((tid, f[2] == "true", f[3], f.count > 4 ? f[4] : ""))
        }

        let only = ProcessInfo.processInfo.environment["XMODE_TEST_WINDOW"].flatMap { Int($0) }
        var closing: [String] = []
        var pass: [SavedWindow] = []
        for (i, wid) in order.enumerated() {
            if let only = only, only != wid { continue }
            // Presentation keeps one visible tab (front window); Deep work keeps one per window.
            let keepActive = mode == .deepWork || i == 0 || only != nil
            var saved: [SavedTab] = []
            for t in byWindow[wid]! {
                let pinnedByPattern = config.keepTabPatterns.contains { t.url.localizedCaseInsensitiveContains($0) }
                if (t.active && keepActive) || pinnedByPattern { continue }
                if !t.url.isEmpty && !t.url.hasPrefix("chrome://newtab") {
                    saved.append(SavedTab(url: t.url, title: t.title))
                }
                closing.append("try\nclose (first tab of window id \(wid) whose id is \(t.id))\nend try")
            }
            if !saved.isEmpty { pass.append(SavedWindow(windowID: wid, tabs: saved)) }
        }
        let n = pass.reduce(0) { $0 + $1.tabs.count }
        note("store \(n) Chrome tab(s), close \(closing.count)")
        guard !dryRun, !closing.isEmpty else { return }

        for w in pass {
            if let idx = st.windows.firstIndex(where: { $0.windowID == w.windowID }) {
                st.windows[idx].tabs += w.tabs
            } else {
                st.windows.append(w)
            }
        }
        // Tabs are written to disk twice (state + dated history file) before any is closed.
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        Store.save(pass, "tab-history/\(stamp)-\(mode.rawValue).json")
        commit(st)
        let r = runAppleScript("tell application id \"\(chromeID)\"\n" + closing.joined(separator: "\n") + "\nend tell")
        if let e = r.err { lastError = e }
    }

    private func restoreTabs(_ st: inout State) {
        guard !st.windows.isEmpty else { return }
        note("reopen \(st.tabCount) Chrome tab(s)")
        guard !dryRun else { return }
        var s = "tell application id \"\(chromeID)\"\n"
        for w in st.windows where !w.tabs.isEmpty {
            let urls = w.tabs.map { asString($0.url) }
            s += "if (exists window id \(w.windowID)) then\n"
            s += "set keepId to id of active tab of window id \(w.windowID)\n"
            for u in urls { s += "tell window id \(w.windowID) to make new tab with properties {URL:\(u)}\n" }
            s += "set i to 0\nrepeat with t in tabs of window id \(w.windowID)\nset i to i + 1\n"
            s += "if (id of t) is keepId then set active tab index of window id \(w.windowID) to i\nend repeat\n"
            s += "else\nset nw to make new window\nset URL of active tab of nw to \(urls[0])\n"
            for u in urls.dropFirst() { s += "tell nw to make new tab with properties {URL:\(u)}\n" }
            s += "set active tab index of nw to 1\nend if\n"
        }
        s += "end tell"
        let r = runAppleScript(s)
        if let e = r.err {
            lastError = "Tabs not restored: \(e)"   // keep them stored so Normal can be retried
            note(lastError!)
        } else {
            st.windows = []
        }
    }
}

// MARK: - Menu bar UI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let engine = Engine()
    lazy var reviewer = Reviewer(engine: engine)
    lazy var parker = Parker(engine: engine)
    let vpnLook = VPNLook()
    let poster = PosterWindow()
    lazy var dayTracker = DayTracker(engine: engine)
    let tasksStore = TasksStore()
    let alarms = Alarms()
    let citrixWatcher = CitrixWatcher()
    let taskAlerts = TaskAlerts()
    let tabWatch = TabWatch()
    var item: NSStatusItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        engine.onChange = { [weak self] in self?.refreshIcon() }
        alarms.onChange = { [weak self] in self?.refreshIcon() }
        citrixWatcher.onChange = { [weak self] in self?.refreshIcon() }
        refreshIcon()
        reviewer.start()
        parker.start()
        vpnLook.start()
        _ = poster.store          // starts the 5-min posting/tracking tick
        dayTracker.start()
        alarms.start()
        citrixWatcher.start()
        taskAlerts.start()
        tabWatch.onFinished = { [weak self] f in
            let hm = DateFormatter(); hm.dateFormat = "HH:mm"
            self?.taskAlerts.post(IncomingTask(id: "tabwatch:\(Int(f.at)):\(f.url)", title: "Finished: " + f.title,
                                               source: "Workspace tab", detail: "Done at " + hm.string(from: Date(timeIntervalSince1970: f.at)),
                                               url: f.url))
        }
        tabWatch.start()
        setUpEditMenu()
    }

    /// Menu-bar-only (LSUIElement) apps have no app menu by default, and Cmd+V/C/X/A only work
    /// in a text field when the running app's menu bar has an Edit menu with those actions —
    /// without this, popups like Add Alarm or Set Anthropic API key only accept typed input.
    private func setUpEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    func refreshIcon() {
        guard let b = item.button else { return }
        if alarms.isRinging {
            b.image = NSImage(systemSymbolName: "alarm.fill", accessibilityDescription: "Alarm ringing")
            b.imagePosition = .imageLeading
            b.title = " ⏰ \(alarms.ringingLabel)"
            b.toolTip = "X mode — alarm ringing, go stop it"
            return
        }
        let mode = engine.state.mode
        let symbol = mode == .normal ? "x.square" : "x.square.fill"
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "X mode")
        b.imagePosition = .imageLeading
        b.title = mode == .presentation ? " LIVE" : (mode == .deepWork ? " DEEP" : "")
        b.toolTip = "X mode — \(mode.label)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if vpnLook.cfg.enabled { vpnLook.check() }
        let st = engine.state
        func add(_ title: String, _ sel: Selector?, on: Bool = false, to m: NSMenu? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            (m ?? menu).addItem(i)
            return i
        }
        if alarms.isRinging {
            let stop = add("⏰ STOP ALARM — \(alarms.ringingLabel)", #selector(stopAlarm))
            stop.attributedTitle = NSAttributedString(string: stop.title, attributes: [
                .foregroundColor: NSColor.systemRed, .font: NSFont.boldSystemFont(ofSize: 13),
            ])
            menu.addItem(.separator())
        }
        _ = add("X mode — \(st.mode.label)", nil)
        if st.mode != .normal {
            var bits: [String] = []
            if let f = st.freedMB, f > 0 { bits.append(String(format: "~%.1f GB freed", Double(f) / 1024)) }
            if st.tabCount > 0 { bits.append("\(st.tabCount) tabs stored") }
            if !st.quitApps.isEmpty { bits.append("\(st.quitApps.count) apps closed") }
            if st.dndOn { bits.append("DND on") }
            if !bits.isEmpty { _ = add(bits.joined(separator: " · "), nil) }
        }
        if let e = engine.lastError { _ = add("⚠︎ \(e)", nil) }
        menu.addItem(.separator())
        _ = add("Presentation / Interview mode", #selector(goPresentation), on: st.mode == .presentation)
        _ = add("Deep work mode", #selector(goDeepWork), on: st.mode == .deepWork)
        _ = add("Normal mode — restore everything", #selector(goNormal), on: st.mode == .normal)
        menu.addItem(.separator())

        let keep = NSMenu()
        for app in engine.config.communicationApps {
            let i = add(app.name, #selector(toggleKeep(_:)), on: engine.config.keepWhilePresenting.contains(app.id), to: keep)
            i.representedObject = app.id
        }
        _ = add("Used in this presentation (keep open)", nil).submenu = keep

        let claude = NSMenu()
        _ = add("In Presentation / Interview", #selector(toggleClaudePresentation), on: engine.config.pauseClaudeInPresentation, to: claude)
        _ = add("In Deep work", #selector(toggleClaudeDeepWork), on: engine.config.pauseClaudeInDeepWork, to: claude)
        _ = add("Pause Claude and its scheduled tasks", nil).submenu = claude

        _ = add("Store and close Chrome tabs", #selector(toggleTabs), on: engine.config.closeTabs)
        if engine.dndReady {
            _ = add("Do Not Disturb control: ready", nil)
        } else {
            _ = add("Set up Do Not Disturb control…", #selector(setupDND))
        }
        menu.addItem(.separator())
        _ = add("AI reviewer — warn me before mistakes", #selector(toggleReviewer), on: reviewer.cfg.enabled)
        for p in reviewer.pendingMonthly() {
            let i = add("Mark done: \(p.title)", #selector(markDone(_:)))
            i.representedObject = p.key
        }
        _ = add("Open reviewer rules…", #selector(openReviewerRules))
        _ = add("Park apps idle for \(parker.cfg.idleMinutes) min (kept \(parker.cfg.keepHours) h)", #selector(togglePark), on: parker.cfg.enabled)
        if !parker.parked.isEmpty {
            let pm = NSMenu()
            for p in parker.parked {
                let i = add(p.label, #selector(reopenParked(_:)), to: pm)
                i.representedObject = p.id
            }
            pm.addItem(.separator())
            _ = add("Reopen all", #selector(reopenAllParked), to: pm)
            _ = add("Parked apps (\(parker.parked.count))", nil).submenu = pm
        }
        _ = add(vpnLook.cfg.enabled && vpnLook.findings.isEmpty ? "VPN-look check: clean" : "VPN-look check", #selector(toggleVPNLook), on: vpnLook.cfg.enabled)
        for (i, f) in vpnLook.findings.enumerated() {
            let item = add("⚠︎ " + f.title, #selector(openVPNFinding(_:)))
            item.tag = i
        }
        _ = add("Claude Code cost guard", #selector(toggleGuard), on: guardEnabled)
        _ = add("Open cost inventory…", #selector(openInventory))
        menu.addItem(.separator())
        _ = add("Rat Poster…", #selector(openPoster))
        _ = add("Day tracker (camera every \(dayTracker.cfg.intervalSeconds) s)", #selector(toggleDayTracker), on: dayTracker.cfg.enabled)
        if dayTracker.cfg.enabled {
            _ = add(dayTracker.summary(), #selector(openDayLog))
        }
        menu.addItem(.separator())
        tasksStore.load()
        let tasksMenu = NSMenu()
        if let snap = tasksStore.snapshot, !snap.tasks.isEmpty {
            for t in snap.tasks {
                var title = "\(tasksStore.icon(t)) \(t.name) — \(t.schedule)"
                if let w = tasksStore.whenText(t.nextRunAt) { title += "  (next \(w))" }
                let i = add(title, t.url != nil ? #selector(openTaskURL(_:)) : nil, to: tasksMenu)
                i.toolTip = t.note + "\nLast run: " + tasksStore.ageText(t.lastRunAt) + " (\(t.lastRunStatus))"
                i.representedObject = t.url
            }
            tasksMenu.addItem(.separator())
            _ = add("Snapshot from \(tasksStore.generatedAgo) — ask Claude to refresh", nil, to: tasksMenu)
        } else {
            _ = add("No snapshot yet — ask Claude to refresh", nil, to: tasksMenu)
        }
        let failing = tasksStore.failingCount
        _ = add(failing > 0 ? "Scheduled Tasks (\(failing) failing) ⚠︎" : "Scheduled Tasks", nil).submenu = tasksMenu
        menu.addItem(.separator())

        let alertsMenu = NSMenu()
        _ = add("Show a toast for every new task", #selector(toggleTaskAlerts), on: taskAlerts.cfg.enabled, to: alertsMenu)
        for line in taskAlerts.statusLines() { _ = add(line, nil, to: alertsMenu) }
        alertsMenu.addItem(.separator())
        _ = add("Set requests feed token…", #selector(setRequestsFeedToken), to: alertsMenu)
        _ = add("Send a test toast", #selector(testTaskAlert), to: alertsMenu)
        if taskAlerts.pendingCount > 0 { _ = add("Acknowledge all (\(taskAlerts.pendingCount))", #selector(ackAllTaskAlerts), to: alertsMenu) }
        _ = add("Open task feeds folder…", #selector(openTaskFeeds), to: alertsMenu)
        let pc = taskAlerts.pendingCount
        _ = add(pc > 0 ? "Task alerts (\(pc) waiting)" : "Task alerts", nil).submenu = alertsMenu

        let twMenu = NSMenu()
        _ = add("Toast when a workspace tab finishes", #selector(toggleTabWatch), on: tabWatch.cfg.enabled, to: twMenu)
        _ = add(tabWatch.statusLine, nil, to: twMenu)
        if !tabWatch.st.recent.isEmpty {
            twMenu.addItem(.separator())
            let hm = DateFormatter(); hm.dateFormat = "EEE HH:mm"
            for f in tabWatch.st.recent {
                let t = f.title.count > 60 ? String(f.title.prefix(60)) + "…" : f.title
                let mi = add("✓ \(hm.string(from: Date(timeIntervalSince1970: f.at))) · \(t)", #selector(openFinishedTab(_:)), to: twMenu)
                mi.representedObject = f.url
            }
        }
        twMenu.addItem(.separator())
        _ = add("Open settings…", #selector(openTabWatchConfig), to: twMenu)
        _ = add("Workspace tab watcher", nil).submenu = twMenu
        menu.addItem(.separator())

        let alarmsMenu = NSMenu()
        for a in alarms.alarms.sorted(by: { ($0.hour, $0.minute) < ($1.hour, $1.minute) }) {
            let icon = a.kind == .wake ? "⏰" : "🔔"
            var title = "\(icon) \(a.timeText) · \(a.daysText)"
            if !a.label.isEmpty { title += " — \(a.label)" }
            let i = add(title, #selector(toggleAlarmEnabled(_:)), on: a.enabled, to: alarmsMenu)
            i.representedObject = a.id
        }
        if !alarms.alarms.isEmpty { alarmsMenu.addItem(.separator()) }
        _ = add("Add Alarm…", #selector(addAlarm), to: alarmsMenu)
        if !alarms.alarms.isEmpty {
            let removeMenu = NSMenu()
            for a in alarms.alarms {
                let i = add("\(a.timeText) — \(a.label.isEmpty ? a.daysText : a.label)", #selector(removeAlarm(_:)), to: removeMenu)
                i.representedObject = a.id
            }
            _ = add("Remove Alarm", nil, to: alarmsMenu).submenu = removeMenu
        }
        if let next = alarms.nextFire {
            let cal = Calendar.current
            let when: String
            if cal.isDateInToday(next.date) { when = "today" }
            else if cal.isDateInTomorrow(next.date) { when = "tomorrow" }
            else { let f = DateFormatter(); f.dateFormat = "EEEE"; when = f.string(from: next.date) }
            alarmsMenu.addItem(.separator())
            _ = add("Next: \(next.alarm.label.isEmpty ? "Alarm" : next.alarm.label) \(when) \(next.alarm.timeText)", nil, to: alarmsMenu)
        }
        _ = add("Alarms (\(alarms.alarms.filter { $0.enabled }.count))", nil).submenu = alarmsMenu
        menu.addItem(.separator())

        let cwMenu = NSMenu()
        _ = add(citrixWatcher.statusLine, nil, to: cwMenu)
        _ = add(citrixWatcher.cfg.enabled ? "Watching — turn off" : "Turn on watching", #selector(toggleCitrixWatcher), on: citrixWatcher.cfg.enabled, to: cwMenu)
        _ = add("Set Anthropic API key…", #selector(setAnthropicAPIKey), to: cwMenu)
        if citrixWatcher.st.status == .awaitingReview {
            cwMenu.addItem(.separator())
            _ = add("Fix: \(citrixWatcher.st.summary)", nil, to: cwMenu)
            _ = add("Open screenshot…", #selector(openCitrixScreenshot), to: cwMenu)
            _ = add("Approve && commit", #selector(approveCitrixFix), to: cwMenu)
            _ = add("Discard fix", #selector(discardCitrixFix), to: cwMenu)
        }
        if citrixWatcher.st.status == .pausedError {
            cwMenu.addItem(.separator())
            _ = add("Reset watcher", #selector(resetCitrixWatcher), to: cwMenu)
        }
        _ = add("Citrix PW watcher", nil).submenu = cwMenu
        menu.addItem(.separator())
        _ = add("Open settings file…", #selector(openConfig))
        _ = add("Open stored-tab history…", #selector(openHistory))
        _ = add("Launch at login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        _ = add("Quit X mode", #selector(quit))
    }

    func switchTo(_ mode: Mode) {
        engine.enter(mode)
        refreshIcon()
    }
    @objc func goPresentation() { switchTo(.presentation) }
    @objc func goDeepWork() { switchTo(.deepWork) }
    @objc func goNormal() { switchTo(.normal) }

    @objc func toggleKeep(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if let i = engine.config.keepWhilePresenting.firstIndex(of: id) {
            engine.config.keepWhilePresenting.remove(at: i)
        } else {
            engine.config.keepWhilePresenting.append(id)
        }
        engine.saveConfig()
    }
    @objc func toggleClaudePresentation() { engine.config.pauseClaudeInPresentation.toggle(); engine.saveConfig() }
    @objc func toggleClaudeDeepWork() { engine.config.pauseClaudeInDeepWork.toggle(); engine.saveConfig() }
    @objc func toggleTabs() { engine.config.closeTabs.toggle(); engine.saveConfig() }
    @objc func setupDND() {
        for name in [dndOnName, dndOffName] {
            if let u = Bundle.main.url(forResource: name, withExtension: "shortcut") { NSWorkspace.shared.open(u) }
        }
    }
    @objc func openConfig() { NSWorkspace.shared.open(Store.url("config.json")) }
    @objc func openHistory() { NSWorkspace.shared.open(Store.url("tab-history")) }
    @objc func toggleLogin() {
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        else { try? SMAppService.mainApp.register() }
    }
    @objc func toggleReviewer() { reviewer.setEnabled(!reviewer.cfg.enabled) }
    @objc func markDone(_ sender: NSMenuItem) { if let k = sender.representedObject as? String { reviewer.markDone(k) } }
    @objc func openReviewerRules() { NSWorkspace.shared.open(Store.url("reviewer.json")) }
    var guardEnabled: Bool {
        guard let d = try? Data(contentsOf: Store.url("cost-inventory.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return (j["enabled"] as? Bool) ?? true
    }
    @objc func toggleGuard() {
        let u = Store.url("cost-inventory.json")
        guard let d = try? Data(contentsOf: u),
              var j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        j["enabled"] = !((j["enabled"] as? Bool) ?? true)
        if let out = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .withoutEscapingSlashes]) { try? out.write(to: u, options: .atomic) }
    }
    @objc func openInventory() { NSWorkspace.shared.open(Store.url("cost-inventory.json")) }
    @objc func togglePark() { parker.setEnabled(!parker.cfg.enabled) }
    @objc func reopenParked(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { parker.reopen(id) } }
    @objc func reopenAllParked() { parker.reopenAll() }
    @objc func toggleVPNLook() { vpnLook.setEnabled(!vpnLook.cfg.enabled) }
    @objc func openVPNFinding(_ sender: NSMenuItem) {
        if vpnLook.findings.indices.contains(sender.tag) { vpnLook.open(vpnLook.findings[sender.tag]) }
    }
    @objc func openPoster() { poster.show() }
    @objc func toggleDayTracker() { dayTracker.setEnabled(!dayTracker.cfg.enabled) }
    @objc func openDayLog() { dayTracker.openToday() }
    @objc func openTaskURL(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String, let u = URL(string: s) else { return }
        NSWorkspace.shared.open(u)
    }
    @objc func stopAlarm() { alarms.stopRinging() }
    @objc func toggleAlarmEnabled(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let a = alarms.alarms.first(where: { $0.id == id }) else { return }
        alarms.setEnabled(id, !a.enabled)
    }
    @objc func removeAlarm(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        alarms.remove(id)
    }
    @objc func addAlarm() {
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 110, height: 24))
        picker.datePickerElements = .hourMinute
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerMode = .single
        picker.dateValue = Date()

        let labelField = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 22))
        labelField.placeholderString = "Label (e.g. Wake up, Call kid)"

        let kindControl = NSSegmentedControl(labels: ["Wake-up (loud)", "Reminder (quiet)"],
                                              trackingMode: .selectOne, target: nil, action: nil)
        kindControl.setSelected(true, forSegment: 0)
        kindControl.frame = NSRect(x: 0, y: 0, width: 230, height: 24)

        let dayNames = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
        var dayButtons: [NSButton] = []
        let dayStack = NSStackView()
        dayStack.orientation = .horizontal
        dayStack.spacing = 4
        for (i, name) in dayNames.enumerated() {
            let b = NSButton(checkboxWithTitle: name, target: nil, action: nil)
            b.tag = i + 1   // Calendar weekday: 1=Sun...7=Sat
            dayButtons.append(b)
            dayStack.addArrangedSubview(b)
        }

        func row(_ caption: String, _ view: NSView) -> NSView {
            let l = NSTextField(labelWithString: caption)
            l.font = .systemFont(ofSize: 12)
            l.alignment = .right
            l.frame = NSRect(x: 0, y: 0, width: 50, height: 22)
            let s = NSStackView(views: [l, view])
            s.orientation = .horizontal
            s.spacing = 8
            return s
        }
        let hint = NSTextField(labelWithString: "No days checked = fires once, then turns itself off.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            labelField, row("Time:", picker), kindControl, row("Repeat:", dayStack), hint,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 150)

        let alert = NSAlert()
        alert.messageText = "New alarm"
        alert.informativeText = "A wake-up alarm maxes the volume and keeps ringing until you stop it here — no snooze."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = stack
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let comps = Calendar.current.dateComponents([.hour, .minute], from: picker.dateValue)
        let days = Set(dayButtons.filter { $0.state == .on }.map { $0.tag })
        let kind: AlarmKind = kindControl.selectedSegment == 0 ? .wake : .reminder
        alarms.add(Alarm(hour: comps.hour ?? 7, minute: comps.minute ?? 0,
                          label: labelField.stringValue, kind: kind, repeatDays: days))
    }
    @objc func toggleCitrixWatcher() {
        if !citrixWatcher.cfg.enabled, AnthropicKeychain.load() == nil {
            let a = NSAlert()
            a.messageText = "Set an API key first"
            a.informativeText = "The Citrix PW watcher calls the Anthropic API, so it needs a key before it can watch. Use \"Set Anthropic API key…\" first."
            a.runModal()
            return
        }
        citrixWatcher.setEnabled(!citrixWatcher.cfg.enabled)
    }
    @objc func setAnthropicAPIKey() {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = AnthropicKeychain.load() != nil ? "Key is set — type a new one to replace it" : "sk-ant-…"
        let alert = NSAlert()
        alert.messageText = "Anthropic API key"
        alert.informativeText = "Used only by the Citrix PW watcher to call Claude. Stored in the macOS Keychain, never written to a file."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        AnthropicKeychain.save(field.stringValue)
        if citrixWatcher.st.pausedReason == "no API key set" { citrixWatcher.resetToIdle() }
    }
    @objc func openCitrixScreenshot() { citrixWatcher.openScreenshot() }
    @objc func approveCitrixFix() { citrixWatcher.approveAndCommit() }
    @objc func discardCitrixFix() { citrixWatcher.discardFix() }
    @objc func resetCitrixWatcher() { citrixWatcher.resetToIdle() }
    @objc func toggleTaskAlerts() { taskAlerts.setEnabled(!taskAlerts.cfg.enabled) }
    @objc func testTaskAlert() { taskAlerts.showTest() }
    @objc func ackAllTaskAlerts() { taskAlerts.acknowledgeAll() }
    @objc func toggleTabWatch() { tabWatch.setEnabled(!tabWatch.cfg.enabled) }
    @objc func openTabWatchConfig() { NSWorkspace.shared.open(Store.url("tabwatch.json")) }
    @objc func openFinishedTab(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? String, let u = URL(string: s), u.scheme == "https" { NSWorkspace.shared.open(u) }
    }
    @objc func openTaskFeeds() { NSWorkspace.shared.open(TaskAlerts.feedDir) }
    @objc func setRequestsFeedToken() {
        guard let feed = taskAlerts.cfg.feeds.first else { return }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = FeedKeychain.load(feed.keychainService) != nil ? "Token is set — type a new one to replace it" : "Feed token"
        let alert = NSAlert()
        alert.messageText = "\(feed.name) feed token"
        alert.informativeText = "Read-only token for \(feed.url). Stored in the macOS Keychain, never written to a file."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        FeedKeychain.save(feed.keychainService, field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        taskAlerts.tick()
    }
    @objc func quit() { NSApp.terminate(nil) }
}

// MARK: - Entry point (GUI, or CLI for scripting/testing)

let args = CommandLine.arguments
func parseMode(_ s: String) -> Mode? {
    switch s.lowercased() {
    case "presentation", "interview": return .presentation
    case "deepwork", "deep": return .deepWork
    case "normal": return .normal
    default: return nil
    }
}
if args.count >= 3, ["--plan", "--apply"].contains(args[1]), let mode = parseMode(args[2]) {
    let engine = Engine()
    engine.dryRun = args[1] == "--plan"
    engine.enter(mode)
    print(engine.log.joined(separator: "\n"))
    if let e = engine.lastError { print("ERROR: \(e)") }
    exit(0)
}

if args.count >= 3, args[1] == "--reviewer-check" {
    // usage: --reviewer-check <url> [title] [yyyy-MM-dd HH:mm]
    let r = Reviewer(engine: Engine())
    r.dry = []
    var now = Date()
    if args.count >= 5 { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; now = f.date(from: args[4]) ?? now }
    if let pre = ProcessInfo.processInfo.environment["XMODE_PRE_TITLE"] { r.tick(now: now, fakeURL: "https://x.invalid", fakeTitle: pre) }
    r.tick(now: now, fakeURL: args[2], fakeTitle: args.count >= 4 ? args[3] : "")
    print(Set(r.dry!).sorted().joined(separator: "\n"))
    exit(0)
}

if args.count >= 2, args[1] == "--park-plan" {
    let p = Parker(engine: Engine())
    p.dry = []
    p.tick(assumeIdle: true)
    print(p.dry!.joined(separator: "\n"))
    exit(0)
}

if args.count >= 2, args[1] == "--vpn-check" {
    let found = VPNLook().check()
    print(found.isEmpty ? "clean" : found.map { $0.title }.joined(separator: "\n"))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
