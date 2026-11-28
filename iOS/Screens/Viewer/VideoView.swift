import AVFoundation
import SwiftUI
import UIKit

/// Hosts the renderer's layer at whatever size SwiftUI gives it, so the viewer's zoom and pan frame it the way they frame a still.
struct VideoView: UIViewRepresentable {
    let video: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> Host { Host(video) }

    func updateUIView(_ host: Host, context: Context) {}

    final class Host: UIView {
        private let video: AVSampleBufferDisplayLayer

        init(_ video: AVSampleBufferDisplayLayer) {
            self.video = video
            super.init(frame: .zero)
            layer.addSublayer(video)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.frame = bounds
            CATransaction.commit()
        }
    }
}
