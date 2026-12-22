import Darwin
import Foundation

/// 全 App 唯一的时间源。
///
/// 设计要点：
/// 1. 对时只在打开 App / 手动点「校准」时做一次，得到 offset（标准时间 - 设备本地时间）。
/// 2. 之后不再读墙上时钟，而是用单调时钟 mach_absolute_time 记录流逝秒数 + offset。
///    这样系统自动 NTP 跳变、用户手动改时间，都不会让悬浮窗数字乱跳。
/// 3. 用户只要「相对准确、秒级够用」，所以不做毫秒级补偿，也不做后台持续校准。
final class PrecisionClock {
    static let shared = PrecisionClock()

    private(set) var offset: TimeInterval
    private var anchorWall = Date()
    private var anchorMach: UInt64 = mach_absolute_time()
    private let machToSeconds: Double

    private init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        machToSeconds = Double(info.numer) / Double(info.denom) / 1_000_000_000
        offset = SharedStore.clockOffset
        anchorMach = mach_absolute_time()
    }

    /// 校准后的当前北京时间
    var now: Date {
        let elapsed = Double(mach_absolute_time() - anchorMach) * machToSeconds
        return anchorWall.addingTimeInterval(elapsed + offset)
    }

    var isCalibrated: Bool { SharedStore.calibratedAt != nil }

    /// 应用一次新的偏移量，并重新锚定单调时钟，避免累计误差
    func applyOffset(_ newOffset: TimeInterval, source: String) {
        anchorWall = Date()
        anchorMach = mach_absolute_time()
        offset = newOffset
        SharedStore.clockOffset = newOffset
        SharedStore.calibratedAt = Date()
        SharedStore.syncSource = source
    }

    /// 把校准后的目标时间换算成设备墙上时钟的目标时间（给 Widget 的系统计时器用）
    func adjustedTarget(for target: Date) -> Date {
        target.addingTimeInterval(-offset)
    }
}
