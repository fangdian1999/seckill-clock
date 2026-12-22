import SwiftUI
import UIKit

/// 把画中画需要的 AVPlayerLayer 宿主视图挂进 SwiftUI 视图层级。
/// 系统要求这个 layer 在 window 上、且处于可见区域，否则画中画抓不到画面。
struct PipHostView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = PipClockController.shared.hostingView
        DispatchQueue.main.async {
            PipClockController.shared.syncPlayerLayerFrame()
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            PipClockController.shared.syncPlayerLayerFrame()
        }
    }
}
