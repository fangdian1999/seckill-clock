import Foundation
import UIKit
import UserNotifications

/// 主界面状态机：校准、倒计时显示、到点提醒。
/// 云编译精简版：不含 ActivityKit 灵动岛/锁屏实时活动。
@MainActor
final class CountdownManager: ObservableObject {
    static let shared = CountdownManager()

    @Published private(set) var nowText = "--:--:--"
    @Published private(set) var remainingText = "--:--"
    @Published private(set) var calibrationText = "未校准 · 正在获取标准时间"
    @Published private(set) var isCalibrated = false

    @Published var eventName: String {
        didSet { SharedStore.eventName = eventName }
    }
    @Published var targetDate: Date {
        didSet {
            SharedStore.targetDate = targetDate
            targetSecond = Calendar(identifier: .gregorian).component(.second, from: targetDate)
            notifiedZero = false
        }
    }
    @Published var targetSecond: Int = 0

    private var ticker: Timer?
    private var notifiedZero = false

    private let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private init() {
        let stored = SharedStore.targetDate
        let initial = stored ?? Self.nextTenMinuteBoundary()
        self.targetDate = initial
        // init 阶段给属性赋值不会触发 didSet，这里必须手动同步到 SharedStore，
        // 否则悬浮窗（画中画合成队列里独立读取）拿到的目标时间是 nil，倒计时恒为 00:00。
        SharedStore.targetDate = initial
        self.eventName = SharedStore.eventName
        SharedStore.eventName = self.eventName
        self.targetSecond = Calendar(identifier: .gregorian).component(.second, from: initial)
        self.isCalibrated = PrecisionClock.shared.isCalibrated
        self.calibrationText = isCalibrated
            ? "上次校准：\(SharedStore.syncSource)（打开 App 会自动重新校准）"
            : "未校准 · 正在获取标准时间"
        startTicker()
    }

    // MARK: - 显示刷新（10Hz，只是为了小数位好看；精度按秒算）

    private func startTicker() {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
        refresh()
    }

    private func refresh() {
        let now = PrecisionClock.shared.now
        let tenth = Int((now.timeIntervalSince1970 - floor(now.timeIntervalSince1970)) * 10)
        nowText = "\(clockFormatter.string(from: now)).\(tenth)"

        let remaining = targetDate.timeIntervalSince(now)
        remainingText = Self.formatRemaining(remaining)

        // App 在前台且刚好跨过目标点：震动一下（后台靠本地通知）
        if remaining <= 0, !notifiedZero {
            notifiedZero = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    // MARK: - 打开 App 时的一次性校准

    func calibrate() async {
        calibrationText = "正在校准…"
        let result = await TimeSyncService.shared.sync()
        switch result {
        case .success(let info):
            PrecisionClock.shared.applyOffset(info.offset, source: info.source)
            isCalibrated = true
            calibrationText = String(
                format: "已校准 · %@ · 本机偏差 %+.2fs · 往返 %.0fms · 有效样本 %d（剔除 %d）",
                info.source, info.offset, info.rtt * 1000,
                info.sampleCount, info.rejectedCount
            )
        case .failure(let error):
            isCalibrated = false
            calibrationText = "⚠ 未校准：\(error.localizedDescription)，暂时使用本机时间（可能不准）"
        }
    }

    // MARK: - 目标时间

    func setSecond(_ second: Int) {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: targetDate)
        guard let base = calendar.date(from: components) else { return }
        targetDate = base.addingTimeInterval(Double(second))
    }

    func applyPreset(_ preset: Preset) {
        let calendar = Calendar(identifier: .gregorian)
        let now = PrecisionClock.shared.now
        let target: Date
        switch preset {
        case .fiveMinutes:
            target = now.addingTimeInterval(300).roundedToMinute()
        case .tenMinutes:
            target = now.addingTimeInterval(600).roundedToMinute()
        case .nextHalfHour:
            let minute = calendar.component(.minute, from: now)
            target = now.roundedToMinute().addingTimeInterval(Double(30 - (minute % 30)) * 60)
        case .nextHour:
            let minute = calendar.component(.minute, from: now)
            target = now.roundedToMinute().addingTimeInterval(Double(60 - minute) * 60)
        }
        targetDate = target
        scheduleNotifications()
    }

    enum Preset: String, CaseIterable {
        case fiveMinutes = "+5 分钟"
        case tenMinutes = "+10 分钟"
        case nextHalfHour = "下个半点"
        case nextHour = "下个整点"
    }

    // MARK: - 到点提醒

    func scheduleNotifications() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        center.removeAllPendingNotificationRequests()

        // 用「校准后的 now」算间隔；UNTimeIntervalNotificationTrigger 走系统单调计时，
        // 不依赖用户手机上可能不准的墙上时钟。
        let delta = targetDate.timeIntervalSince(PrecisionClock.shared.now)
        guard delta > 1 else { return }

        addNotification(after: delta - 30, title: "还有 30 秒", body: "\(eventName) 即将开抢")
        addNotification(after: delta, title: "开抢！", body: "\(eventName) 时间点已到")
    }

    private func addNotification(after seconds: TimeInterval, title: String, body: String) {
        guard seconds > 0.5 else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        let request = UNNotificationRequest(
            identifier: "\(title)-\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - 工具

    static func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%02d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    private static func nextTenMinuteBoundary() -> Date {
        let now = Date()
        let calendar = Calendar(identifier: .gregorian)
        let minute = calendar.component(.minute, from: now)
        return now.roundedToMinute().addingTimeInterval(Double(10 - (minute % 10)) * 60)
    }
}

private extension Date {
    func roundedToMinute() -> Date {
        Date(timeIntervalSince1970: floor(timeIntervalSince1970 / 60) * 60)
    }
}
