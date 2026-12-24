import AVFoundation
import SwiftUI
import UIKit

struct CameraView: View {
    private struct TopInsetRoundedRect: Shape {
        var topInset: CGFloat
        var cornerRadius: CGFloat
        var bottomTrailingRadius: CGFloat

        func path(in rect: CGRect) -> Path {
            let insetRect = CGRect(
                x: rect.minX,
                y: rect.minY + topInset,
                width: rect.width,
                height: max(rect.height - topInset, 0)
            )
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: cornerRadius,
                bottomLeadingRadius: cornerRadius,
                bottomTrailingRadius: bottomTrailingRadius,
                topTrailingRadius: cornerRadius,
                style: .continuous
            )
            return shape.path(in: insetRect)
        }
    }

    @StateObject private var camera = CameraManager()
    @State private var nibAngle: CGFloat = 0
    @State private var zoomVelocity: CGFloat = 0
    @State private var zoomTimer: Timer?
    @State private var lastHapticZoomStep = 10
    @State private var deviceOrientation: UIDeviceOrientation = .portrait
    @State private var readoutOpacity: Double = 1.0
    @State private var readoutAnimationID = UUID()
    @State private var isWhiteBalancePopupPresented = false

    private let hapticGenerator = UISelectionFeedbackGenerator()
    private let captureHapticGenerator = UIImpactFeedbackGenerator(style: .medium)

    var body: some View {
        GeometryReader { geo in
            let sidePanelWidth: CGFloat = 40
            let sidePanelGap: CGFloat = 3
            let borderHorizontalInset: CGFloat = 11
            let borderTopInset: CGFloat = 11
            let borderBottomInset: CGFloat = 22
            let readoutVerticalPadding: CGFloat = 20
            let readoutTextHeight: CGFloat = 16
            let lensRowHeight: CGFloat = 54
            let previewRatio: CGFloat = 3.0 / 4.0
            let framedContentWidth = geo.size.width - borderHorizontalInset * 2
            let previewWidth = framedContentWidth - sidePanelWidth - sidePanelGap * 3
            let borderShape = TopInsetRoundedRect(topInset: borderTopInset, cornerRadius: 52, bottomTrailingRadius: 20)
            let mainRowHeight = previewWidth / previewRatio
            let readoutRowHeight = borderTopInset + readoutVerticalPadding * 2 + readoutTextHeight
            let captureRowHeight = max(
                140,
                geo.size.height - readoutRowHeight - mainRowHeight - lensRowHeight - borderBottomInset * 2
            )
            let panelShape = UnevenRoundedRectangle(
                topLeadingRadius: 10,
                bottomLeadingRadius: 10,
                bottomTrailingRadius: 3,
                topTrailingRadius: 3,
                style: .continuous
            )
            let previewShape = UnevenRoundedRectangle(
                topLeadingRadius: 3,
                bottomLeadingRadius: 3,
                bottomTrailingRadius: 10,
                topTrailingRadius: 10,
                style: .continuous
            )

            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack {
                        exposureAndFocalLengthReadout
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 20)
                    .padding(.vertical, readoutVerticalPadding)
                    .frame(width: framedContentWidth)
                    .padding(.top, borderTopInset)

                    ZStack(alignment: .topLeading) {
                        HStack(alignment: .top, spacing: sidePanelGap) {
                            sidePanel()
                                .frame(width: sidePanelWidth, height: mainRowHeight)
                                .clipShape(panelShape)

                            CameraViewfinder(camera: camera, ratio: previewRatio)
                                .frame(
                                    width: previewWidth,
                                    height: mainRowHeight
                                )
                                .clipShape(previewShape)
                        }

                        if isWhiteBalancePopupPresented {
                            // Overlay the preview so opening the picker never shifts the camera row.
                            whiteBalancePopup()
                                .position(
                                    x: sidePanelWidth + sidePanelGap + 8 + 25,
                                    y: mainRowHeight / 2
                                )
                                .transition(
                                    .opacity.combined(
                                        with: .scale(scale: 0.96, anchor: .center)
                                    )
                                )
                                .zIndex(20)
                        }
                    }
                    .frame(
                        width: sidePanelWidth + sidePanelGap + previewWidth,
                        height: mainRowHeight,
                        alignment: .topLeading
                    )
                    .padding(.horizontal, sidePanelGap)
                    .zIndex(10)

                    lensPicker
                        .frame(width: framedContentWidth)
                        .padding(.top, borderBottomInset)

                    Spacer(minLength: 0).frame(height: borderBottomInset)
                }
                .frame(width: framedContentWidth)
                .background(.black, in: borderShape)
                .clipShape(borderShape)
                .overlay {
                    ZStack {
                        borderShape
                            .stroke(windowBorderHorizontalGradient, lineWidth: 8)

                        borderShape
                            .stroke(windowBorderVerticalFade, lineWidth: 8)
                    }
                    .blendMode(.overlay)
                }

                captureControlsRow(panelHeight: captureRowHeight)
                    .frame(
                        width: geo.size.width,
                        height: captureRowHeight,
                        alignment: .top
                    )
            }
        }
        .background(bodyGradient)
        .ignoresSafeArea()
        .task {
            lockInterfaceToPortrait()
            camera.start()
            camera.updateOrientation()
            startZoomTimer()
            captureHapticGenerator.prepare()

            deviceOrientation = UIDevice.current.orientation
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIDevice.orientationDidChangeNotification
            )
        ) { _ in
            let orientation = UIDevice.current.orientation
            // Ignore face-up/face-down/unknown transitions so the controls
            // keep their last usable orientation instead of briefly snapping.
            switch orientation {
            case .portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight:
                animateControlOrientation(to: orientation)
            default:
                break
            }
        }
        .onDisappear {
            camera.stop()
            zoomTimer?.invalidate()
            zoomTimer = nil
        }
        .alert(
            "Camera",
            isPresented: Binding(
                get: { camera.lastError != nil },
                set: { if !$0 { camera.lastError = nil } }
            )
        ) {
            Button("OK") {
                camera.lastError = nil
            }
        } message: {
            Text(camera.lastError ?? "")
        }
    }

    /// Keeps the SwiftUI interface portrait even when the physical phone is
    /// rotated. The camera manager separately tracks physical orientation for
    /// photo capture.
    private func lockInterfaceToPortrait() {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            return
        }

        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            print("Portrait interface request failed:", error.localizedDescription)
        }
    }

    /// Rotation applied only to the individual labels/icons that should stay
    /// physically upright while the overall SwiftUI interface remains locked
    /// to portrait. The surrounding buttons/shapes do not rotate.
    private var controlContentRotation: Angle {
        switch deviceOrientation {
        case .landscapeLeft:
            return .degrees(90)
        case .landscapeRight:
            return .degrees(-90)
        case .portraitUpsideDown:
            return .degrees(180)
        default:
            return .zero
        }
    }

    /// Updates the orientation of the individual rotating controls with a
    /// short fade so the mm/EV readout does not visibly snap during rotation.
    private func animateControlOrientation(to orientation: UIDeviceOrientation) {
        guard orientation != deviceOrientation else { return }

        // Give each physical orientation change its own animation ID. The
        // device can emit several orientation notifications during one
        // rotation; an older delayed fade must not bring the readout back to
        // full opacity in the middle of a newer rotation.
        let animationID = UUID()
        readoutAnimationID = animationID

        withAnimation(.easeOut(duration: 0.08)) {
            readoutOpacity = 0.65
        }

        deviceOrientation = orientation

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard self.deviceOrientation == orientation,
                  self.readoutAnimationID == animationID else { return }

            withAnimation(.easeIn(duration: 0.14)) {
                self.readoutOpacity = 1.0
            }
        }
    }

    private var exposureOverlayValue: String {
        let bias = camera.exposureBias
        if abs(bias) < 0.05 {
            return "0.0ev"
        }
        return String(format: "%+.1fev", bias)
    }

    private var exposureAndFocalLengthReadout: some View {
        HStack(spacing: 13) {
            Text(exposureOverlayValue)
                .rotationEffect(controlContentRotation)

            Text("\(camera.effectiveFocalLengthMM)mm")
                .rotationEffect(controlContentRotation)
        }
        .font(.system(size: 13, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .opacity(readoutOpacity)
    }

    /// The dark magenta metal-body gradient shown outside the black
    /// viewfinder window (the rounded-rectangle border). Skewed to the
    /// left: 0% (right edge) is unspecified/flat, 64% is the mid magenta,
    /// 90% transitions to near-black, 100% (left edge) is the darkest plum.
    private var bodyGradient: some View {
        ZStack {
            LinearGradient(
                gradient: Gradient(stops: [
                    .init(color: Color(hex: 0x701F4E), location: 0.64),
                    .init(color: Color(hex: 0x1A0923), location: 0.90),
                    .init(color: Color(hex: 0x3A1340), location: 1.0)
                ]),
                // 0% = right edge, 100% = left edge.
                startPoint: .trailing,
                endPoint: .leading
            )

            // A vertical dark fade layered on top for depth.
            LinearGradient(
                colors: [Color.black.opacity(0.45), Color.black.opacity(0.20)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    /// Horizontal sweep used for the viewfinder window border: dim at both
    /// screen edges, a bright highlight in the middle. 0% = right edge,
    /// 100% = left edge, matching the body gradient's orientation.
    private var windowBorderHorizontalGradient: LinearGradient {
        LinearGradient(
            gradient: Gradient(stops: [
                .init(color: Color(hex: 0x464646).opacity(0.30), location: 0.0),
                .init(color: Color.white, location: 0.5),
                .init(color: Color(hex: 0x464646).opacity(0.30), location: 1.0)
            ]),
            startPoint: .trailing,
            endPoint: .leading
        )
    }

    /// Vertical fade used for the viewfinder window border: a dark wash at
    /// the very top, gone by 37% of the way down.
    private var windowBorderVerticalFade: LinearGradient {
        LinearGradient(
            gradient: Gradient(stops: [
                .init(color: Color.black.opacity(0.20), location: 0.0),
                .init(color: Color.black.opacity(0.0), location: 0.37),
                .init(color: Color.black.opacity(0.0), location: 1.0)
            ]),
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Portrait controls

    private func captureControlsRow(panelHeight: CGFloat) -> some View {
        let barLength = max(110, panelHeight - 84)

        return HStack(alignment: .center, spacing: 0) {
            CaptureModePicker(
                selection: camera.captureMode,
                rotation: controlContentRotation,
                onSelect: camera.setCaptureMode
            )
            .frame(width: 58)

            Spacer(minLength: 18)

            zoomCaptureDial

            Spacer(minLength: 18)

            ExposureRuler(range: camera.exposureRange, value: exposureBinding)
                .frame(width: 45, height: barLength)
                .cameraGlass(in: Capsule())
                .frame(width: 58)
        }
        .padding(.horizontal, 8)
        .padding(.top, 24)
        .padding(.bottom, 29)
    }

    // MARK: - Exposure (continuous ruler, 0.3 EV increments)

    private var exposureBinding: Binding<Double> {
        Binding(
            get: { Double(camera.exposureBias) },
            set: { camera.setExposureBias(Float($0)) }
        )
    }

    private func sidePanel() -> some View {
        VStack {
            Spacer(minLength: 0)

            // Aspect ratio control placeholder. Intentionally non-functional
            // for now; only the icon is being added.
            Image(systemName: "aspectratio")
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 36, height: 36)
                .foregroundStyle(.white)
                .rotationEffect(controlContentRotation)

            Spacer(minLength: 0)

            Rectangle()
                .fill(.white.opacity(0.22))
                .frame(width: 30, height: 1)

            Spacer(minLength: 0)

            flashButton

            Spacer(minLength: 0)

            Rectangle()
                .fill(.white.opacity(0.22))
                .frame(width: 30, height: 1)

            Spacer(minLength: 0)

            Button {
                withAnimation(.smooth(duration: 0.28)) {
                    isWhiteBalancePopupPresented.toggle()
                }
            } label: {
                Image(systemName: whiteBalanceButtonSymbol)
                    .font(.system(size: 22, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .rotationEffect(controlContentRotation)
                    .frame(width: 36, height: 36)
                    .foregroundStyle(.white)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isWhiteBalancePopupPresented ? "Close white balance" : camera.whiteBalance.rawValue.capitalized)
            .accessibilityIdentifier("camera.whiteBalance")

            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0xD9D9D9).opacity(0.1))
        .zIndex(3)
        .allowsHitTesting(true)
    }

    private var whiteBalanceButtonSymbol: String {
        isWhiteBalancePopupPresented
            ? "chevron.left"
            : whiteBalanceSymbolName(for: camera.whiteBalance, isSelected: true)
    }

    private func whiteBalanceSymbolName(
        for mode: CameraManager.WhiteBalance,
        isSelected: Bool
    ) -> String {
        switch mode {
        case .auto:
            return isSelected ? "a.square.fill" : "a.square"
        case .cloudy:
            return isSelected ? "cloud.fill" : "cloud"
        case .daylight:
            return isSelected ? "sun.max.fill" : "sun.max"
        case .shade:
            return isSelected ? "light.overhead.right.fill" : "light.overhead.right"
        case .tungsten:
            return isSelected ? "lightbulb.fill" : "lightbulb"
        case .fluorescent:
            return isSelected ? "light.strip.2.fill" : "light.strip.2"
        case .flash:
            return isSelected ? "flashlight.on.fill" : "flashlight.off.fill"
        }
    }

    private func whiteBalancePopup() -> some View {
        // Compact, icon-only white-balance selector. The capsule itself is
        // passive liquid glass; each icon remains its own independent button.
        VStack(spacing: 0) {
            ForEach(CameraManager.WhiteBalance.allCases) { mode in
                Button {
                    camera.setWhiteBalance(mode)
                    withAnimation(.smooth(duration: 0.28)) {
                        isWhiteBalancePopupPresented = false
                    }
                } label: {
                    ZStack {
                        if camera.whiteBalance == mode {
                            Circle()
                                .fill(Color(hex: 0xE87500))
                                .frame(width: 45, height: 45)
                        }

                        Image(
                            systemName: whiteBalanceSymbolName(
                                for: mode,
                                isSelected: camera.whiteBalance == mode
                            )
                        )
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white)
                            .rotationEffect(controlContentRotation)
                            .frame(width: 52, height: 52)
                    }
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.rawValue.capitalized)
                .accessibilityIdentifier("camera.whiteBalance.\(mode.rawValue.lowercased())")
            }
        }
        .frame(width: 50)
        .cameraGlass(isInteractive: false, in: Capsule())
    }

    // MARK: - Lens

    private var lensPicker: some View {
        HStack(spacing: 8) {
            ForEach(ZoomOption.allCases) { option in
                let isSelected = abs(camera.selectedZoomControl - option.zoomFactor) < 0.05

                Button {
                    camera.selectZoomControl(option.zoomFactor)
                } label: {
                    Text(option.label)
                        .font(.system(size: 13, weight: .medium))
                        .rotationEffect(controlContentRotation)
                        .frame(width: 50, height: 50)
                        .cameraGlass(tint: isSelected ? .white : nil, in: Circle())
                        .foregroundStyle(isSelected ? .black : .white)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("camera.lens.\(option.label)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private var flashButton: some View {
        Button {
            camera.cycleFlashMode()
        } label: {
            Image(systemName: flashSymbol)
                .font(.system(size: 20, weight: .semibold))
                .rotationEffect(controlContentRotation)
                .frame(width: 24, height: 24)
                .foregroundStyle(.white)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Flash")
        .disabled(!camera.isFlashAvailable)
        .opacity(camera.isFlashAvailable ? 1 : 0.4)
    }

    private var flashSymbol: String {
        switch camera.flashMode {
        case .off: return "bolt.slash.fill"
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.a.fill"
        @unknown default: return "bolt.slash.fill"
        }
    }
    // MARK: - Zoom / shutter

    private var zoomCaptureDial: some View {
        ZoomCaptureDial(
            zoom: camera.zoomFactor,
            isDialEnabled: camera.isZoomDialEnabled,
            allowsZoomIn: camera.canIncreaseZoomWithDial,
            isCaptureEnabled: camera.isReady && camera.isZoomDialEnabled,
            angle: $nibAngle,
            onVelocityChanged: { zoomVelocity = $0 },
            capture: {
                captureHapticGenerator.impactOccurred()
                captureHapticGenerator.prepare()
                camera.capture()
            }
        )
    }

    private func startZoomTimer() {
        zoomTimer?.invalidate()
        hapticGenerator.prepare()

        zoomTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0 / 60.0,
            repeats: true
        ) { _ in
            guard abs(zoomVelocity) > 0.0001 else { return }

            // Keep the ongoing backward gesture alive while telephoto changes
            // back to wide. Once the wide 4× feed is ready, this same gesture
            // continues smoothly into digital zoom-out.
            if camera.isLensSwitchInProgress {
                return
            }

            guard camera.isZoomDialEnabled else {
                zoomVelocity = 0
                return
            }

            if camera.selectedLens == .half {
                if zoomVelocity > 0 {
                    camera.switchToWideFromUltrawideDial()
                }
                zoomVelocity = 0
                return
            }

            if camera.selectedLens == .four {
                if zoomVelocity < 0 {
                    camera.returnToWideLensAtMaximumZoom()
                } else {
                    zoomVelocity = 0
                }
                return
            }

            let newZoom = min(max(camera.zoomFactor + zoomVelocity, 1), 4)
            let hapticStep = Int(round(newZoom * 10))

            if hapticStep != lastHapticZoomStep {
                hapticGenerator.selectionChanged()
                hapticGenerator.prepare()
                lastHapticZoomStep = hapticStep
            }

            camera.setZoom(newZoom)

            if newZoom >= 4 {
                zoomVelocity = 0
                camera.selectTelephotoForMaximumZoom()
            }
        }
    }

}

private enum ZoomOption: CaseIterable, Identifiable {
    case half
    case one
    case onePointFive
    case two
    case four

    var id: Self { self }

    var label: String {
        switch self {
        case .half: "14"
        case .one: "24"
        case .onePointFive: "35"
        case .two: "50"
        case .four: "100"
        }
    }

    var zoomFactor: CGFloat {
        switch self {
        case .half: return 0.5
        case .one: return 1
        case .onePointFive: return 1.5
        case .two: return 2
        case .four: return 4
        }
    }
}

private extension CameraManager {
    var exposureRange: ClosedRange<Double> {
        Double(minExposureBias)...Double(maxExposureBias)
    }
}

#Preview {
    CameraView()
}
