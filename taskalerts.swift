// X mode — Task alerts: a sticky toast in the top-right corner for every new task, which
// stays on screen until Wesley clicks "Got it" or the ×. Unacknowledged toasts survive an
// app restart (they're kept in task-alerts-state.json).
//
// Where tasks come from:
//  1. URL feeds (task-alerts.json → feeds): GET with a Bearer token kept in the Keychain,
//     answer {"tasks":[{id,title,source?,detail?,url?}]} with the currently open tasks.
//     Default feed: https://requests.hackxpert.com/api/feed (token: menu → Set requests feed token…).
//  2. Feed files: every *.json in task-feeds/ is a snapshot of open tasks in the same shape
//     ({"source":"…","tasks":[…]}). A Claude scheduled task writes the claude.ai artifact
//     tasks here (artifacts.json). Files named once-*.json are removed after reading.
//
// A task toasts once, the first time its id is seen. The first time a feed is seen at all
// its tasks are only recorded (no flood of old tasks). Tokens never appear in toasts or logs.
import Cocoa

struct IncomingTask: Codable, Equatable {
    var id: String
    var title: String
    var source: String?
    var detail: String?
    var url: String?
}

struct TaskFeedSnapshot: Codable {
    var source: String?
    var tasks: [IncomingTask]
}

struct TaskFeedConfig: Codable {
    var name: String
    var url: String
    var keychainService: String
}

struct TaskAlertsConfig: Codable {
    var enabled = true
    var pollSeconds = 60
    var sound = "Glass"
    var feeds: [TaskFeedConfig] = [
        TaskFeedConfig(name: "Requests", url: "https://requests.hackxpert.com/api/feed",
                       keychainService: "com.thexssrat.xmode.requests-feed"),
    ]
}

struct TaskAlertsState: Codable {
    var seen: [String: Double] = [:]        // "<feed>:<id>" → first seen (epoch)
    var baselined: [String] = []            // feeds whose first snapshot was recorded silently
    var pending: [IncomingTask] = []        // toasts on screen, not yet acknowledged
    var lastError: [String: String] = [:]   // feed → short error, for the menu
}

enum FeedKeychain {
    static func save(_ service: String, _ token: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(q as CFDictionary)
        var add = q
        add[kSecValueData as String] = Data(token.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
    static func load(_ service: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var r: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

final class TaskAlerts {
    private(set) var cfg = TaskAlertsConfig()
    private(set) var st = TaskAlertsState()
    var onChange: (() -> Void)?
    private var timer: Timer?
    private var toasts: [String: NSPanel] = [:]     // task key → panel
    static let feedDir = Store.url("task-feeds")
    private let maxOnScreen = 6

    init() {
        try? FileManager.default.createDirectory(at: Self.feedDir, withIntermediateDirectories: true)
        if let c = Store.load("task-alerts.json", as: TaskAlertsConfig.self) { cfg = c } else { Store.save(cfg, "task-alerts.json") }
        st = Store.load("task-alerts-state.json", as: TaskAlertsState.self) ?? TaskAlertsState()
    }

    private func save() { Store.save(st, "task-alerts-state.json"); onChange?() }
    func setEnabled(_ on: Bool) { cfg.enabled = on; Store.save(cfg, "task-alerts.json"); start() }

    func start() {
        timer?.invalidate(); timer = nil
        layout()
        guard cfg.enabled else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(15, cfg.pollSeconds)), repeats: true) { [weak self] _ in self?.tick() }
    }

    func tick() {
        readFeedFiles()
        for f in cfg.feeds { poll(f) }
    }

    // MARK: sources

    private func readFeedFiles() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: Self.feedDir, includingPropertiesForKeys: nil) else { return }
        for u in files where u.pathExtension == "json" {
            let once = u.lastPathComponent.hasPrefix("once-")
            guard let d = try? Data(contentsOf: u) else { continue }
            if let snap = try? JSONDecoder().decode(TaskFeedSnapshot.self, from: d) {
                ingest(feed: once ? "once" : "file:" + u.deletingPathExtension().lastPathComponent,
                       snap.tasks.map { var t = $0; if t.source == nil { t.source = snap.source }; return t },
                       baseline: !once)
            } else if let t = try? JSONDecoder().decode(IncomingTask.self, from: d) {
                ingest(feed: "once", [t], baseline: false)
            }
            if once { try? fm.removeItem(at: u) }
        }
    }

    private func poll(_ f: TaskFeedConfig) {
        guard let token = FeedKeychain.load(f.keychainService), !token.isEmpty else {
            setError(f.name, "no token set"); return
        }
        guard let url = URL(string: f.url), url.scheme == "https" else { setError(f.name, "bad URL"); return }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard err == nil, code == 200, let data = data,
                      let snap = try? JSONDecoder().decode(TaskFeedSnapshot.self, from: data) else {
                    self.setError(f.name, err != nil ? "offline" : "HTTP \(code)"); return
                }
                self.setError(f.name, nil)
                self.ingest(feed: "url:" + f.name,
                            snap.tasks.map { var t = $0; if t.source == nil { t.source = snap.source ?? f.name }; return t },
                            baseline: true)
            }
        }.resume()
    }

    private func setError(_ feed: String, _ e: String?) {
        if st.lastError[feed] == e { return }
        st.lastError[feed] = e; save()
    }

    private func ingest(feed: String, _ tasks: [IncomingTask], baseline: Bool) {
        let silent = baseline && !st.baselined.contains(feed)
        if silent { st.baselined.append(feed) }
        var changed = silent
        let now = Date().timeIntervalSince1970
        for var t in tasks where !t.id.isEmpty {
            let key = feed + ":" + t.id
            if st.seen[key] != nil { continue }
            st.seen[key] = now; changed = true
            if silent { continue }
            t.id = key
            st.pending.append(t)
            NSSound(named: NSSound.Name(cfg.sound))?.play()
        }
        // forget ids not seen for 60 days so the state file stays small
        st.seen = st.seen.filter { now - $0.value < 60 * 86400 }
        if changed { save(); layout() }
    }

    // MARK: toasts

    /// A task from inside X mode (the workspace tab watcher): toasts at once, shown even
    /// when feed alerts are switched off, because its own switch decides.
    func post(_ t: IncomingTask) {
        guard !st.pending.contains(where: { $0.id == t.id }) else { return }
        st.pending.append(t)
        NSSound(named: NSSound.Name(cfg.sound))?.play()
        save(); layout()
    }

    func acknowledge(_ key: String) {
        st.pending.removeAll { $0.id == key }
        save(); layout()
    }
    func acknowledgeAll() { st.pending.removeAll(); save(); layout() }

    /// Puts the oldest unacknowledged tasks on screen, stacked down from the top-right corner.
    func layout() {
        let shown = Array(st.pending.prefix(maxOnScreen))
        let keys = Set(shown.map { $0.id })
        for (k, p) in toasts where !keys.contains(k) { p.orderOut(nil); toasts[k] = nil }
        guard let screen = NSScreen.main?.visibleFrame else { return }
        var y = screen.maxY - 12
        for t in shown {
            let p = toasts[t.id] ?? makeToast(t)
            toasts[t.id] = p
            let h = p.frame.height
            y -= h
            p.setFrameOrigin(NSPoint(x: screen.maxX - p.frame.width - 12, y: y))
            y -= 8
            p.orderFrontRegardless()
        }
        if st.pending.count > maxOnScreen, let last = shown.last, let p = toasts[last.id],
           let more = p.contentView?.viewWithTag(99) as? NSTextField {
            more.stringValue = "+\(st.pending.count - maxOnScreen) more waiting"
        }
    }

    private func makeToast(_ t: IncomingTask) -> NSPanel {
        let w: CGFloat = 360
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: 96),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let bg = NSVisualEffectView(frame: p.contentRect(forFrameRect: p.frame))
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.borderWidth = 2
        bg.layer?.borderColor = NSColor(calibratedRed: 0.94, green: 0.75, blue: 0, alpha: 1).cgColor
        p.contentView = bg

        let src = NSTextField(labelWithString: "🐀 New task · " + (t.source ?? "X mode"))
        src.font = .systemFont(ofSize: 11, weight: .semibold)
        src.textColor = .secondaryLabelColor
        let title = NSTextField(wrappingLabelWithString: t.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byTruncatingTail
        title.preferredMaxLayoutWidth = w - 28
        let detail = NSTextField(labelWithString: t.detail ?? "")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        let more = NSTextField(labelWithString: "")
        more.font = .systemFont(ofSize: 11)
        more.textColor = .secondaryLabelColor
        more.tag = 99

        let ack = ToastButton(title: "Got it", key: t.id) { [weak self] k in self?.acknowledge(k) }
        ack.keyEquivalent = ""
        var buttons: [NSView] = [more, NSView(), ack]
        if let s = t.url, let u = URL(string: s), u.scheme == "https" {
            let open = ToastButton(title: "Open", key: t.id) { [weak self] k in
                NSWorkspace.shared.open(u); self?.acknowledge(k)
            }
            buttons.insert(open, at: 2)
        }
        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 8

        let close = ToastButton(title: "×", key: t.id) { [weak self] k in self?.acknowledge(k) }
        close.isBordered = false
        close.font = .systemFont(ofSize: 16)

        let head = NSStackView(views: [src, NSView(), close])
        head.orientation = .horizontal
        var rows: [NSView] = [head, title]
        if !(t.detail ?? "").isEmpty { rows.append(detail) }
        rows.append(row)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)
        for v in [head, row] { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bg.topAnchor),
            stack.widthAnchor.constraint(equalToConstant: w),
        ])
        bg.layoutSubtreeIfNeeded()
        let h = max(80, stack.fittingSize.height)
        p.setContentSize(NSSize(width: w, height: h))
        stack.frame = NSRect(x: 0, y: 0, width: w, height: h)
        return p
    }

    // MARK: menu helpers

    var pendingCount: Int { st.pending.count }
    func statusLines() -> [String] {
        cfg.feeds.map { f in
            if let e = st.lastError[f.name] { return "\(f.name) feed: \(e)" }
            return "\(f.name) feed: ok"
        }
    }
    func showTest() {
        let id = "test-\(Int(Date().timeIntervalSince1970))"
        st.pending.append(IncomingTask(id: "once:" + id, title: "Test task — X mode task alerts work",
                                       source: "X mode", detail: "Click Got it or × to close.", url: nil))
        NSSound(named: NSSound.Name(cfg.sound))?.play()
        save(); layout()
    }
}

final class ToastButton: NSButton {
    private let key: String
    private let handler: (String) -> Void
    init(title: String, key: String, _ handler: @escaping (String) -> Void) {
        self.key = key; self.handler = handler
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler(key) }
}
