import AVFoundation
import SwiftUI
import UIKit

struct CameraViewfinder: View {
    @ObservedObject var camera: CameraManager
    let ratio: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let viewport = previewViewport(in: geometry.size, ratio: ratio)

            ZStack {
                Color.black

                ZStack {
                    CameraPreview(session: camera.session)

                    if camera.captureMode == .fast,
                       camera.selectedLens == .one,
                       camera.zoomFactor > 1 {
                        FastCompositionGuide(zoom: camera.zoomFactor)
                    }

                    if let review = camera.captureReview,
                       let image = UIImage(data: review.jpegData) {
                        let rotation = review.rotation
                        let isLandscapeReview = abs(rotation.truncatingRemainder(dividingBy: 180)) > 45

                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            // Swap the frame dimensions before rotating a landscape review.
                            .frame(
                                width: isLandscapeReview ? viewport.height : viewport.width,
                                height: isLandscapeReview ? viewport.width : viewport.height
                            )
                            .rotationEffect(.degrees(rotation))
                            .transition(.opacity)
                            .accessibilityLabel("Captured photo")
                            .accessibilityIdentifier("camera.review")
                    }

                    if camera.isCaptureBlackout {
                        Color.black
                    }
                }
                .frame(width: viewport.width, height: viewport.height)
                .clipped()
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private func previewViewport(in container: CGSize, ratio: CGFloat) -> CGSize {
        let height = min(container.height, container.width / ratio)
        return CGSize(width: height * ratio, height: height)
    }
}

/// Fast mode never changes the wide camera's hardware zoom. This guide marks
/// the exact centered region that DNG conversion crops for the selected zoom.
private struct FastCompositionGuide: View {
    let zoom: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let preview = CGRect(origin: .zero, size: geometry.size)
            let crop = preview.centeredZoomCrop(zoomFactor: zoom)

            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.52)
                    .mask {
                        Rectangle()
                            .fill(.white)
                            .overlay(alignment: .center) {
                                Rectangle()
                                    .frame(width: crop.width, height: crop.height)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }

                Rectangle()
                    .stroke(.white.opacity(0.85), lineWidth: 1.5)
                    .frame(width: crop.width, height: crop.height)
                    .position(x: crop.midX, y: crop.midY)
            }
            .compositingGroup()
        }
        .allowsHitTesting(false)
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspect

        updateOrientation(for: view.videoPreviewLayer.connection)

        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.videoPreviewLayer.session = session
        updateOrientation(for: uiView.videoPreviewLayer.connection)
    }

    private func updateOrientation(for connection: AVCaptureConnection?) {
        guard let connection else { return }

        // The camera UI is portrait-only. Keep the preview in the same
        // portrait coordinate system even when the physical phone is held
        // sideways. CameraManager independently records the physical device
        // orientation for the captured photo.
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var videoPreviewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}
