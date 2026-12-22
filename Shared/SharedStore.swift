import Foundation

/// 云编译精简版：无 Widget，使用标准 UserDefaults，不依赖 App Group 授权。
enum SharedStore {
    private static var defaults: UserDefaults { UserDefaults.standard }

    private enum Key {
        static let offset = "clock.offset"
        static let calibratedAt = "clock.calibratedAt"
        static let source = "clock.source"
        static let target = "countdown.target"
        static let eventName = "countdown.eventName"
    }

    /// 标准北京时间 - 设备本地时间，单位秒
    static var clockOffset: TimeInterval {
        get { defaults.double(forKey: Key.offset) ?? 0 }
        set { defaults.set(newValue, forKey: Key.offset) }
    }

    static var calibratedAt: Date? {
        get { defaults.object(forKey: Key.calibratedAt) as? Date }
        set { defaults.set(newValue, forKey: Key.calibratedAt) }
    }

    static var syncSource: String {
        get { defaults.string(forKey: Key.source) ?? "未校准" }
        set { defaults.set(newValue, forKey: Key.source) }
    }

    /// 抢购目标时间：按「校准后的北京时间」解释的 Date
    static var targetDate: Date? {
        get { defaults.object(forKey: Key.target) as? Date }
        set { defaults.set(newValue, forKey: Key.target) }
    }

    static var eventName: String {
        get { defaults.string(forKey: Key.eventName) ?? "秒杀" }
        set { defaults.set(newValue, forKey: Key.eventName) }
    }
}
