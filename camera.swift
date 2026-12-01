// X mode — Day tracker: looks through the camera every N seconds and classifies the frame
// on-device with Apple Vision (free). Only frames Vision can't decide go to a cheap cloud model
// (Claude Haiku, 320 px JPEG, rate-limited). Frames are never written to disk.
// Log: ~/Library/Application Support/XMode/daylog/YYYY-MM-DD.jsonl
import Cocoa
import AVFoundation
import Vision
import UserNotifications

struct CameraConfig: Codable {
    var enabled = false
    var intervalSeconds = 60
    var pauseInPresentation = true          // the camera is yours during calls/interviews
    var cloudForUnclear = true
    var cloudMinMinutesBetween = 10         // at most one cloud call per 10 min
    var cloudModel = "claude-haiku-5-5"
    var deskStreakWarnMinutes = 90          // nudge after this long at the desk without a break
    var deskDailyWarnHours = 10.0
}

struct DayEntry: Codable { var t: String; var label: String; var source: String }

final class DayTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    weak var engine: Engine?
    var cfg: CameraConfig
    private var timer: Timer?
    private var session: AVCaptureSession?
    private let q = DispatchQueue(label: "xmode.camera")
    private var wantFrame = false
    private var lastCloud = Date.distantPast
    private(set) var streakStart: Date?
    private var warnedStreak = false
    private var warnedDaily = false
    private(set) var today: [String: Int] = [:]   // label -> seconds
    private(set) var last = "—"

    static let labels = ["at desk, on screen", "at desk, on phone", "at desk, looking away", "away", "someone else here"]

    init(engine: Engine) {
        self.engine = engine
        cfg = Store.load("camera.json", as: CameraConfig.self) ?? CameraConfig()
        super.init()
        Store.save(cfg, "camera.json")
        loadToday()
    }

    func start() { if cfg.enabled { schedule() } }
    func setEnabled(_ on: Bool) {
        cfg.enabled = on; Store.save(cfg, "camera.json")
        if on {
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { if ok { self.schedule() } } }
        } else { timer?.invalidate(); timer = nil; stopSession() }
    }
    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(15, cfg.intervalSeconds)), repeats: true) { [weak self] _ in self?.capture() }
        capture()
    }

    // MARK: capture (session runs only for the grab, so the camera light is off between frames)
    private func capture() {
        if cfg.pauseInPresentation, engine?.state.mode == .presentation { return }
        q.async {
            guard self.session == nil, let dev = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: dev) else { return }
            let s = AVCaptureSession()
            s.sessionPreset = .vga640x480
            let out = AVCaptureVideoDataOutput()
            out.setSampleBufferDelegate(self, queue: self.q)
            guard s.canAddInput(input), s.canAddOutput(out) else { return }
            s.addInput(input); s.addOutput(out)
            self.session = s
            self.skip = 8   // let exposure settle
            self.wantFrame = true
            s.startRunning()
        }
    }
    private var skip = 0
    private func stopSession() { q.async { self.session?.stopRunning(); self.session = nil } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard wantFrame else { return }
        if skip > 0 { skip -= 1; return }
        wantFrame = false
        guard let px = CMSampleBufferGetImageBuffer(sb) else { stopSession(); return }
        let label = classifyLocal(px)
        stopSession()
        if let l = label { record(l, "vision") }
        else if cfg.cloudForUnclear, Date().timeIntervalSince(lastCloud) > Double(cfg.cloudMinMinutesBetween * 60),
                let jpeg = smallJPEG(px) {
            lastCloud = Date()
            classifyCloud(jpeg) { [weak self] l in self?.record(l ?? "unclear", l == nil ? "none" : "haiku") }
        } else { record("unclear", "vision") }
    }

    // MARK: on-device
    private func classifyLocal(_ px: CVPixelBuffer) -> String? {
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = true
        let faces = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: px, options: [:])
        try? handler.perform([humans, faces])
        let h = humans.results?.count ?? 0
        let f = faces.results ?? []
        if h == 0 && f.isEmpty { return "away" }
        if f.count >= 2 || h >= 2 { return "someone else here" }
        if let face = f.first {
            let yaw = abs(face.yaw?.doubleValue ?? 0), pitch = face.pitch?.doubleValue ?? 0
            if yaw < 0.35 && pitch > -0.3 { return "at desk, on screen" }
            if pitch <= -0.3 { return nil }   // head down: phone or desk work -> let the cheap model decide
            return "at desk, looking away"
        }
        return nil  // body but no face: unclear
    }

    private func smallJPEG(_ px: CVPixelBuffer) -> Data? {
        let ci = CIImage(cvPixelBuffer: px)
        let scale = 320.0 / ci.extent.width
        let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(small, from: small.extent) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.6])
    }

    // MARK: cloud (Haiku, ~a few hundred tokens a call)
    private func classifyCloud(_ jpeg: Data, done: @escaping (String?) -> Void) {
        guard let key = Keychain.get("ANTHROPIC_API_KEY") else { done(nil); return }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        let prompt = "Webcam frame from a home office. Answer with exactly one of: " +
            DayTracker.labels.joined(separator: " | ") + ". No other words."
        let body: [String: Any] = [
            "model": cfg.cloudModel, "max_tokens": 12,
            "messages": [["role": "user", "content": [
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                ["type": "text", "text": prompt]]]]]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let d = data, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let content = j["content"] as? [[String: Any]], let text = content.first?["text"] as? String else { done(nil); return }
            let t = text.lowercased()
            done(DayTracker.labels.first { t.contains($0) })
        }.resume()
    }

    // MARK: log + nudges
    private var dayFile: URL {
        let d = Store.url("daylog"); try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return d.appendingPathComponent(f.string(from: Date()) + ".jsonl")
    }
    private func loadToday() {
        today = [:]
        guard let s = try? String(contentsOf: dayFile) else { return }
        for line in s.split(separator: "\n") {
            if let e = try? JSONDecoder().decode(DayEntry.self, from: Data(line.utf8)) { today[e.label, default: 0] += cfg.intervalSeconds }
        }
    }
    private func record(_ label: String, _ source: String) {
        DispatchQueue.main.async {
            if self.today.isEmpty && self.dayChanged() { self.warnedDaily = false }
            self.last = label
            self.today[label, default: 0] += self.cfg.intervalSeconds
            let e = DayEntry(t: isoString(Date()), label: label, source: source)
            if let d = try? JSONEncoder().encode(e), let line = String(data: d, encoding: .utf8) {
                if let h = try? FileHandle(forWritingTo: self.dayFile) { h.seekToEndOfFile(); h.write((line + "\n").data(using: .utf8)!); try? h.close() }
                else { try? (line + "\n").write(to: self.dayFile, atomically: true, encoding: .utf8) }
            }
            let atDesk = label.hasPrefix("at desk")
            if atDesk {
                if self.streakStart == nil { self.streakStart = Date(); self.warnedStreak = false }
            } else if label == "away" { self.streakStart = nil }
            if let s = self.streakStart, !self.warnedStreak,
               Date().timeIntervalSince(s) > Double(self.cfg.deskStreakWarnMinutes * 60) {
                self.warnedStreak = true
                self.notify("Time for a break", "You've been at the desk for \(self.cfg.deskStreakWarnMinutes)+ minutes without getting up.")
            }
            if !self.warnedDaily, Double(self.deskSeconds) / 3600 > self.cfg.deskDailyWarnHours {
                self.warnedDaily = true
                self.notify("Long day at the PC", String(format: "%.1f h at the desk today.", Double(self.deskSeconds) / 3600))
            }
        }
    }
    private var lastDay = ""
    private func dayChanged() -> Bool {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; let d = f.string(from: Date())
        defer { lastDay = d }; return d != lastDay
    }
    var deskSeconds: Int { today.filter { $0.key.hasPrefix("at desk") }.values.reduce(0, +) }
    func summary() -> String {
        func hm(_ s: Int) -> String { String(format: "%dh%02d", s / 3600, (s % 3600) / 60) }
        var s = "Today: \(hm(deskSeconds)) at desk"
        if let p = today["at desk, on phone"], p > 0 { s += " (\(hm(p)) on phone)" }
        if let a = today["away"] { s += " · \(hm(a)) away" }
        if let st = streakStart { s += " · streak \(Int(Date().timeIntervalSince(st) / 60)) min" }
        return s
    }
    func openToday() { NSWorkspace.shared.open(dayFile) }
    private func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent(); c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
