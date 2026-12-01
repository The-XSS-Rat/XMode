// X mode — VPN-look check: finds anything that can make this Mac look like it is behind a
// VPN or proxy (Chrome extensions with proxy/VPN powers in every profile, system proxies,
// connected VPN services, running VPN apps), except the allow-listed work tools.
// Chrome does not let another app switch an extension off, so each finding is a notification
// plus a menu item that opens that extension's page with its on/off switch.
// Settings: ~/Library/Application Support/XMode/vpnlook.json
import Cocoa
import UserNotifications

struct VPNLookConfig: Codable {
    var enabled = true
    var checkMinutes = 5
    /// Never flagged: name contains one of these, or the exact extension ID.
    var allowNameContains = ["alignerr", "labelbox", "hubstaff"]
    var allowExtensionIDs = ["kklgkbdijlcaihafjlofkdcmdbejmeic"]   // Alignerr Connect Extension
    /// An enabled extension asking for one of these Chrome permissions can route or mask traffic.
    var flagPermissions = ["proxy", "vpnProvider"]
    var flagNameContains = ["vpn", "proxy", "unblock", "hide my ip", "hide ip", "ip changer", "change ip",
                            "location spoof", "location guard", "geo spoof", "webrtc"]
    var vpnAppNameContains = ["vpn", "warp", "tailscale", "wireguard", "mullvad", "proton", "surfshark",
                              "tunnelblick", "viscosity", "gologin", "multilogin", "adspower"]
}

struct VPNFinding {
    var key: String
    var title: String
    var extensionID: String? = nil
}

final class VPNLook {
    var cfg: VPNLookConfig
    var findings: [VPNFinding] = []
    private var timer: Timer?
    private var announced: Set<String> = []
    var onChange: (() -> Void)?

    init() {
        if let c = Store.load("vpnlook.json", as: VPNLookConfig.self) { cfg = c }
        else {
            cfg = VPNLookConfig()
            if !FileManager.default.fileExists(atPath: Store.url("vpnlook.json").path) { Store.save(cfg, "vpnlook.json") }
        }
    }

    func start() { apply() }
    func setEnabled(_ on: Bool) {
        cfg.enabled = on
        Store.save(cfg, "vpnlook.json")
        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        apply()
    }
    private func apply() {
        timer?.invalidate(); timer = nil
        findings = []
        guard cfg.enabled else { onChange?(); return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(1, cfg.checkMinutes) * 60), repeats: true) { [weak self] _ in
            self?.check(notify: true)
        }
        check(notify: true)
    }

    private func allowed(_ name: String, _ id: String) -> Bool {
        if ProcessInfo.processInfo.environment["XMODE_VPN_NOALLOW"] != nil { return false }
        return cfg.allowExtensionIDs.contains(id) || cfg.allowNameContains.contains { name.localizedCaseInsensitiveContains($0) }
    }

    @discardableResult
    func check(notify: Bool = false) -> [VPNFinding] {
        var out = scanChromeExtensions() + scanSystem()
        out.sort { $0.key < $1.key }
        findings = out
        if notify {
            for f in out where !announced.contains(f.key) {
                let c = UNMutableNotificationContent()
                c.title = "X mode: this can look like a VPN"
                c.body = f.title + (f.extensionID != nil ? " Switch it off from the X mode menu." : "")
                c.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "vpn-" + f.key, content: c, trigger: nil))
            }
            announced = Set(out.map { $0.key })   // a fixed item is announced again if it comes back
        }
        onChange?()
        return out
    }

    // MARK: Chrome extensions, every profile

    private func json(_ url: URL) -> [String: Any]? {
        guard var data = try? Data(contentsOf: url) else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func displayName(_ manifest: [String: Any], _ dir: URL) -> String {
        let raw = (manifest["name"] as? String) ?? "?"
        guard raw.hasPrefix("__MSG_"), raw.hasSuffix("__") else { return raw }
        let key = String(raw.dropFirst(6).dropLast(2)).lowercased()
        let locales = [(manifest["default_locale"] as? String) ?? "en", "en", "en_US", "en_GB"]
        for loc in locales {
            guard let m = json(dir.appendingPathComponent("_locales/\(loc)/messages.json")) else { continue }
            for (k, v) in m where k.lowercased() == key {
                if let s = (v as? [String: Any])?["message"] as? String { return s }
            }
        }
        return raw
    }

    private func scanChromeExtensions() -> [VPNFinding] {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
        var out: [VPNFinding] = []
        for profile in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
            let extRoot = profile.appendingPathComponent("Extensions")
            guard let ids = try? fm.contentsOfDirectory(atPath: extRoot.path) else { continue }
            var settings: [String: Any] = [:]
            for file in ["Secure Preferences", "Preferences"] {
                if let s = ((json(profile.appendingPathComponent(file))?["extensions"] as? [String: Any])?["settings"]) as? [String: Any] {
                    settings.merge(s) { a, _ in a }
                }
            }
            for id in ids {
                // Off already? Chrome records why an extension is disabled; anything there means off.
                if let s = settings[id] as? [String: Any] {
                    if let n = s["disable_reasons"] as? Int, n != 0 { continue }
                    if let a = s["disable_reasons"] as? [Any], !a.isEmpty { continue }
                }
                let versions = ((try? fm.contentsOfDirectory(atPath: extRoot.appendingPathComponent(id).path)) ?? []).sorted()
                guard let v = versions.last else { continue }
                let dir = extRoot.appendingPathComponent(id).appendingPathComponent(v)
                guard let manifest = json(dir.appendingPathComponent("manifest.json")) else { continue }
                let name = displayName(manifest, dir)
                if allowed(name, id) { continue }
                let perms = ((manifest["permissions"] as? [Any]) ?? []) + ((manifest["optional_permissions"] as? [Any]) ?? [])
                let hitPerm = perms.compactMap { $0 as? String }.first { cfg.flagPermissions.contains($0) }
                let hitName = cfg.flagNameContains.first { name.localizedCaseInsensitiveContains($0) }
                guard hitPerm != nil || hitName != nil else { continue }
                let why = hitPerm.map { "has the \"\($0)\" permission" } ?? "name suggests a VPN or proxy"
                out.append(VPNFinding(key: "ext|\(profile.lastPathComponent)|\(id)",
                                      title: "Chrome extension \"\(name)\" (\(profile.lastPathComponent)) \(why).", extensionID: id))
            }
        }
        return out
    }

    // MARK: System-level

    private func scanSystem() -> [VPNFinding] {
        var out: [VPNFinding] = []
        let proxy = shell("/usr/sbin/scutil", ["--proxy"])
        for (key, label) in [("HTTPEnable", "HTTP proxy"), ("HTTPSEnable", "HTTPS proxy"), ("SOCKSEnable", "SOCKS proxy"), ("ProxyAutoConfigEnable", "proxy auto-config")] {
            if proxy.range(of: "\(key)\\s*:\\s*1", options: .regularExpression) != nil {
                out.append(VPNFinding(key: "sys|\(key)", title: "A system-wide \(label) is switched on (System Settings › Network)."))
            }
        }
        for line in shell("/usr/sbin/scutil", ["--nc", "list"]).split(separator: "\n") where line.contains("(Connected)") {
            let name = line.split(separator: "\"").dropFirst().first.map(String.init) ?? "a VPN service"
            out.append(VPNFinding(key: "vpn|\(name)", title: "VPN connection \"\(name)\" is connected."))
        }
        for app in NSWorkspace.shared.runningApplications {
            guard let name = app.localizedName, app.activationPolicy != .prohibited else { continue }
            if cfg.allowNameContains.contains(where: { name.localizedCaseInsensitiveContains($0) }) { continue }
            if cfg.vpnAppNameContains.contains(where: { name.localizedCaseInsensitiveContains($0) }) {
                out.append(VPNFinding(key: "app|\(name)", title: "\(name) is running."))
            }
        }
        return out
    }

    func open(_ f: VPNFinding) {
        if let id = f.extensionID {
            _ = runAppleScript("tell application id \"\(chromeID)\"\nactivate\nif (count of windows) is 0 then make new window\ntell front window to make new tab with properties {URL:\"chrome://extensions/?id=\(id)\"}\nend tell")
        } else if let u = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }
}
