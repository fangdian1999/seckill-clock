import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuartzCore
import UIKit

enum PipError: LocalizedError {
    case unsupported
    var errorDescription: String? { "当前设备或系统版本不支持画中画" }
}

/// 悬浮窗本体：把校准时钟画成「实时视频帧」送进系统画中画。
///
/// 原理：iOS 15+ 的 AVPictureInPictureController 支持以
/// AVSampleBufferDisplayLayer 作为内容源，不要求真的有一路视频播放。
/// 我们用 CADisplayLink 每 100ms 把时钟文字用 CoreGraphics 画进
/// CVPixelBuffer，包成 CMSampleBuffer 送进去，PiP 窗口就成了一个悬浮时钟。
///
/// 注意：因为显示的是秒级时间，10fps 足够，比 60fps 省电得多。
final class PipClockController: NSObject, ObservableObject,
    AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {

    static let shared = PipClockController()

    @Published private(set) var isActive = false
    @Published private(set) var status = "未开启"

    /// 承载显示层的视图。必须真实挂在 window 上、且不能透明，
    /// 否则系统画中画抓不到画面，只会显示纯黑。
    /// 在 SwiftUI 里用 offset 移到屏幕外，用户看不到，但 layer 仍在 window 上。
    let hostingView: UIView = {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 120, height: 68))
        view.backgroundColor = .black
        view.alpha = 1.0
        view.isHidden = false
        return view
    }()

    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var displayLink: CADisplayLink?
    private var possibleObservation: NSKeyValueObservation?
    /// 显示层的时间基准：让它按「当前真实时间」解释每一帧，帧才能立即上屏。
    private var timebase: CMTimebase?
    private let audio = SilentAudioPlayer()
    private let frameWidth = 960
    private let frameHeight = 540

    private override init() { super.init() }

    // MARK: - 对外接口

    func start() {
        do {
            try prepare()
            try audio.start()
            // 先画几帧，确保 PiP 启动那一刻 layer 里已经有画面
            for _ in 0..<8 { renderFrame() }
            startRendering()
            // 让系统重新向 delegate 索取一次播放状态（实时内容返回 infinite 时间范围）
            pipController?.invalidatePlaybackState()
            status = "正在开启画中画…"

            // isPictureInPicturePossible 要等第一帧送进去之后才变 true，
            // 用 KVO 等它就绪再调 startPictureInPicture()，比硬编码 delay 稳。
            possibleObservation = pipController?.observe(
                \.isPictureInPicturePossible,
                options: [.initial, .new]
            ) { [weak self] controller, _ in
                guard controller.isPictureInPicturePossible else { return }
                DispatchQueue.main.async {
                    guard let self, !self.isActive else { return }
                    controller.startPictureInPicture()
                }
            }
        } catch {
            status = "开启失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        possibleObservation?.invalidate()
        possibleObservation = nil
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        displayLink?.invalidate()
        displayLink = nil
        displayLayer?.flush()
        audio.stop()
        isActive = false
        status = "已关闭"
    }

    // MARK: - 初始化画中画

    private func prepare() throws {
        guard pipController == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            throw PipError.unsupported
        }

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = hostingView.bounds
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor

        // 关键修复①：给显示层设置基于本机时钟的时间基准，rate=1 让它正常走。
        // 这样每一帧的 PTS 用「当前时间」就能被立即显示，而不是排队等待。
        var tb: CMTimebase?
        CMTimebaseCreateWithMasterClock(
            allocator: kCFAllocatorDefault,
            masterClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        )
        if let tb = tb {
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
            timebase = tb
        }

        hostingView.layer.addSublayer(layer)
        displayLayer = layer

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // 关键：让画中画进入「线性播放」模式，系统就不会显示快进/快退那一排控制条。
        // 实时时钟没有可跳转的时间轴，关掉这些按钮才不会遮挡时间。
        controller.requiresLinearPlayback = true
        pipController = controller
    }

    // MARK: - 逐帧渲染

    private func startRendering() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFramesPerSecond = 10
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        // 直接在主线程渲染：frame 只有一帧静态文字，绘制开销极小，
        // 且避免后台线程操作 UIKit 绘图上下文导致偶发黑帧。
        renderFrame()
    }

    private func renderFrame() {
        guard let layer = displayLayer else { return }
        guard let pixelBuffer = makePixelBuffer() else { return }
        guard drawClock(into: pixelBuffer) else { return }

        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let format = formatDescription else { return }

        // 关键修复②：PTS 用时间基准的「当前时刻」，和 layer 的时间线完全一致。
        let pts: CMTime
        if let tb = timebase {
            pts = CMTimebaseGetTime(tb)
        } else {
            pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 10),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        // 关键修复③：用 CreateForImageBuffer 而不是 CreateReadyWithImageBuffer，
        // 产出带 sample 的 buffer，「立即显示」标记才能正确挂上去。
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let buffer = sampleBuffer else { return }

        // 关键修复：给这一帧打上「立即显示」标记。
        // 否则 enqueue 的帧要等到它的 PTS 时刻才显示；PiP 用自己的时间基准，
        // 我们写的 CACurrentMediaTime() 与它对不上，帧就一直排队不显示 → 悬浮窗纯黑。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        // iOS 17 起 enqueue(_:) 被标记 deprecated，建议改用 sampleBufferRenderer；
        // 但旧接口仍可正常工作，且跨 Xcode / SDK 版本最稳，这里保留。
        layer.enqueue(buffer)
    }

    private func makePixelBuffer() -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(
            kCFAllocatorDefault,
            frameWidth,
            frameHeight,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        )
        return result == kCVReturnSuccess ? buffer : nil
    }

    private func drawClock(into pixelBuffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }
        let bitmapInfo = CGBitmapInfo(rawValue:
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ).rawValue
        guard let context = CGContext(
            data: base,
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return false }

        context.setFillColor(UIColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight))

        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        let now = PrecisionClock.shared.now
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "HH:mm:ss"
        let tenth = Int((now.timeIntervalSince1970 - floor(now.timeIntervalSince1970)) * 10)
        let timeString = "\(formatter.string(from: now)).\(tenth)"

        (timeString as NSString).draw(
            in: CGRect(x: 0, y: 240, width: frameWidth, height: 190),
            withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 132, weight: .medium),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph
            ]
        )

        let remaining = SharedStore.targetDate.map { $0.timeIntervalSince(now) } ?? 0
        let line = "距 \(SharedStore.eventName) 开抢   \(Self.formatRemaining(remaining))"
        (line as NSString).draw(
            in: CGRect(x: 0, y: 150, width: frameWidth, height: 70),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 40, weight: .medium),
                .foregroundColor: UIColor(red: 1.0, green: 0.75, blue: 0.32, alpha: 1),
                .paragraphStyle: paragraph
            ]
        )

        let footer = PrecisionClock.shared.isCalibrated
            ? "已校准北京时间 · \(SharedStore.syncSource)"
            : "⚠ 未校准，暂用本机时间"
        (footer as NSString).draw(
            in: CGRect(x: 0, y: 45, width: frameWidth, height: 50),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 26, weight: .regular),
                .foregroundColor: UIColor(white: 0.65, alpha: 1),
                .paragraphStyle: paragraph
            ]
        )
        return true
    }

    private static func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%02d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate（实时内容）

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // 实时内容：起点用当前时间，时长无限
        let start: CMTime
        if let tb = timebase {
            start = CMTimebaseGetTime(tb)
        } else {
            start = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        }
        return CMTimeRange(start: start, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool { false }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion: () -> Void
    ) { completion() }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool { false }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DispatchQueue.main.async {
            self.isActive = true
            self.status = "悬浮窗已开启"
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DispatchQueue.main.async {
            self.isActive = false
            self.status = "悬浮窗已关闭"
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.status = "画中画失败：\(error.localizedDescription)"
        }
    }
}
