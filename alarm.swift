// X mode — alarms: a wake-up alarm (maxes volume and keeps ringing until stopped at the Mac —
// deliberately no snooze, since the point is you have to get up) plus gentler reminder alarms
// (garbage day, call the kid) that just post a notification. If you're already active at the
// keyboard when a wake-up alarm fires, it holds back the full-blast treatment so it doesn't
// startle you — someone already up and working doesn't need to be dragged out of bed.
// Settings: ~/Library/Application Support/XMode/alarms.json
import Cocoa
import UserNotifications
import CoreGraphics

enum AlarmKind: String, Codable {
    case wake       // loud: maxes volume, rings until stopped at the Mac, no snooze
    case reminder   // gentle: a single notification
}

struct Alarm: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var hour: Int            // 0-23, local time
    var minute: Int          // 0-59
    var label: String = ""
    var kind: AlarmKind = .wake
    /// Calendar weekday numbers (1=Sun ... 7=Sat). Empty = one-time; disables itself after firing.
    var repeatDays: Set<Int> = []
    var enabled: Bool = true

    var timeText: String {
        String(format: "%02d:%02d", hour, minute)
    }
    var daysText: String {
        if repeatDays.isEmpty { return "once" }
        if repeatDays.count == 7 { return "every day" }
        if repeatDays == Set([2, 3, 4, 5, 6]) { return "weekdays" }
        if repeatDays == Set([1, 7]) { return "weekends" }
        let names = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return repeatDays.sorted().map { names[$0] }.joined(separator: " ")
    }
}

/// Seconds since the last keyboard/mouse/trackpad event, system-wide — used to tell whether
/// Wesley is actively at the Mac right now (as opposed to asleep elsewhere in the house).
func systemIdleSeconds() -> Double {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: 0xFFFFFFFF)!)
}

final class Alarms {
    private(set) var alarms: [Alarm]
    private(set) var isRinging = false
    private(set) var ringingLabel = ""
    private var tickTimer: Timer?
    private var ringTimer: Timer?
    private var sleepAssertion: NSObjectProtocol?
    private var firedThisMinute: [String: String] = [:]   // alarm id -> "yyyy-M-d H:m" already fired
    var onChange: (() -> Void)?

    init() {
        if let a = Store.load("alarms.json", as: [Alarm].self) {
            alarms = a
        } else {
            // Seeded on first run, per Wesley's ask — editable/removable from the menu afterwards.
            alarms = [
                Alarm(hour: 20, minute: 0, label: "Put out the garbage", kind: .reminder, repeatDays: [4]),
                Alarm(hour: 19, minute: 0, label: "Call kid", kind: .reminder, repeatDays: [1, 2, 3, 4, 5, 6, 7]),
            ]
            Store.save(alarms, "alarms.json")
        }
    }
    private func save() { Store.save(alarms, "alarms.json") }

    func start() {
        tickTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    func add(_ a: Alarm) { alarms.append(a); save(); onChange?() }
    func remove(_ id: String) { alarms.removeAll { $0.id == id }; save(); onChange?() }
    func setEnabled(_ id: String, _ on: Bool) {
        guard let i = alarms.firstIndex(where: { $0.id == id }) else { return }
        alarms[i].enabled = on; save(); onChange?()
    }

    /// The soonest upcoming fire time among enabled alarms, looking up to a week ahead.
    var nextFire: (alarm: Alarm, date: Date)? {
        let now = Date(); let cal = Calendar.current
        return alarms.filter { $0.enabled }.compactMap { a -> (Alarm, Date)? in
            for dayOffset in 0..<8 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: now) else { continue }
                var c = cal.dateComponents([.year, .month, .day], from: day)
                c.hour = a.hour; c.minute = a.minute; c.second = 0
                guard let candidate = cal.date(from: c), candidate > now else { continue }
                if !a.repeatDays.isEmpty && !a.repeatDays.contains(cal.component(.weekday, from: candidate)) { continue }
                return (a, candidate)
            }
            return nil
        }.min { $0.1 < $1.1 }
    }

    private func tick() {
        let now = Date(); let cal = Calendar.current
        let hour = cal.component(.hour, from: now), minute = cal.component(.minute, from: now)
        let weekday = cal.component(.weekday, from: now)
        let key = "\(cal.component(.year, from: now))-\(cal.component(.month, from: now))-\(cal.component(.day, from: now)) \(hour):\(minute)"
        for a in alarms where a.enabled {
            guard a.hour == hour, a.minute == minute else { continue }
            guard a.repeatDays.isEmpty || a.repeatDays.contains(weekday) else { continue }
            guard firedThisMinute[a.id] != key else { continue }
            firedThisMinute[a.id] = key
            fire(a)
        }
        // Keep the Mac from idle-sleeping through the last stretch before the nearest alarm
        // (lid open + on power only — macOS still sleeps on lid-close regardless). Released
        // again once we're past it, so it's not holding the display awake all night for nothing.
        if let next = nextFire, next.date.timeIntervalSinceNow < 120 {
            beginSleepAssertion()
        } else if !isRinging {
            endSleepAssertion()
        }
    }

    private func beginSleepAssertion() {
        guard sleepAssertion == nil else { return }
        sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated], reason: "X mode alarm about to ring")
    }
    private func endSleepAssertion() {
        guard let t = sleepAssertion else { return }
        ProcessInfo.processInfo.endActivity(t)
        sleepAssertion = nil
    }

    private func fire(_ a: Alarm) {
        if a.repeatDays.isEmpty { setEnabled(a.id, false) }   // one-time: don't fire again
        let userAtKeyboard = systemIdleSeconds() < 60
        let goLoud = a.kind == .wake && !userAtKeyboard
        if goLoud {
            isRinging = true
            ringingLabel = a.label.isEmpty ? "Alarm" : a.label
            beginSleepAssertion()
            runAppleScript("set volume output volume 100")
            runAppleScript("set volume without output muted")
            ringTimer?.invalidate()
            ringTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in NSSound.beep() }
        } else {
            NSSound.beep()   // one gentle beep — either a plain reminder, or he's already up
        }
        notify(a, heldBackBecauseActive: a.kind == .wake && userAtKeyboard)
        onChange?()
    }

    private func notify(_ a: Alarm, heldBackBecauseActive: Bool) {
        let n = UNUserNotificationCenter.current()
        n.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = (a.kind == .wake ? "⏰ " : "🔔 ") + (a.label.isEmpty ? "Alarm" : a.label)
        content.body = a.kind != .wake ? "Reminder"
            : heldBackBecauseActive ? "Wake-up alarm — kept it quiet, looked like you were already at the Mac."
            : "Go stop it at the Mac — it won't stop itself."
        content.sound = .default
        n.add(UNNotificationRequest(identifier: "xmode-alarm-\(a.id)-\(Int(Date().timeIntervalSince1970))",
                                     content: content, trigger: nil))
    }

    func stopRinging() {
        guard isRinging else { return }
        isRinging = false
        ringingLabel = ""
        ringTimer?.invalidate(); ringTimer = nil
        if nextFire.map({ $0.date.timeIntervalSinceNow >= 120 }) ?? true { endSleepAssertion() }
        onChange?()
    }
}
