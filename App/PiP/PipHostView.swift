import SwiftUI
import UIKit

/// 把画中画需要的 AVSampleBufferDisplayLayer 宿主视图挂进 SwiftUI 视图层级。
/// 系统要求这个 layer 在 window 上，否则 startPictureInPicture() 不生效。
struct PipHostView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        PipClockController.shared.hostingView
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
