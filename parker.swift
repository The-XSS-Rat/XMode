// X mode — idle parking: apps you have not touched for a while are stored and closed.
// Entries are kept for a few hours; opening the app again (or picking it in the menu)
// brings back what was stored, e.g. Terminal windows in their old folders.
// Settings: ~/Library/Application Support/XMode/parker.json
import Cocoa

struct ParkConfig: Codable {
    var enabled = true
    var idleMinutes = 30
    var keepHours = 4
    /// Never closed automatically: apps that work in the background, hold unsaved work,
    /// play audio, or need to stay open to deliver notifications.
    var neverPark: [String] = [
        "com.apple.finder", "com.thexssrat.xmode", "com.anthropic.claudefordesktop",
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "ru.keepcoder.Telegram", "net.whatsapp.WhatsApp",
        "com.microsoft.teams2", "us.zoom.xos", "com.apple.FaceTime", "com.apple.mail",
        "com.obsproject.obs-studio", "com.apple.QuickTimePlayerX", "com.docker.docker",
        "com.apple.Music", "com.spotify.client", "com.apple.TV", "com.apple.podcasts",
        "com.microsoft.Powerpoint", "com.microsoft.Word", "com.microsoft.Excel",
        "com.apple.iWork.Keynote", "com.apple.iWork.Pages", "com.apple.iWork.Numbers", "com.apple.TextEdit",
        "com.microsoft.VSCode", "com.apple.dt.Xcode", "com.citrix.receiver.icaviewer.mac",
        "com.netsoft.Hubstaff",   // Hubstaff: time tracker, must keep running
    ]
}

struct ParkedApp: Codable {
    var id: String
    var name: String
    var path: String
    var parkedAt: Date
    /// Terminal only: one entry per closed window, each the folders of its tabs.
    var terminalWindows: [[String]]? = nil
    var label: String {
        let mins = Int(Date().timeIntervalSince(parkedAt) / 60)
        let extra = terminalWindows.map { " — \($0.count) window(s)" } ?? ""
        return "\(name)\(extra), \(mins) min ago"
    }
}

let terminalID = "com.apple.Terminal"

final class Parker {
    var cfg: ParkConfig
    var parked: [ParkedApp]
    let engine: Engine
    var dry: [String]? = nil
    private var lastActive: [String: Date] = [:]
    private let started = Date()
    private var timer: Timer?

    init(engine: Engine) {
        self.engine = engine
        if let c = Store.load("parker.json", as: ParkConfig.self) { cfg = c }
        else {
            cfg = ParkConfig()
            if !FileManager.default.fileExists(atPath: Store.url("parker.json").path) { Store.save(cfg, "parker.json") }
        }
        parked = Store.load("parked.json", as: [ParkedApp].self) ?? []
    }

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier {
                self?.lastActive[id] = Date()
            }
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier {
                self?.lastActive[id] = Date()
                self?.appLaunched(id)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
    }
    func setEnabled(_ on: Bool) { cfg.enabled = on; Store.save(cfg, "parker.json") }
    private func save() { Store.save(parked, "parked.json") }
    private func note(_ s: String) { dry?.append(s) }

    // MARK: Parking

    func tick(assumeIdle: Bool = false) {
        let now = Date()
        let before = parked.count
        parked.removeAll { now.timeIntervalSince($0.parkedAt) > Double(cfg.keepHours) * 3600 }
        if parked.count != before && dry == nil { save() }
        guard cfg.enabled || dry != nil, engine.state.mode != .presentation else { return }
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier { lastActive[front] = now }
        let apps = NSWorkspace.shared.runningApplications
        let citrixSession = apps.contains { ($0.localizedName ?? "").contains("Citrix Viewer") }
        for app in apps where app.activationPolicy == .regular && !app.isActive {
            guard let id = app.bundleIdentifier, !cfg.neverPark.contains(id) else { continue }
            let name = app.localizedName ?? id
            if name.contains("Citrix") && citrixSession { note("keep \(name) (a Citrix session is open)"); continue }
            let last = lastActive[id] ?? max(started, app.launchDate ?? started)
            guard assumeIdle || now.timeIntervalSince(last) >= Double(cfg.idleMinutes) * 60 else { continue }
            lastActive[id] = now   // one attempt per idle period
            id == terminalID ? parkTerminal(app, now) : park(app, id, name, now)
        }
    }

    private func store(_ entry: ParkedApp) {
        if let i = parked.firstIndex(where: { $0.id == entry.id }) {
            var merged = entry
            merged.terminalWindows = (parked[i].terminalWindows ?? []) + (entry.terminalWindows ?? [])
            if merged.terminalWindows!.isEmpty { merged.terminalWindows = nil }
            parked[i] = merged
        } else { parked.append(entry) }
        save()
    }

    private func park(_ app: NSRunningApplication, _ id: String, _ name: String, _ now: Date) {
        note("park \(name)")
        guard dry == nil else { return }
        store(ParkedApp(id: id, name: name, path: app.bundleURL?.path ?? "", parkedAt: now))
        app.terminate()   // polite quit: an app with unsaved work asks first and stays open
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, !app.isTerminated else { return }
            self.parked.removeAll { $0.id == id }
            self.save()
        }
    }

    /// Terminal: close only windows where nothing is running, remember their folders,
    /// and quit the app only when no busy window is left.
    private func parkTerminal(_ app: NSRunningApplication, _ now: Date) {
        let capture = """
        tell application id "\(terminalID)"
            set out to ""
            set sep to (character id 9)
            repeat with w in windows
                set wid to id of w
                repeat with t in tabs of w
                    set out to out & wid & sep & (busy of t) & sep & (tty of t) & linefeed
                end repeat
            end repeat
            return out
        end tell
        """
        guard let out = runAppleScript(capture).out else { note("keep Terminal (not allowed to read its windows)"); return }
        var order: [Int] = []
        var tabs: [Int: [(busy: Bool, tty: String)]] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 3, let wid = Int(f[0]) else { continue }
            if tabs[wid] == nil { order.append(wid); tabs[wid] = [] }
            tabs[wid]!.append((f[1] == "true", f[2]))
        }
        let idle = order.filter { !tabs[$0]!.contains { $0.busy } }
        let busyCount = order.count - idle.count
        let dirs = idle.map { tabs[$0]!.map { Parker.cwd(ofTTY: $0.tty) } }
        note("park Terminal: \(idle.count) idle window(s) \(dirs), \(busyCount) busy window(s) kept open")
        guard dry == nil, !idle.isEmpty else { return }
        store(ParkedApp(id: terminalID, name: "Terminal", path: app.bundleURL?.path ?? "", parkedAt: now, terminalWindows: dirs))
        let closing = idle.map { "close (every window whose id is \($0))" }.joined(separator: "\n")
        _ = runAppleScript("tell application id \"\(terminalID)\"\n\(closing)\nend tell")
        if busyCount == 0 { app.terminate() }
    }

    static func cwd(ofTTY tty: String) -> String {
        let short = tty.replacingOccurrences(of: "/dev/", with: "")
        let procs = shell("/bin/ps", ["-t", short, "-o", "pid=,comm="]).split(separator: "\n")
        let shellLine = procs.last { l in ["zsh", "bash", "fish", "sh"].contains { l.hasSuffix($0) } } ?? procs.last
        guard let pid = shellLine?.split(separator: " ").first else { return NSHomeDirectory() }
        let lines = shell("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", String(pid), "-Fn"]).split(separator: "\n")
        return lines.first { $0.hasPrefix("n") }.map { String($0.dropFirst()) } ?? NSHomeDirectory()
    }

    // MARK: Bringing things back

    private func restoreTerminal(_ windows: [[String]]) {
        let lines = windows.flatMap { $0 }.map { "do script (\"cd \" & quoted form of \(asString($0)))" }
        _ = runAppleScript("tell application id \"\(terminalID)\"\n" + lines.joined(separator: "\n") + "\nend tell")
    }

    /// Called when any app launches: if X mode parked it, restore what was stored.
    private func appLaunched(_ id: String) {
        guard let i = parked.firstIndex(where: { $0.id == id }) else { return }
        let entry = parked.remove(at: i)
        save()
        if let w = entry.terminalWindows {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.restoreTerminal(w) }
        }
    }

    func reopen(_ id: String) {
        guard let entry = parked.first(where: { $0.id == id }) else { return }
        if isRunning(id) {   // e.g. Terminal kept alive by a busy window
            parked.removeAll { $0.id == id }
            save()
            if let w = entry.terminalWindows { restoreTerminal(w) }
            return
        }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) ?? URL(fileURLWithPath: entry.path)
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
    func reopenAll() { parked.map { $0.id }.forEach(reopen) }
}
