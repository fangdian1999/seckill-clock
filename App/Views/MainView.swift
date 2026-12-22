import SwiftUI

struct MainView: View {
    @StateObject private var countdown = CountdownManager.shared
    @StateObject private var pip = PipClockController.shared

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.05, green: 0.06, blue: 0.08).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 18) {
                    header
                    statusCard
                    clockCard
                    settingsCard
                    actionButtons
                    footnote
                }
                .padding(20)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await countdown.calibrate()   // 打开 App 的那一刻校一次
        }
    }

    // MARK: - 子视图

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("悬浮秒杀时钟").font(.title2).fontWeight(.medium)
                Text("打开即校准 · 秒级精度 · 跨 App 悬浮").font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "timer").font(.title2).foregroundStyle(.orange)
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(countdown.isCalibrated ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(countdown.isCalibrated ? "时间已校准" : "时间未校准")
                    .font(.subheadline).fontWeight(.medium)
                Spacer()
                Button("重新校准") {
                    Task { await countdown.calibrate() }
                }
                .font(.caption)
            }
            Text(countdown.calibrationText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var clockCard: some View {
        VStack(spacing: 12) {
            Text(countdown.nowText)
                .font(.system(size: 58, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text("距开抢").foregroundStyle(.secondary)
                Text(countdown.remainingText)
                    .font(.system(size: 30, weight: .medium, design: .monospaced))
                    .foregroundStyle(.orange)
            }

            // 画中画的视频宿主：真实显示在屏幕内（这是悬浮窗能抓到画面的必要条件）。
            // 同时它也是悬浮窗内容的本地预览，你在这里看到什么，悬浮窗里就是什么。
            PipHostView()
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )

            Text(pip.status).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("活动名称", text: $countdown.eventName)
                .textFieldStyle(.roundedBorder)

            DatePicker(
                "开抢时间",
                selection: $countdown.targetDate,
                displayedComponents: [.date, .hourAndMinute]
            )
            .datePickerStyle(.compact)

            HStack {
                Text("开抢秒数").font(.subheadline)
                Spacer()
                Picker("秒", selection: $countdown.targetSecond) {
                    ForEach(0..<60, id: \.self) { second in
                        Text(String(format: ":%02d", second)).tag(second)
                    }
                }
                .pickerStyle(.menu)
            }
            .onChange(of: countdown.targetSecond) { _, newSecond in
                countdown.setSecond(newSecond)
            }

            HStack {
                ForEach(CountdownManager.Preset.allCases, id: \.self) { preset in
                    Button(preset.rawValue) { countdown.applyPreset(preset) }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            Button {
                pip.isActive ? pip.stop() : pip.start()
            } label: {
                Label(
                    pip.isActive ? "关闭悬浮窗" : "开启悬浮窗",
                    systemImage: pip.isActive ? "pip.exit" : "pip.enter"
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(pip.isActive ? .gray : .orange)

            Button {
                countdown.scheduleNotifications()
            } label: {
                Label("设置到点提醒", systemImage: "bell")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
        }
    }

    private var footnote: some View {
        Text("""
        使用提示
        · 悬浮窗依赖系统「画中画」，请在本 App 内点击开启，再切到其他 App；若消失请回来重新开启。
        · 打开 App 会自动校准北京时间；到点提醒基于本地通知。
        · 抢购以平台自身服务器时间为准，建议提前 1~2 秒操作。
        """)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
