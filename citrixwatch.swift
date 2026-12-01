// X mode — Citrix PW watcher: periodically screenshots the Citrix Workspace window, asks
// Claude (Sonnet, vision + tools) whether Siva's Playwright tests look broken, and if so lets
// it click/type inside that window to investigate and fix it. It stops the moment it believes
// the fix is made and `git diff` is visible on screen — it never commits or pushes on its own;
// that needs an explicit "Approve & commit" from the X mode menu. Unlike every other feature in
// this app, this one calls out to the Anthropic API and costs real tokens each cycle, so it's
// off by default and needs an API key set once (stored in the macOS Keychain, never on disk).
//
// Requires, granted once in System Settings > Privacy & Security: Screen Recording (to see the
// Citrix window) and Accessibility (to post the clicks/keystrokes) for "X mode".
import Cocoa
import UserNotifications
import Security
import ScreenCaptureKit
import ApplicationServices

// MARK: - API key (Keychain only — never written to a file)

enum AnthropicKeychain {
    static let service = "com.thexssrat.xmode.anthropic"
    static func save(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let d = result as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func clear() { SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary) }
}

// MARK: - Config / state

enum WatcherStatus: String, Codable { case idle, investigating, awaitingReview, pausedError }

struct CitrixWatcherConfig: Codable {
    var enabled = false
    var pollSeconds = 60
    var model = "claude-sonnet-5"
    var maxStepsPerInvestigation = 25
    var cooldownMinutes = 30        // after a give-up, before trying the same screen again
}
struct CitrixWatcherState: Codable {
    var status: WatcherStatus = .idle
    var summary: String = ""
    var screenshotPath: String? = nil
    var pausedReason: String? = nil
    var lastGiveUpAt: Date? = nil
}

final class CitrixWatcher {
    var cfg: CitrixWatcherConfig
    private(set) var st: CitrixWatcherState
    private var timer: Timer?
    private var busy = false
    var onChange: (() -> Void)?

    private let citrixBundleID = "com.citrix.receiver.nomas"
    private let logURL = Store.url("citrix-watch").appendingPathComponent("log.txt")
    private let shotDir = Store.url("citrix-watch")

    init() {
        cfg = Store.load("citrix-watch.json", as: CitrixWatcherConfig.self) ?? CitrixWatcherConfig()
        st = Store.load("citrix-watch-state.json", as: CitrixWatcherState.self) ?? CitrixWatcherState()
        try? FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
    }
    private func saveCfg() { Store.save(cfg, "citrix-watch.json") }
    private func saveState() { Store.save(st, "citrix-watch-state.json"); onChange?() }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
    }
    func setEnabled(_ on: Bool) { cfg.enabled = on; saveCfg(); onChange?() }

    private func log(_ s: String) {
        let line = "\(Date()) — \(s)\n"
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: logURL) }
    }

    /// Bottom of the menu's "Citrix PW watcher" item — what Wesley sees.
    var statusLine: String {
        switch st.status {
        case .idle: return cfg.enabled ? "Citrix PW watcher — watching" : "Citrix PW watcher — off"
        case .investigating: return "Citrix PW watcher — investigating…"
        case .awaitingReview: return "Citrix PW watcher — fix ready, needs your review"
        case .pausedError: return "Citrix PW watcher — paused (\(st.pausedReason ?? "error"))"
        }
    }

    private func tick() {
        guard cfg.enabled, !busy, st.status == .idle else { return }
        if let last = st.lastGiveUpAt, Date().timeIntervalSince(last) < Double(cfg.cooldownMinutes) * 60 { return }
        guard AnthropicKeychain.load() != nil else {
            st.status = .pausedError; st.pausedReason = "no API key set"; saveState(); return
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: citrixBundleID).first != nil ||
              NSWorkspace.shared.runningApplications.contains(where: { ($0.localizedName ?? "").contains("Citrix") }) else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.runCycle()
            self?.busy = false
        }
    }

    // MARK: Screen + input (scoped to the Citrix window only)

    /// The actual VDI session is rendered by a separate "Citrix Viewer" helper process, not the
    /// "Citrix Workspace" launcher — and Wesley's Mac can have more than one "Citrix Viewer"
    /// process at once (one per published app/desktop, e.g. a seamless Teams window alongside
    /// the real desktop session). Earlier versions matched any window whose owner name merely
    /// *contained* "Citrix" (catching the launcher) and then always raised the launcher's own
    /// process for activation — so the window we screenshotted/clicked and the window actually
    /// brought to the front could be two different windows, which is why clicks kept landing in
    /// the same dead spot. Fix: prefer windows owned by a process literally named "Citrix Viewer"
    /// (never the launcher), pick the largest if several exist, and carry that window's own
    /// owner PID through so activation/raising targets that exact process.
    private func citrixWindow() -> (id: CGWindowID, frame: CGRect, ownerPID: pid_t)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: AnyObject]] else { return nil }
        func best(matching ownerMatch: (String) -> Bool) -> (id: CGWindowID, frame: CGRect, ownerPID: pid_t)? {
            var best: (id: CGWindowID, frame: CGRect, ownerPID: pid_t)? = nil
            for w in list {
                guard let owner = w[kCGWindowOwnerName as String] as? String, ownerMatch(owner),
                      let boundsDict = w[kCGWindowBounds as String] as? [String: CGFloat],
                      let num = w[kCGWindowNumber as String] as? Int,
                      let pid = w[kCGWindowOwnerPID as String] as? Int else { continue }
                let frame = CGRect(x: boundsDict["X"] ?? 0, y: boundsDict["Y"] ?? 0, width: boundsDict["Width"] ?? 0, height: boundsDict["Height"] ?? 0)
                guard frame.width > 200, frame.height > 200 else { continue }
                if best == nil || frame.width * frame.height > best!.frame.width * best!.frame.height {
                    best = (CGWindowID(num), frame, pid_t(pid))
                }
            }
            return best
        }
        if let viewer = best(matching: { $0 == "Citrix Viewer" }) { return viewer }
        return best(matching: { $0.contains("Citrix") && $0 != "Citrix Workspace" })
    }

    /// Activates and raises the exact process that owns the given window (not the Citrix
    /// Workspace launcher), via the Accessibility API, so the window we screenshot/click next is
    /// guaranteed to be the one actually on top.
    private func activateCitrix(ownerPID: pid_t, frame: CGRect) {
        NSRunningApplication(processIdentifier: ownerPID)?.activate(options: [.activateIgnoringOtherApps])
        Thread.sleep(forTimeInterval: 0.3)
        let axApp = AXUIElementCreateApplication(ownerPID)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { Thread.sleep(forTimeInterval: 0.1); return }
        for w in windows {
            var posRef: CFTypeRef?; var sizeRef: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef)
            AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef)
            var pos = CGPoint.zero; var size = CGSize.zero
            if let p = posRef { _ = AXValueGetValue((p as! AXValue), .cgPoint, &pos) }
            if let s = sizeRef { _ = AXValueGetValue((s as! AXValue), .cgSize, &size) }
            guard abs(pos.x - frame.origin.x) < 5, abs(pos.y - frame.origin.y) < 5,
                  abs(size.width - frame.width) < 5, abs(size.height - frame.height) < 5 else { continue }
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(w, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            break
        }
        Thread.sleep(forTimeInterval: 0.1)
    }

    /// PNG bytes of just the Citrix window, nothing else on screen. Uses ScreenCaptureKit
    /// (CGWindowListCreateImage was removed in macOS 15), so this needs Screen Recording
    /// permission granted to X mode once.
    private func screenshotPNG() -> Data? {
        guard let (id, frame, _) = citrixWindow() else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        Task {
            defer { sem.signal() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == id }) else { return }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = max(1, Int(frame.width))
                config.height = max(1, Int(frame.height))
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                result = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            } catch {
                self.log("screenshot failed: \(error)")
            }
        }
        _ = sem.wait(timeout: .now() + 10)
        return result
    }

    private func clickWithin(_ frame: CGRect, xInWindow: Int, yInWindow: Int) {
        let p = CGPoint(x: frame.origin.x + CGFloat(xInWindow), y: frame.origin.y + CGFloat(yInWindow))
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(150_000)
    }
    private func typeText(_ text: String) {
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down?.post(tap: .cghidEventTap)
            let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }
    private func pressKey(_ name: String) {
        let code: CGKeyCode
        switch name { case "return": code = 36; case "tab": code = 48; case "escape": code = 53; default: return }
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
        usleep(150_000)
    }

    // MARK: Anthropic API

    private func callClaude(system: String, messages: [[String: Any]]) -> [String: Any]? {
        guard let key = AnthropicKeychain.load() else { return nil }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": cfg.model, "max_tokens": 2048, "system": system,
            "tools": CitrixWatcher.toolSchema, "messages": messages,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        URLSession.shared.dataTask(with: req) { data, _, err in
            if let d = data { result = try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 90)
        return result
    }

    private static let toolSchema: [[String: Any]] = [
        ["name": "click", "description": "Click at pixel coordinates inside the Citrix window (origin top-left of that window, not the whole screen).",
         "input_schema": ["type": "object", "properties": ["x": ["type": "integer"], "y": ["type": "integer"]], "required": ["x", "y"]]],
        ["name": "type_text", "description": "Type this literal text wherever the cursor/focus currently is.",
         "input_schema": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]]],
        ["name": "press_key", "description": "Press one special key.",
         "input_schema": ["type": "object", "properties": ["key": ["type": "string", "enum": ["return", "tab", "escape"]]], "required": ["key"]]],
        ["name": "screenshot", "description": "Take a fresh screenshot of the Citrix window to see the current state before deciding the next action.",
         "input_schema": ["type": "object", "properties": [:] as [String: Any]]],
        ["name": "diff_ready", "description": "Call this once you have made your fix to Siva's Playwright test file AND run `git diff` (or `git status` plus opening the changed file) so the change is visible on screen. This ends your run — Wesley reviews and commits by hand, you never do.",
         "input_schema": ["type": "object", "properties": ["summary": ["type": "string", "description": "One or two sentences: what was broken and what you changed."]], "required": ["summary"]]],
        ["name": "give_up", "description": "Call this if nothing looks broken, or you cannot fix it, or you need something only Wesley can provide.",
         "input_schema": ["type": "object", "properties": ["reason": ["type": "string"]], "required": ["reason"]]],
    ]

    // MARK: The loop

    private static let systemPrompt = """
    You are watching a Citrix VDI session on Wesley's behalf. Somewhere on screen are Siva's \
    Playwright end-to-end tests (likely in VS Code and/or a terminal inside the Citrix session). \
    Your job: look at the screenshot, decide whether the tests currently show a real failure or \
    broken state, and if so, investigate and fix it yourself by clicking and typing inside this \
    window — the same way a careful engineer would: read the failing assertion or error, open the \
    relevant test or page-object file, make the smallest correct edit, save it, then run `git diff` \
    (or open the file plus `git status`) so the change is visible on screen before you call \
    diff_ready. Take a fresh screenshot after any click or keypress whose result you need to see. \
    Never run `git commit`, `git push`, or anything that modifies the git history or remote — that \
    is Wesley's decision alone, made after you call diff_ready. If the screen shows nothing wrong, \
    or you are not confident the change you'd make is correct, call give_up with a short reason \
    rather than guessing. Work carefully and verify each step rather than rushing.
    """

    private func imageBlock(_ png: Data) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": png.base64EncodedString()]]
    }

    private func runCycle() {
        guard let shot = screenshotPNG() else {
            log("no Citrix window found to screenshot"); return
        }
        st.status = .investigating; saveState()
        var messages: [[String: Any]] = [[
            "role": "user",
            "content": [
                ["type": "text", "text": "Here is the current Citrix window. Does it show a broken/failing Playwright test run that needs fixing? If yes, investigate and fix it per your instructions. If not, call give_up."],
                imageBlock(shot),
            ],
        ]]

        for step in 0..<cfg.maxStepsPerInvestigation {
            guard let resp = callClaude(system: CitrixWatcher.systemPrompt, messages: messages) else {
                log("API call failed at step \(step)"); st.status = .idle; saveState(); return
            }
            guard let content = resp["content"] as? [[String: Any]] else {
                log("bad response at step \(step): \(resp)"); st.status = .idle; saveState(); return
            }
            messages.append(["role": "assistant", "content": content])

            var toolResults: [[String: Any]] = []
            var finished = false
            for block in content {
                guard let type = block["type"] as? String, type == "tool_use",
                      let name = block["name"] as? String, let id = block["id"] as? String else { continue }
                let input = block["input"] as? [String: Any] ?? [:]
                log("step \(step): \(name)(\(input))")

                switch name {
                case "click":
                    if let (_, frame, pid) = citrixWindow(), let x = input["x"] as? Int, let y = input["y"] as? Int {
                        activateCitrix(ownerPID: pid, frame: frame); clickWithin(frame, xInWindow: x, yInWindow: y)
                    }
                    let after = screenshotPNG()
                    let content: [[String: Any]] = after.map { [imageBlock($0)] } ?? [["type": "text", "text": "no window found"]]
                    let r: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
                    toolResults.append(r)
                case "type_text":
                    if let (_, frame, pid) = citrixWindow() { activateCitrix(ownerPID: pid, frame: frame) }
                    typeText(input["text"] as? String ?? "")
                    let after = screenshotPNG()
                    let content: [[String: Any]] = after.map { [imageBlock($0)] } ?? [["type": "text", "text": "ok"]]
                    let r: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
                    toolResults.append(r)
                case "press_key":
                    if let (_, frame, pid) = citrixWindow() { activateCitrix(ownerPID: pid, frame: frame) }
                    pressKey(input["key"] as? String ?? "")
                    let after = screenshotPNG()
                    let content: [[String: Any]] = after.map { [imageBlock($0)] } ?? [["type": "text", "text": "ok"]]
                    let r: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
                    toolResults.append(r)
                case "screenshot":
                    let now = screenshotPNG()
                    let content: [[String: Any]] = now.map { [imageBlock($0)] } ?? [["type": "text", "text": "no window found"]]
                    let r: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
                    toolResults.append(r)
                case "diff_ready":
                    let summary = input["summary"] as? String ?? "Fix made."
                    let path = shotDir.appendingPathComponent("diff-\(Int(Date().timeIntervalSince1970)).png")
                    if let png = screenshotPNG() { try? png.write(to: path) }
                    st.status = .awaitingReview; st.summary = summary; st.screenshotPath = path.path
                    saveState()
                    notify("Citrix PW watcher", "Fix ready for review: \(summary)")
                    log("diff_ready: \(summary)")
                    finished = true
                case "give_up":
                    let reason = input["reason"] as? String ?? "no reason given"
                    st.status = .idle; st.lastGiveUpAt = Date(); saveState()
                    log("give_up: \(reason)")
                    finished = true
                default: break
                }
                if finished { return }
            }
            if toolResults.isEmpty {
                // model replied with plain text only — nudge it to use a tool, or stop after a couple of tries
                toolResults.append(["type": "text", "text": "Please call one of your tools (click, type_text, press_key, screenshot, diff_ready, give_up) to continue."])
                messages.append(["role": "user", "content": toolResults])
                continue
            }
            messages.append(["role": "user", "content": toolResults])
        }
        log("hit max steps without resolving")
        st.status = .idle; st.lastGiveUpAt = Date(); saveState()
        notify("Citrix PW watcher", "Stopped after \(cfg.maxStepsPerInvestigation) steps without a confirmed fix — worth a look yourself.")
    }

    private func notify(_ title: String, _ body: String) {
        let n = UNUserNotificationCenter.current()
        n.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        n.add(UNNotificationRequest(identifier: "citrix-watch-\(Int(Date().timeIntervalSince1970))", content: c, trigger: nil))
    }

    // MARK: Review actions (typed on the VDI; never automatic)

    func openScreenshot() {
        guard let p = st.screenshotPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }
    /// Types the commit/push commands into whatever has focus on the Citrix window — meant to be
    /// the same terminal the watcher left `git diff` open in. Wesley triggers this by hand.
    func approveAndCommit() {
        guard st.status == .awaitingReview else { return }
        if let (_, frame, pid) = citrixWindow() { activateCitrix(ownerPID: pid, frame: frame) }
        typeText("git add -A && git commit -m \"\(st.summary.replacingOccurrences(of: "\"", with: "'"))\" && git push")
        pressKey("return")
        log("approved: committed + pushed — \(st.summary)")
        st.status = .idle; st.summary = ""; st.screenshotPath = nil; saveState()
    }
    func discardFix() {
        guard st.status == .awaitingReview else { return }
        if let (_, frame, pid) = citrixWindow() { activateCitrix(ownerPID: pid, frame: frame) }
        typeText("git checkout -- . && git clean -fd")
        pressKey("return")
        log("discarded fix: \(st.summary)")
        st.status = .idle; st.summary = ""; st.screenshotPath = nil; saveState()
    }
    func resetToIdle() {
        st.status = .idle; st.pausedReason = nil; saveState()
    }
}
