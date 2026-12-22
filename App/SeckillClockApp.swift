import SwiftUI
import UserNotifications

@main
struct SeckillClockApp: App {
    init() {
        // 到点提醒只发本地通知，不需要服务器推送
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { _, _ in }
    }

    var body: some Scene {
        WindowGroup {
            MainView()
        }
    }
}
