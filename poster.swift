// X mode — Rat Poster window: queue, posted, sales/share/free posts, lessons, config, logs.
// The work is done by poster/engine.py (bundled in Resources), which runs Claude Code jobs
// that drive the posting Chrome via Playwright. Data: ~/Library/Application Support/XMode/poster/
import Cocoa
import SwiftUI
import Security
import UniformTypeIdentifiers

// MARK: - Keychain

enum Keychain {
    static let service = "com.thexssrat.xmode.poster"
    private static func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    @discardableResult static func set(_ account: String, _ value: String) -> Bool {
        SecItemDelete(base(account) as CFDictionary)
        var q = base(account)
        q[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    static func get(_ account: String) -> String? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }
}

// MARK: - Data (shared JSON with engine.py; dates are ISO strings "yyyy-MM-ddTHH:mm:ssZ")

struct QueueItem: Codable, Identifiable {
    var id: String
    var kind: String            // sales | share | free
    var title: String
    var product: String?
    var link: String?
    var instructions: String
    var images: [String]
    var when: String
    var platforms: [String]
    var status: String          // queued | posting | posted | failed
}
struct Checkpoint: Codable {
    var views: Int?; var likes: Int?; var reposts: Int?; var replies: Int?
    var couponUses: Int?; var revenue: Double?; var at: String?
}
struct PostedRow: Codable, Identifiable {
    var id: String
    var queueId: String?
    var kind: String?
    var title: String?
    var product: String?
    var platform: String?
    var url: String?
    var code: String?
    var text: String?
    var posted: Bool?
    var error: String?
    var postedAt: String
    var checkpoints: [String: Checkpoint]
}
struct LessonRow: Codable, Identifiable {
    var id: String; var text: String; var evidence: String?; var status: String; var created: String?
}
struct PosterConfig: Codable {
    var claudePath: String = "claude"
    var postModel: String = "opus"
    var trackModel: String = "sonnet"
    var chromePath: String = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    var chromeProfileDir: String = ""
    var cdpPort: Int = 9222
    var mediaFolder: String = ""
    var podiaAdminURL: String = "https://app.podia.com"
    var platformURLs: [String: String] = [:]
    var profileURLs: [String: String] = [:]
    var popularProducts: [String] = ["950"]
    var defaultPlatforms: [String] = ["x", "linkedin", "facebook", "youtube"]
    var couponDiscountPercent: Int = 10
    var couponValidDays: Int = 14
    var maxBrowserActions: Int = 80
    var secretNames: [String] = ["ANTHROPIC_API_KEY"]
    var keyTargets: [String] = []
    // Written by engine.py; optional so older config files still load and edits survive a save.
    var productURLs: [String: String]?
    var productFacts: [String: String]?
    var writeModel: String?
    var lessonsModel: String?
    var maxOutputTokens: Int?
    var useBatch: Bool?
    var dryRun: Bool?
}

let isoFmt: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
func isoString(_ d: Date) -> String { isoFmt.string(from: d) }
func isoDate(_ s: String) -> Date? { isoFmt.date(from: s) }
func shortDate(_ s: String) -> String {
    guard let d = isoDate(s) else { return s }
    let f = DateFormatter(); f.dateFormat = "EEE d MMM HH:mm"; return f.string(from: d)
}
let allPlatforms = ["x", "linkedin", "facebook", "youtube"]
let platformName = ["x": "X", "linkedin": "LinkedIn", "facebook": "Facebook", "youtube": "YouTube"]

// MARK: - Store

final class PosterStore: ObservableObject {
    static let dir: URL = {
        let d = Store.url("poster")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    @Published var queue: [QueueItem] = []
    @Published var posted: [PostedRow] = []
    @Published var lessons: [LessonRow] = []
    @Published var config = PosterConfig()
    @Published var logText = ""
    @Published var keysTodo: [String] = []
    @Published var busy = false
    private var timer: Timer?
    private var tickTimer: Timer?

    init() {
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.reload() }
        // engine tick: due posts, 1/4/24/72 h tracking, daily lessons
        tickTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.run(["tick"]) }
        if !FileManager.default.fileExists(atPath: PosterStore.dir.appendingPathComponent("config.json").path) {
            run(["lessons"]) // first run writes the default config.json
        }
    }

    private func read<T: Decodable>(_ name: String, _ t: T.Type) -> T? {
        guard let d = try? Data(contentsOf: PosterStore.dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    private func write<T: Encodable>(_ v: T, _ name: String) {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? e.encode(v) { try? d.write(to: PosterStore.dir.appendingPathComponent(name), options: .atomic) }
    }

    func reload() {
        queue = (read("queue.json", [QueueItem].self) ?? []).sorted { $0.when < $1.when }
        posted = (read("posted.json", [PostedRow].self) ?? []).sorted { $0.postedAt > $1.postedAt }
        lessons = read("lessons.json", [LessonRow].self) ?? []
        if let c = read("config.json", PosterConfig.self) { config = c }
        keysTodo = read("keys-todo.json", [String].self) ?? []
        if let s = try? String(contentsOf: PosterStore.dir.appendingPathComponent("engine.log")) {
            logText = s.split(separator: "\n").suffix(400).joined(separator: "\n")
        }
        importSecretsInbox()
    }

    /// Keys the bot created land in secrets-inbox.json; move them into the Keychain and delete the file.
    private func importSecretsInbox() {
        let url = PosterStore.dir.appendingPathComponent("secrets-inbox.json")
        guard let d = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: d) else { return }
        for (k, v) in dict where !v.isEmpty {
            Keychain.set(k, v)
            if !config.secretNames.contains(k) { config.secretNames.append(k) }
        }
        try? FileManager.default.removeItem(at: url)
        saveConfig()
    }

    func saveConfig() { write(config, "config.json") }
    func saveQueue() { write(queue, "queue.json") }
    func saveLessons() { write(lessons, "lessons.json") }

    func enqueue(kind: String, title: String, product: String?, link: String?, instructions: String,
                 images: [String], when: Date, platforms: [String], postNow: Bool) {
        let item = QueueItem(id: String(UUID().uuidString.prefix(10)).lowercased(), kind: kind, title: title,
                             product: product, link: link, instructions: instructions, images: images,
                             when: isoString(postNow ? Date() : when), platforms: platforms, status: "queued")
        queue.append(item); saveQueue()
        if postNow { run(["post", item.id]) }
    }
    func removeQueued(_ id: String) { queue.removeAll { $0.id == id }; saveQueue() }

    var engineURL: URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("poster/engine.py"),
           FileManager.default.fileExists(atPath: r.path) { return r }
        // running from the source folder
        let src = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("poster/engine.py")
        return FileManager.default.fileExists(atPath: src.path) ? src : nil
    }

    /// Runs engine.py with Keychain secrets passed as environment variables (never written to disk).
    func run(_ args: [String]) {
        guard let engine = engineURL else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", engine.path] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.npm-global/bin"
        for name in config.secretNames { if let v = Keychain.get(name) { env[name] = v } }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        DispatchQueue.main.async { self.busy = true }
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.busy = false; self?.reload() } }
        try? p.run()
    }
}

// MARK: - Views

struct PlatformPicker: View {
    @Binding var selected: Set<String>
    var body: some View {
        HStack {
            ForEach(allPlatforms, id: \.self) { p in
                Toggle(platformName[p] ?? p, isOn: Binding(
                    get: { selected.contains(p) },
                    set: { on in if on { selected.insert(p) } else { selected.remove(p) } }))
            }
        }
    }
}

struct WhenPicker: View {
    @Binding var when: Date
    @Binding var now: Bool
    var body: some View {
        HStack {
            Toggle("Post now", isOn: $now)
            if !now { DatePicker("When", selection: $when) }
        }
    }
}

func pickImages() -> [String] {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.image, .movie]
    return panel.runModal() == .OK ? panel.urls.map { $0.path } : []
}

struct QueueTab: View {
    @ObservedObject var store: PosterStore
    var body: some View {
        List {
            if store.queue.filter({ $0.status != "posted" }).isEmpty { Text("Nothing queued.").foregroundColor(.secondary) }
            ForEach(store.queue.filter { $0.status != "posted" }) { q in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(q.kind.uppercased()) · \(q.title)").bold()
                        Text(shortDate(q.when) + " · " + q.platforms.map { platformName[$0] ?? $0 }.joined(separator: ", "))
                            .font(.caption).foregroundColor(.secondary)
                        if !q.instructions.isEmpty { Text(q.instructions).font(.caption).lineLimit(2) }
                    }
                    Spacer()
                    Text(q.status).font(.caption).padding(4).background(Color.secondary.opacity(0.15)).cornerRadius(4)
                    Button("Post now") { store.run(["post", q.id]) }.disabled(q.status == "posting")
                    Button("Remove") { store.removeQueued(q.id) }
                }
            }
        }
    }
}

struct PostedTab: View {
    @ObservedObject var store: PosterStore
    func cell(_ r: PostedRow, _ h: String) -> String {
        guard let c = r.checkpoints[h] else { return "—" }
        var parts: [String] = []
        if let v = c.views { parts.append("\(v)👁") }
        if let l = c.likes { parts.append("\(l)♥") }
        if let s = c.reposts { parts.append("\(s)↻") }
        if let rp = c.replies { parts.append("\(rp)💬") }
        if let u = c.couponUses { parts.append("\(u) sales") }
        if let rev = c.revenue, rev > 0 { parts.append(String(format: "€%.0f", rev)) }
        return parts.isEmpty ? "–" : parts.joined(separator: " ")
    }
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Tracked at 1 h, 4 h, 24 h and 72 h after posting.").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Track now") { store.run(["track", "--force"]) }
            }.padding([.horizontal, .top])
            List {
                HStack {
                    Text("Post").frame(width: 220, alignment: .leading)
                    Text("Code").frame(width: 130, alignment: .leading)
                    ForEach(["1", "4", "24", "72"], id: \.self) { Text("\($0) h").frame(width: 120, alignment: .leading) }
                }.font(.caption.bold())
                ForEach(store.posted) { r in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(r.title ?? "post").lineLimit(1)
                            HStack(spacing: 4) {
                                Text((platformName[r.platform ?? ""] ?? r.platform ?? "") + " · " + shortDate(r.postedAt))
                                if let u = r.url, let url = URL(string: u) { Link("open", destination: url) }
                                if r.posted == false { Text("failed: \(r.error ?? "")").foregroundColor(.red) }
                            }.font(.caption).foregroundColor(.secondary)
                        }.frame(width: 220, alignment: .leading)
                        Text(r.code ?? "—").font(.system(.caption, design: .monospaced)).frame(width: 130, alignment: .leading)
                        ForEach(["1", "4", "24", "72"], id: \.self) { h in
                            Text(cell(r, h)).font(.caption).frame(width: 120, alignment: .leading)
                        }
                    }
                }
            }
        }
    }
}

struct SalesTab: View {
    @ObservedObject var store: PosterStore
    @SwiftUI.State var product = ""
    @SwiftUI.State var newItem = false
    @SwiftUI.State var newName = ""
    @SwiftUI.State var instructions = "Why this is worth joining, what is in it, one clear call to action."
    @SwiftUI.State var when = Date().addingTimeInterval(3600)
    @SwiftUI.State var now = false
    @SwiftUI.State var platforms: Set<String> = Set(allPlatforms)
    var body: some View {
        Form {
            Picker("Product", selection: $product) {
                ForEach(store.config.popularProducts, id: \.self) { Text($0).tag($0) }
            }.disabled(newItem)
            Toggle("New item (not in the list)", isOn: $newItem)
            if newItem { TextField("Product number or name", text: $newName) }
            Text("Instructions for this post").font(.caption)
            TextEditor(text: $instructions).frame(minHeight: 110).border(Color.secondary.opacity(0.3))
            WhenPicker(when: $when, now: $now)
            PlatformPicker(selected: $platforms)
            Text("Written by one API call from the approved product facts in config.json. No coupons are created.")
                .font(.caption).foregroundColor(.secondary)
            Button(now ? "Post now" : "Add to Posts to come") {
                let p = newItem ? newName : product
                store.enqueue(kind: "sales", title: "Sales: \(p)", product: p, link: nil, instructions: instructions,
                              images: [], when: when, platforms: Array(platforms), postNow: now)
            }.disabled((newItem ? newName : product).isEmpty || platforms.isEmpty)
        }
        .padding()
        .onAppear { if product.isEmpty { product = store.config.popularProducts.first ?? "" } }
    }
}

struct ShareTab: View {
    @ObservedObject var store: PosterStore
    @SwiftUI.State var link = ""
    @SwiftUI.State var useInstructions = false
    @SwiftUI.State var text = ""
    @SwiftUI.State var when = Date().addingTimeInterval(3600)
    @SwiftUI.State var now = false
    @SwiftUI.State var platforms: Set<String> = Set(allPlatforms)
    var body: some View {
        Form {
            TextField("Link to promote (Medium, YouTube, a post, a Podia page…)", text: $link)
            Picker("Text", selection: $useInstructions) {
                Text("My own text").tag(false)
                Text("Instructions for the bot").tag(true)
            }.pickerStyle(.segmented)
            TextEditor(text: $text).frame(minHeight: 110).border(Color.secondary.opacity(0.3))
            WhenPicker(when: $when, now: $now)
            PlatformPicker(selected: $platforms)
            Button(now ? "Share now" : "Add to Posts to come") {
                let instr = useInstructions ? text : "Use this text as written, only fit it per platform: \(text)"
                store.enqueue(kind: "share", title: "Share: \(link)", product: nil, link: link, instructions: instr,
                              images: [], when: when, platforms: Array(platforms), postNow: now)
            }.disabled(link.isEmpty || platforms.isEmpty)
        }.padding()
    }
}

struct FreeTab: View {
    @ObservedObject var store: PosterStore
    @SwiftUI.State var title = ""
    @SwiftUI.State var text = ""
    @SwiftUI.State var images: [String] = []
    @SwiftUI.State var when = Date().addingTimeInterval(3600)
    @SwiftUI.State var now = false
    @SwiftUI.State var platforms: Set<String> = Set(allPlatforms)
    var body: some View {
        Form {
            TextField("Short title (for your tables)", text: $title)
            TextEditor(text: $text).frame(minHeight: 140).border(Color.secondary.opacity(0.3))
            HStack {
                Button("Add images…") { images += pickImages() }
                Text(images.isEmpty ? "No images" : images.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
                    .font(.caption).lineLimit(1)
                if !images.isEmpty { Button("Clear") { images = [] } }
            }
            WhenPicker(when: $when, now: $now)
            PlatformPicker(selected: $platforms)
            Button(now ? "Post now" : "Add to Posts to come") {
                store.enqueue(kind: "free", title: title.isEmpty ? String(text.prefix(40)) : title, product: nil, link: nil,
                              instructions: text, images: images, when: when, platforms: Array(platforms), postNow: now)
            }.disabled(text.isEmpty || platforms.isEmpty)
        }.padding()
    }
}

struct LessonsTab: View {
    @ObservedObject var store: PosterStore
    func setStatus(_ id: String, _ s: String) {
        if let i = store.lessons.firstIndex(where: { $0.id == id }) { store.lessons[i].status = s; store.saveLessons() }
    }
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Learned daily from engagement + sales. Accepted lessons go into every new post's prompt.")
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Learn now") { store.run(["lessons"]) }
            }.padding([.horizontal, .top])
            List {
                ForEach(store.lessons.filter { $0.status != "dismissed" }) { l in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading) {
                            Text(l.text).bold()
                            if let e = l.evidence { Text(e).font(.caption).foregroundColor(.secondary) }
                        }
                        Spacer()
                        if l.status == "accepted" {
                            Text("in use").font(.caption).foregroundColor(.green)
                            Button("Stop") { setStatus(l.id, "suggested") }
                        } else {
                            Button("Accept") { setStatus(l.id, "accepted") }
                            Button("Dismiss") { setStatus(l.id, "dismissed") }
                        }
                    }
                }
            }
        }
    }
}

/// One Keychain secret: shows whether a value is set, with its own field + Save + Delete,
/// so updating an existing secret (e.g. ANTHROPIC_API_KEY) needs no retyping of its name.
struct SecretRow: View {
    @ObservedObject var store: PosterStore
    let name: String
    @SwiftUI.State private var value = ""
    @SwiftUI.State private var savedFlash = false
    var body: some View {
        HStack {
            Text(name).font(.system(.body, design: .monospaced)).frame(minWidth: 170, alignment: .leading)
            Text(Keychain.get(name) == nil ? "not set" : "saved")
                .font(.caption)
                .foregroundColor(Keychain.get(name) == nil ? .orange : .green)
                .frame(width: 50, alignment: .leading)
            SecureField(Keychain.get(name) == nil ? "paste value here" : "replace value…", text: $value)
            Button(savedFlash ? "Saved ✓" : "Save") {
                guard !value.isEmpty else { return }
                let ok = Keychain.set(name, value)
                value = ""
                savedFlash = ok
                if ok { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { savedFlash = false } }
            }
            Button("Delete") {
                Keychain.delete(name)
                store.config.secretNames.removeAll { $0 == name }
                store.saveConfig()
            }
        }
    }
}

struct ConfigTab: View {
    @ObservedObject var store: PosterStore
    @SwiftUI.State var newSecretName = ""
    @SwiftUI.State var products = ""
    func urlBinding(_ key: String, _ profile: Bool) -> Binding<String> {
        Binding(get: { (profile ? store.config.profileURLs : store.config.platformURLs)[key] ?? "" },
                set: { v in if profile { store.config.profileURLs[key] = v } else { store.config.platformURLs[key] = v } })
    }
    var body: some View {
        ScrollView {
            Form {
                Section(header: Text("Locations").bold()) {
                    TextField("Media folder", text: $store.config.mediaFolder)
                    TextField("Posting Chrome profile folder", text: $store.config.chromeProfileDir)
                    TextField("Chrome app binary", text: $store.config.chromePath)
                    TextField("Claude Code CLI", text: $store.config.claudePath)
                    TextField("Podia admin URL", text: $store.config.podiaAdminURL)
                }
                Section(header: Text("Social media URLs to open").bold()) {
                    ForEach(allPlatforms, id: \.self) { p in
                        TextField("\(platformName[p] ?? p) composer", text: urlBinding(p, false))
                        TextField("\(platformName[p] ?? p) profile (duplicate check)", text: urlBinding(p, true))
                    }
                }
                Section(header: Text("Posting").bold()) {
                    TextField("Popular products (comma-separated)", text: $products)
                    Toggle("Dry run: fill the composers, I press Post myself", isOn: Binding(
                        get: { store.config.dryRun ?? true }, set: { store.config.dryRun = $0 }))
                    Toggle("Write scheduled posts ahead with the Batch API (half price)", isOn: Binding(
                        get: { store.config.useBatch ?? true }, set: { store.config.useBatch = $0 }))
                    TextField("Model for Claude Code jobs (keys)", text: $store.config.postModel)
                    TextField("Model for tracking/lessons", text: $store.config.trackModel)
                    Stepper("Coupon discount: \(store.config.couponDiscountPercent)%", value: $store.config.couponDiscountPercent, in: 0...100)
                    Stepper("Coupon valid: \(store.config.couponValidDays) days", value: $store.config.couponValidDays, in: 1...90)
                    Stepper("Max browser actions per job: \(store.config.maxBrowserActions)", value: $store.config.maxBrowserActions, in: 20...300, step: 10)
                }
                HStack {
                    Button("Save configuration") {
                        store.config.popularProducts = products.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        store.saveConfig()
                    }
                    Button("Start posting Chrome") { store.run(["chrome"]) }
                }
                Section(header: Text("Secrets (macOS Keychain)").bold()) {
                    ForEach(store.config.secretNames, id: \.self) { n in
                        SecretRow(store: store, name: n)
                    }
                    HStack {
                        TextField("NAME of a new secret (e.g. META_PAGE_TOKEN)", text: $newSecretName)
                        Button("Add") {
                            let n = newSecretName.trimmingCharacters(in: .whitespaces)
                            guard !n.isEmpty, !store.config.secretNames.contains(n) else { return }
                            store.config.secretNames.append(n)
                            store.saveConfig()
                            newSecretName = ""
                        }
                    }
                    Button("Let the bot create API keys where it can") { store.run(["keys"]) }
                    ForEach(store.keysTodo, id: \.self) { Text("• " + $0).font(.caption) }
                }
            }.padding()
        }
        .onAppear { products = store.config.popularProducts.joined(separator: ", ") }
    }
}

struct LogsTab: View {
    @ObservedObject var store: PosterStore
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button("Run tick now") { store.run(["tick"]) }
                Button("Open last job output") { NSWorkspace.shared.open(PosterStore.dir.appendingPathComponent("last-job.txt")) }
                Button("Open data folder") { NSWorkspace.shared.open(PosterStore.dir) }
                if store.busy { ProgressView().scaleEffect(0.5); Text("engine running…").font(.caption) }
            }.padding([.horizontal, .top])
            ScrollView { Text(store.logText).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding() }
        }
    }
}

struct PosterView: View {
    @ObservedObject var store: PosterStore
    var body: some View {
        TabView {
            QueueTab(store: store).tabItem { Text("Posts to come") }
            PostedTab(store: store).tabItem { Text("Posted") }
            SalesTab(store: store).tabItem { Text("Sales post") }
            ShareTab(store: store).tabItem { Text("Share the Rat Pack") }
            FreeTab(store: store).tabItem { Text("Free text post") }
            LessonsTab(store: store).tabItem { Text("Lessons") }
            ConfigTab(store: store).tabItem { Text("Configuration") }
            LogsTab(store: store).tabItem { Text("Logs") }
        }
        .frame(minWidth: 980, minHeight: 640)
    }
}

final class PosterWindow {
    let store = PosterStore()
    private var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Rat Poster"
            w.contentViewController = NSHostingController(rootView: PosterView(store: store))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
