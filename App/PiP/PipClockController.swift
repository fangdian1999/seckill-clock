import AVFoundation
import AVKit
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore
import UIKit

enum PipError: LocalizedError {
    case unsupported
    case noVideoTrack
    var errorDescription: String? {
        switch self {
        case .unsupported: return "当前设备或系统版本不支持画中画"
        case .noVideoTrack: return "无法创建画中画视频源"
        }
    }
}

/// 悬浮窗本体（方案 B：AVPlayer 真实视频 + 视频合成实时绘制时钟）。
///
/// 之前用 AVSampleBufferDisplayLayer 手动塞帧，多次出现纯黑画面，
/// 原因是系统对这个内容源的实时帧支持很挑剔（尤其自签环境）。
/// 换成系统最成熟的路线：
///   1) 运行时生成一个 960x540 的黑底占位视频（只生成一次，缓存到临时目录）；
///   2) 用 AVVideoComposition(applyingCIFiltersWithHandler:) 在每一帧上画实时校准时钟；
///   3) AVPlayer 循环播放，AVPlayerLayer 挂到 hostingView；
///   4) AVPictureInPictureController(playerLayer:) 显示，requiresLinearPlayback 隐藏控制条。
///
/// 关键：hostingView 必须真实出现在屏幕可见区域（见 MainView 里的预览窗），
/// 否则 AVPlayerLayer 不参与渲染，画中画会拿到黑屏。
final class PipClockController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {

    static let shared = PipClockController()

    @Published private(set) var isActive = false
    @Published private(set) var status = "未开启"

    /// 播放器图层宿主：必须真实挂在 window 上、且处于屏幕可见区域。
    /// 在 SwiftUI 里作为 App 内的一个小预览窗显示，既是预览也是 PiP 的渲染宿主。
    let hostingView: UIView = {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        view.backgroundColor = .black
        view.alpha = 1.0
        view.isHidden = false
        view.isUserInteractionEnabled = false
        return view
    }()

    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private let audio = SilentAudioPlayer()

    // 更扁的宽高比（2.33:1）让系统生成的 PiP 窗口更矮、视觉上更小。
    private let frameWidth = 1120
    private let frameHeight = 480
    private let ciContext = CIContext()
    private var sourceTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    private override init() { super.init() }

    // MARK: - 对外接口

    func start() {
        do {
            try prepare()
            try audio.start()
            player?.play()
            status = "正在开启画中画…"

            // isPictureInPicturePossible 要等视频首帧就绪后才变 true，
            // 用 KVO 等它就绪再启动，比硬编码 delay 稳。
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
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player?.seek(to: .zero)
        audio.stop()
        isActive = false
        status = "已关闭"
    }

    /// 宿主视图尺寸由 SwiftUI 决定，回到主队列时把播放器图层同步成实际 bounds。
    func syncPlayerLayerFrame() {
        guard let layer = playerLayer else { return }
        layer.frame = hostingView.bounds
    }

    // MARK: - 初始化播放链

    private func prepare() throws {
        guard pipController == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            throw PipError.unsupported
        }

        let videoURL = try makePlaceholderVideo()
        let asset = AVAsset(url: videoURL)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw PipError.noVideoTrack
        }
        sourceTrackID = track.trackID

        let item = AVPlayerItem(asset: asset)

        // 视频合成：每帧都用 CoreGraphics 画一次实时时钟。
        // 自己创建 pixelBuffer，不依赖 sourceFrame，避免帧不可写/不可用的问题。
        // 用系统确定存在的 CIImage 滤镜接口（iOS 9+，iOS 17 仍可用）。
        // 每帧：把时钟用 CoreGraphics 画进 pixelBuffer → 转 CIImage → 交给系统合成。
        // 注意：iOS SDK 里没有 applyingCVPixelBuffer 这个初始化器，别再用它。
        let context = ciContext
        let composition = AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { [weak self] request in
            guard let self, let buffer = self.makePixelBuffer() else {
                // 拿不到自绘 buffer 时，原样返回源帧，保证渲染管线不中断。
                request.finish(with: request.sourceImage, context: context)
                return
            }
            self.drawClock(into: buffer)
            let raw = CIImage(cvImageBuffer: buffer)
            // 修复左右镜像：CoreGraphics 以 BGRA 直接写入 CVPixelBuffer 后，
            // 经 CIImage → AVPlayerLayer → PiP 链路画面会水平翻转。
            // 在交给合成前做一次水平镜像抵消（scaleX:-1 再平移回可见区域）。
            let image = raw.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -CGFloat(frameWidth), y: 0)
            )
            request.finish(with: image, context: context)
        })
        item.videoComposition = composition

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        self.player = player

        // 循环播放：到末尾从头再来，视频合成会继续刷新时钟。
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.player?.seek(to: .zero) { _ in self.player?.play() }
        }

        let layer = AVPlayerLayer(player: player)
        layer.frame = hostingView.bounds
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        hostingView.layer.addSublayer(layer)
        playerLayer = layer

        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            throw PipError.unsupported
        }
        controller.delegate = self
        // 隐藏播放/暂停/快进快退那一排控制条，只留纯时钟画面。
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
    }

    // MARK: - 生成占位视频（一次）

    private func makePlaceholderVideo() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pip_clock_placeholder.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: frameWidth,
            AVVideoHeightKey: frameHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 600_000,
                AVVideoMaxKeyFrameIntervalKey: 10
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
        )
        guard writer.canAdd(input) else { throw PipError.noVideoTrack }
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        // 30fps × 6 秒 = 180 帧：视频够长、帧率够高，AVPlayer 不会频繁 seek，
        // 画中画才能稳定按 30fps 刷新合成时钟（原来 1 秒 10 帧会被节流成约 1fps）。
        let fps: Int32 = 30
        let frameCount: Int64 = 180
        for i in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard let pb = makePixelBuffer() else { continue }
            fillBlack(pb)
            adaptor.append(pb, withPresentationTime: CMTime(value: i, timescale: fps))
        }
        input.markAsFinished()

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        return url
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

    private func fillBlack(_ pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer))
    }

    // MARK: - 绘制时钟

    private func drawClock(into pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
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
        ) else { return }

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
        // 两位百分秒，配合 30fps 合成，数字每秒刷新约 30 次（原来 1 位只有 10 次且被节流）。
        let hundredth = Int((now.timeIntervalSince1970 - floor(now.timeIntervalSince1970)) * 100)
        let timeString = String(format: "%@.%02d", formatter.string(from: now), hundredth)

        // 布局基于 1120×480：时间大字居中偏上，倒计时与脚注在下方。
        (timeString as NSString).draw(
            in: CGRect(x: 0, y: 195, width: frameWidth, height: 200),
            withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 176, weight: .medium),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph
            ]
        )

        let remaining = SharedStore.targetDate.map { $0.timeIntervalSince(now) } ?? 0
        let line = "距 \(SharedStore.eventName) 开抢   \(Self.formatRemaining(remaining))"
        (line as NSString).draw(
            in: CGRect(x: 0, y: 118, width: frameWidth, height: 70),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 46, weight: .medium),
                .foregroundColor: UIColor(red: 1.0, green: 0.75, blue: 0.32, alpha: 1),
                .paragraphStyle: paragraph
            ]
        )

        let footer = PrecisionClock.shared.isCalibrated
            ? "已校准北京时间 · \(SharedStore.syncSource)"
            : "⚠ 未校准，暂用本机时间"
        (footer as NSString).draw(
            in: CGRect(x: 0, y: 28, width: frameWidth, height: 50),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 30, weight: .regular),
                .foregroundColor: UIColor(white: 0.65, alpha: 1),
                .paragraphStyle: paragraph
            ]
        )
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
