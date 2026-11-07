import SwiftUI
import AVFoundation
import UIKit

struct CameraView: View {
    /// A rounded rectangle whose top edge is inset by a fixed amount, used
    /// for the viewfinder window's border. Being a real `Shape` (rather than
    /// a plain view with `.padding`) means it can be used for fill, stroke,
    /// and `.clipShape` alike — so content is guaranteed to be clipped to
    /// the same curve the border is drawn with, instead of a square corner
    /// occasionally poking out past it.
    private struct TopInsetRoundedRect: Shape {
        var topInset: CGFloat
        var cornerRadius: CGFloat
        // Defaults to matching the other three corners; pass a different
        // value to make just the bottom-trailing corner diverge.
        var bottomTrailingRadius: CGFloat? = nil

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
                bottomTrailingRadius: bottomTrailingRadius ?? cornerRadius,
                topTrailingRadius: cornerRadius,
                style: .continuous
            )
            return shape.path(in: insetRect)
        }
    }

    @StateObject private var camera = CameraManager()
    @State private var topInset: CGFloat = 0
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
            // The interface is intentionally portrait-only. Do not infer UI
            // orientation from the window size: the physical device may be
            // landscape while the camera UI remains in its portrait layout.
            let sidePanelWidth: CGFloat = 40
            let sidePanelGap: CGFloat = 3
            let previewTrailingGap: CGFloat = 3
            let borderHorizontalInset: CGFloat = 11
            let borderTopInset: CGFloat = 11
            let borderBottomInset: CGFloat = 22
            // ~20px of breathing room above and below the mm/ev readout text.
            let readoutVerticalPadding: CGFloat = 20
            // Approximate rendered height of the 13pt monospaced readout line,
            // used only to budget space for the capture row below; the actual
            // on-screen gap is guaranteed by readoutVerticalPadding regardless
            // of this estimate being slightly off.
            let readoutTextHeight: CGFloat = 16
            let lensRowHeight: CGFloat = 54
            let previewRatio: CGFloat = 3.0 / 4.0
            let framedContentWidth = geo.size.width - borderHorizontalInset * 2
            // The preview window's own width, independent of its height, so
            // the height can be derived to match the 3:4 ratio exactly
            // rather than being an independently-guessed fraction of the
            // screen (which was leaving the window slightly taller than the
            // actual 3:4 image it contains).
            let previewWidth = framedContentWidth
                - sidePanelGap - sidePanelWidth - sidePanelGap - previewTrailingGap
            let mainRowHeight = previewWidth / previewRatio
            // The border's top curve consumes borderTopInset; the readout
            // sits below it with readoutVerticalPadding above and below its
            // own text, so this block is always borderTopInset +
            // readoutVerticalPadding*2 + readoutTextHeight tall, regardless
            // of the device's safe-area inset.
            let readoutRowHeight = borderTopInset + readoutVerticalPadding * 2 + readoutTextHeight
            // The bordered window's own extra bottom spacer is accounted for
            // here so the total height still sums to exactly geo.size.height —
            // otherwise the layout overflows the screen and the capture row
            // (dial + exposure slider) gets pushed down unevenly.
            let captureRowHeight = max(
                140,
                geo.size.height - readoutRowHeight - mainRowHeight - lensRowHeight - borderBottomInset * 2
            )
            // Panel's outer corners (facing the border) are rounder than its
            // inner corners (facing the preview); the preview mirrors this
            // so the two nest neatly against each other.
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
                    // A fixed spacer for the border's curved top corner, then
                    // the readout gets readoutVerticalPadding worth of space
                    // above and below its own text.
                    HStack {
                        exposureAndFocalLengthReadout
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 20)
                    .padding(.vertical, readoutVerticalPadding)
                    .frame(width: framedContentWidth)
                    .padding(.top, borderTopInset)

                    ZStack(alignment: .topLeading) {
                        // The side panel and preview are the only views that
                        // participate in the row's layout. The WB popup is
                        // drawn as a sibling overlay below, so opening it
                        // cannot change the side panel's position or width.
                        HStack(alignment: .top, spacing: sidePanelGap) {
                            sidePanel()
                                .frame(width: sidePanelWidth, height: mainRowHeight)
                                .clipShape(panelShape)

                            cameraFeed(
                                ratio: previewRatio
                            )
                                .frame(
                                    width: previewWidth,
                                    height: mainRowHeight
                                )
                                .clipShape(previewShape)
                        }

                        if isWhiteBalancePopupPresented {
                            whiteBalancePopup()
                                // Anchor the popup to the camera preview itself:
                                // its leading edge is 8pt inside the preview.
                                // It is an overlay, so it never moves the side
                                // panel or changes the preview layout.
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
                    .frame(width: sidePanelWidth + sidePanelGap + previewWidth, height: mainRowHeight, alignment: .topLeading)
                    .padding(.leading, sidePanelGap)
                    .padding(.trailing, previewTrailingGap)
                    .zIndex(10)

                    lensStack(axis: .horizontal)
                        .frame(width: framedContentWidth)
                        .padding(.top, borderBottomInset)

                    // Bottom gap between the lens picker and the rounded
                    // border matches the top gap above (both borderBottomInset),
                    // so the lens picker reads as vertically centered
                    // between the preview and the border.
                    Spacer(minLength: 0).frame(height: borderBottomInset)
                }
                // An explicit width (rather than horizontal padding) keeps
                // this group from being proposed the full screen width by
                // its infinity-width children above, which would otherwise
                // cancel out the horizontal inset and let it overflow to
                // the screen edges.
                .frame(width: framedContentWidth)
                .background {
                    // Filled only within the same top-inset border shape, so
                    // the magenta body gradient shows through above it.
                    TopInsetRoundedRect(topInset: borderTopInset, cornerRadius: 52, bottomTrailingRadius: 20)
                        .fill(Color.black)
                }
                // Clips everything inside (including the side panel's own
                // rectangular background) to the same inset, rounded shape,
                // so nothing — like the panel's square corner — can render
                // outside the border curve.
                .clipShape(TopInsetRoundedRect(topInset: borderTopInset, cornerRadius: 52, bottomTrailingRadius: 20))
                .overlay {
                    // Inset from the top only, so the border shifts down
                    // without moving any of the content it surrounds. The
                    // stroke itself is two stacked gradients (a horizontal
                    // sweep + a vertical top-fade) composited with the
                    // "overlay" blend mode against whatever's underneath.
                    ZStack {
                        TopInsetRoundedRect(topInset: borderTopInset, cornerRadius: 52, bottomTrailingRadius: 20)
                            .stroke(windowBorderHorizontalGradient, lineWidth: 8)

                        TopInsetRoundedRect(topInset: borderTopInset, cornerRadius: 52, bottomTrailingRadius: 20)
                            .stroke(windowBorderVerticalFade, lineWidth: 8)
                    }
                    .blendMode(.overlay)
                }

                glassGroup {
                    captureControlsRow(panelHeight: captureRowHeight)
                }
                .frame(
                    width: geo.size.width,
                    height: captureRowHeight,
                    alignment: .top
                )
            }
            .onChange(of: geo.size) {
                updateTopInset()
            }
        }
        .background(bodyGradient)
        .ignoresSafeArea()
        .task {
            lockInterfaceToPortrait()
            camera.start()
            updateTopInset()
            camera.updateOrientation()
            startZoomTimer()
            captureHapticGenerator.prepare()

            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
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
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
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

        if #available(iOS 16.0, *) {
            windowScene.requestGeometryUpdate(
                .iOS(interfaceOrientations: .portrait)
            ) { error in
                // A geometry request can be rejected while the scene is
                // transitioning. There is nothing to do in that case; the
                // next appearance/scene update will request portrait again.
                print("Portrait interface request failed:", error.localizedDescription)
            }
        }
    }

    private func updateTopInset() {
        let inset = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?
            .windows.first(where: { $0.isKeyWindow })?
            .safeAreaInsets.top ?? 0
        topInset = inset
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

    // MARK: - Camera feed (scaled to the true 4:3 sensor ratio, letterboxed)

    private func cameraFeed(ratio: CGFloat) -> some View {
        GeometryReader { geometry in
            let viewport = previewViewport(in: geometry.size, ratio: ratio)

            ZStack {
                Color.black

                ZStack {
                    CameraPreview(
                        session: camera.session
                    )

                    if camera.captureMode == .fast,
                       camera.selectedLens == .one,
                       camera.zoomFactor > 1 {
                        FastCompositionGuide(zoom: camera.zoomFactor)
                    }

                    if let data = camera.processedCaptureJPEGData,
                       let image = UIImage(data: data) {
                        let rotation = camera.processedCaptureDisplayRotation
                        let isLandscapeReview = abs(rotation.truncatingRemainder(dividingBy: 180)) > 45

                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            // Rotate the image around a frame whose dimensions
                            // are swapped for landscape. This lets the
                            // rotated image occupy the entire viewfinder
                            // boundary without clipping its edges or becoming
                            // artificially small.
                            .frame(
                                width: isLandscapeReview ? viewport.height : viewport.width,
                                height: isLandscapeReview ? viewport.width : viewport.height
                            )
                            .rotationEffect(.degrees(rotation))
                            .transition(.opacity)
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
                    .init(color: Color(hex: "701F4E"), location: 0.64),
                    .init(color: Color(hex: "1A0923"), location: 0.90),
                    .init(color: Color(hex: "3A1340"), location: 1.0)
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
                .init(color: Color(hex: "464646").opacity(0.30), location: 0.0),
                .init(color: Color.white, location: 0.5),
                .init(color: Color(hex: "464646").opacity(0.30), location: 1.0)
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

    private func previewViewport(in container: CGSize, ratio: CGFloat) -> CGSize {
        let height = min(container.height, container.width / ratio)
        return CGSize(width: height * ratio, height: height)
    }

    // MARK: - Portrait controls

    private func captureControlsRow(panelHeight: CGFloat) -> some View {
        let barLength = max(110, panelHeight - 84)

        return HStack(alignment: .center, spacing: 0) {
            captureModeControl
                .frame(width: 58)

            Spacer(minLength: 18)

            zoomCaptureDial

            Spacer(minLength: 18)

            exposureControlVertical(length: barLength, thickness: 45)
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

            flashButton(size: 24, rotatesContent: true)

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
                Image(systemName: isWhiteBalancePopupPresented ? "chevron.left" : whiteBalanceSymbolName(for: camera.whiteBalance, isSelected: true))
                    .font(.system(size: 22, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .rotationEffect(controlContentRotation)
                    .frame(width: 36, height: 36)
                    .foregroundStyle(.white)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isWhiteBalancePopupPresented ? "Close white balance" : camera.whiteBalance.rawValue.capitalized)

            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: "D9D9D9").opacity(0.1))
        .zIndex(3)
        .allowsHitTesting(true)
    }

    private func whiteBalanceSymbolName(
        for mode: CameraManager.WhiteBalance,
        isSelected: Bool = false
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
        let modes: [CameraManager.WhiteBalance] = [
            .auto,
            .daylight,
            .cloudy,
            .shade,
            .tungsten,
            .fluorescent,
            .flash
        ]

        return VStack(spacing: 0) {
            ForEach(modes) { mode in
                Button {
                    camera.setWhiteBalance(mode)
                    withAnimation(.smooth(duration: 0.28)) {
                        isWhiteBalancePopupPresented = false
                    }
                } label: {
                    ZStack {
                        if camera.whiteBalance == mode {
                            Circle()
                                .fill(Color(hex: "E87500"))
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
            }
        }
        .frame(width: 50)
        .adaptiveGlass(isInteractive: false, in: Capsule())
    }

    /// Selected-state fill for the capture mode indicator: a horizontal
    /// orange gradient, layered over the indicator's own liquid glass.
    private var captureModeSelectedGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: "3B1100"), Color(hex: "8C3605")],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    /// The selected mode's indicator: its own rounded capsule, layered
    /// above the base capsule — rather than a flat color painted directly
    /// onto the base capsule's surface. No liquid glass here; just the
    /// gradient fill.
    private var captureModeIndicator: some View {
        Capsule()
            .fill(captureModeSelectedGradient)
            .frame(width: 56, height: 78)
            .innerShadow(
                Capsule(),
                color: .white.opacity(0.2),
                radius: 3,
                x: -1,
                y: 0
            )
    }

    private var captureModeControl: some View {
        // A single capsule (not one per button) encloses both buttons in
        // one continuous noninteractive glass surface. Unselected buttons
        // have no fill or stroke of their own, so only the base capsule's
        // glass shows through them. The inner shadow along the left edge is
        // drawn once on the base capsule itself, not per-button, so it
        // reads as one shadow cast into the whole pill rather than
        // repeating at each button's own boundary.
        VStack(spacing: 0) {
            ForEach(CameraManager.CaptureMode.allCases) { mode in
                let isSelected = camera.captureMode == mode

                Button {
                    camera.setCaptureMode(mode)
                } label: {
                    ZStack(alignment: mode == .slow ? .top : .bottom) {
                        // Reserves the button's own slot size; the
                        // indicator (and its icon) can extend past this
                        // via the padding below without affecting layout.
                        Color.clear
                            .frame(width: 62, height: 73)

                        if isSelected {
                            captureModeIndicator
                                .padding(.horizontal, 3)
                                .padding(mode == .slow ? .top : .bottom, 3)
                                .overlay {
                                    Image(systemName: mode == .slow ? "tortoise.fill" : "hare.fill")
                                        .font(.system(size: 15, weight: .semibold))
                                        .rotationEffect(controlContentRotation)
                                        .foregroundStyle(.white)
                                }
                        } else {
                            // The selected indicator in the *other* slot
                            // bulges 8px past the shared boundary into this
                            // one (78px indicator + 3px edge padding − 73px
                            // slot). Center the icon in the remaining free
                            // space instead of the full slot, so it isn't
                            // pinned right at the base capsule's edge.
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                Image(systemName: mode == .slow ? "tortoise.fill" : "hare.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .rotationEffect(controlContentRotation)
                                    .foregroundStyle(.white.opacity(0.25))
                                Spacer(minLength: 0)
                            }
                            .frame(width: 62, height: 73)
                            .padding(mode == .slow ? .bottom : .top, 8)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
            }
        }
        .background {
            // Drawn as a background layer (rather than the previous
            // self-overlay), so the base capsule's own inner shadow sits
            // behind the buttons — including the opaque selected
            // indicator — instead of painting on top of it. A flat fill,
            // not glass, per spec: no material or tint layered behind or
            // on top of the 000000-at-20%-alpha color.
            Capsule()
                .fill(Color.black.opacity(0.2))
                .innerShadow(
                    Capsule(),
                    color: .black.opacity(0.8),
                    radius: 10,
                    x: -1,
                    y: 0
                )
        }
        .clipShape(Capsule())
    }

    /// A fixed exposure ruler. The tick marks are purely visual and never
    /// move with the current EV value. A completed swipe changes exposure by
    /// exactly one 0.3-EV step.
    private func exposureControlVertical(length: CGFloat, thickness: CGFloat) -> some View {
        ExposureRuler(range: camera.exposureRange, value: exposureBinding, axis: .vertical)
            .frame(width: thickness, height: length)
            .adaptiveGlass(in: Capsule())
    }

    // MARK: - Lens

    private func lensStack(axis: Axis, compact: Bool = false) -> some View {
        let layout: AnyLayout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: compact ? 3 : 8))
            : AnyLayout(VStackLayout(spacing: 14))

        let options: [ZoomOption] = [.half, .one, .onePointFive, .two, .four]
        let buttonSize: CGFloat = compact ? 38 : 50

        return layout {
            ForEach(options) { option in
                Button {
                    select(option)
                } label: {
                    Text(option.label)
                        .font(.system(size: compact ? 11 : 13, weight: .medium))
                        .rotationEffect(controlContentRotation)
                        .frame(width: buttonSize, height: buttonSize)
                        .adaptiveGlass(
                            tint: isSelected(option) ? .white : nil,
                            in: Circle()
                        )
                        .foregroundStyle(
                            isSelected(option) ? .black : .white
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func lensAndFlashControl(axis: Axis, compact: Bool = false) -> some View {
        let layout: AnyLayout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: compact ? 3 : 8))
            : AnyLayout(VStackLayout(spacing: compact ? 3 : 8))

        return layout {
            flashButton(size: compact ? 38 : 50)
            lensStack(axis: axis, compact: compact)
        }
    }

    private func flashButton(size: CGFloat, rotatesContent: Bool = false) -> some View {
        Button {
            camera.cycleFlashMode()
        } label: {
            Image(systemName: flashSymbol)
                .font(.system(size: size < 30 ? 20 : 18, weight: .semibold))
                .rotationEffect(rotatesContent ? controlContentRotation : .zero)
                .frame(width: size, height: size)
                .foregroundStyle(.white)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            zoom: camera.displayedZoomFactor,
            isDialEnabled: camera.isZoomDialEnabled,
            allowsZoomIn: camera.canIncreaseZoomWithDial,
            isCaptureEnabled: camera.isReady && !camera.isLensSwitchInProgress,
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
                    zoomVelocity = 0
                    camera.switchToWideFromUltrawideDial()
                } else {
                    zoomVelocity = 0
                }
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

    private func select(_ option: ZoomOption) {
        camera.selectZoomControl(option.zoomFactor)
    }

    private func isSelected(_ option: ZoomOption) -> Bool {
        abs(camera.selectedZoomControl - option.zoomFactor) < 0.05
    }

    // MARK: - White Balance

    private func whiteBalanceControl(axis: Axis) -> some View {
        let layout: AnyLayout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 6))
            : AnyLayout(VStackLayout(spacing: 6))

        return whiteBalanceGlassGroup {
            layout {
                ForEach(CameraManager.WhiteBalance.allCases.reversed()) { mode in
                    Button {
                        camera.setWhiteBalance(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 13, weight: .semibold))
                            .frame(
                                width: axis == .vertical ? 60 : nil,
                                height: axis == .horizontal ? 40 : 74
                            )
                            .frame(maxWidth: axis == .horizontal ? .infinity : nil)
                            .adaptiveGlass(
                                tint: camera.whiteBalance == mode ? .white : nil,
                                in: Capsule()
                            )
                            .foregroundStyle(
                                camera.whiteBalance == mode ? .black : .white.opacity(0.7)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Zoom dial / shutter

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

private struct ZoomCaptureDial: View {
    let zoom: CGFloat
    let isDialEnabled: Bool
    let allowsZoomIn: Bool
    let isCaptureEnabled: Bool
    @Binding var angle: CGFloat
    let onVelocityChanged: (CGFloat) -> Void
    let capture: () -> Void

    // Match the larger camera-style dial while keeping the shutter button
    // exactly the same size.
    private let dialSize: CGFloat = 210
    private let centerCircleSize: CGFloat = 70
    // A fixed, non-rotating ring that visually anchors the shutter button to
    // the dial. It never rotates or otherwise animates with the nib.
    private let anchorCircleSize: CGFloat = 140
    private let maximumAngle: CGFloat = .pi / 8
    // The ring is drawn centered on the button's own edge (not around an
    // enlarged frame), so there's no gap between the button and the ring.
    private let blueRingWidth: CGFloat = 6


    // Shared with the nib, so the anchor ring dims exactly in step with it
    // rather than having its own separate fade.
    private var dialAccentOpacity: Double {
        isDialEnabled ? 1 : 0.35
    }

    private var blueRingGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: "114A8F"), Color(hex: "4884C6")],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // Shared by the middle (anchor) circle and the zoom nib, so they read as
    // the same flat surface.
    private var middleAndNibTint: Color {
        Color(hex: "AD91A1")
    }

    var body: some View {
        ZStack {
            // Base disk: plain untinted glass, no color layered on it.
            Circle()
                .adaptiveGlass(isInteractive: false, in: Circle())

            // The middle circle and the nib are both flat fills — not
            // glass — sitting directly on top of the base disk, in the
            // exact same ffffff-at-50%-alpha shade. Using glass here (as
            // before) let its own blur/refraction tint each circle
            // slightly differently depending on what's behind it, which is
            // why they didn't visually match; a flat fill guarantees they
            // read as one identical color regardless of background.
            Circle()
                .fill(middleAndNibTint)
                .frame(width: anchorCircleSize, height: anchorCircleSize)
                .opacity(dialAccentOpacity)

            // A flat fill (no glass effect) for the nib: Liquid Glass shapes
            // apply their own subtle scale/morph animation on interaction,
            // which was what made the triangle visibly grow while dragging
            // to zoom. A plain fill in the same shade as the middle circle
            // avoids that animation entirely while still matching the spec.
            ZoomNibShape()
                .fill(middleAndNibTint)
                .frame(width: 39, height: 96)
                .offset(y: -(dialSize / 2 - 48))
                .rotationEffect(.radians(angle))
                .opacity(dialAccentOpacity)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { updateNib(translation: $0.translation) }
                        .onEnded { _ in
                            onVelocityChanged(0)
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                                angle = 0
                            }
                        }
                )
                .allowsHitTesting(isDialEnabled)

            Button(action: capture) {
                // One plain circle — no inner stroke — with the blue ring
                // stroked directly on its edge at the button's own size, so
                // there's no gap between the button and the ring.
                Circle()
                    // Not interactive: the system's interactive-glass press
                    // animation was what made the whole dial visibly expand
                    // on tap, which isn't wanted here.
                    .adaptiveGlass(tint: .white, isInteractive: false, in: Circle())
                    .frame(width: centerCircleSize, height: centerCircleSize)
                    .overlay {
                        Circle()
                            .stroke(blueRingGradient, lineWidth: blueRingWidth)
                            .frame(width: centerCircleSize, height: centerCircleSize)
                    }
            }
            .buttonStyle(.plain)
            .disabled(!isCaptureEnabled)
            .opacity(isCaptureEnabled ? 1 : 0.45)
        }
        .frame(width: dialSize, height: dialSize)
    }

    private func updateNib(translation: CGSize) {
        angle = min(max(translation.width / 85, -maximumAngle), maximumAngle)

        let normalized = angle / maximumAngle
        guard abs(normalized) >= 0.06 else {
            onVelocityChanged(0)
            return
        }

        let magnitude = abs(normalized)
        let speed = 0.002 + pow(magnitude, 1.5) * 0.045
        let direction: CGFloat = normalized > 0 ? 1 : -1

        guard direction < 0 || allowsZoomIn else {
            onVelocityChanged(0)
            return
        }

        // Slower zoom-out near 1× makes it easy to settle on the native view.
        let zoomOutMultiplier: CGFloat
        switch zoom {
        case 3...:
            zoomOutMultiplier = 0.8
        case 1.5..<3:
            zoomOutMultiplier = 0.3
        case 1..<1.5:
            zoomOutMultiplier = 0.1
        default:
            zoomOutMultiplier = 0
        }

        onVelocityChanged(direction * speed * (direction > 0 ? 1 : zoomOutMultiplier))
    }
}

private struct ZoomNibShape: Shape {
    func path(in rect: CGRect) -> Path {
        let width = rect.width
        let height = rect.height
        var path = Path()

        path.move(to: CGPoint(x: width * 0.36, y: 8.13))
        path.addQuadCurve(
            to: CGPoint(x: width * 0.64, y: 8.13),
            control: CGPoint(x: width / 2, y: -3.25)
        )
        path.addLine(to: CGPoint(x: width * 0.82, y: height - 24.38))
        path.addQuadCurve(
            to: CGPoint(x: width * 0.18, y: height - 24.38),
            control: CGPoint(x: width / 2, y: height + 3.25)
        )
        path.closeSubpath()
        return path
    }
}

/// Fast mode never changes the wide camera's hardware zoom. This guide marks
/// the exact centered region that DNG conversion crops for the selected zoom.
private struct FastCompositionGuide: View {
    let zoom: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let factor = min(max(zoom, 1), 4)
            let size = CGSize(
                width: geometry.size.width / factor,
                height: geometry.size.height / factor
            )
            let origin = CGPoint(
                x: (geometry.size.width - size.width) / 2,
                y: (geometry.size.height - size.height) / 2
            )

            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.52)
                    .mask {
                        Rectangle()
                            .fill(.white)
                            .overlay(alignment: .center) {
                                Rectangle()
                                    .frame(width: size.width, height: size.height)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }

                Rectangle()
                    .stroke(.white.opacity(0.85), lineWidth: 1.5)
                    .frame(width: size.width, height: size.height)
                    .position(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
            }
            .compositingGroup()
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Exposure ruler (fixed tick strip, 0.3 EV per swipe)

private struct ExposureRuler: View {
    let range: ClosedRange<Double>
    @Binding var value: Double
    var step: Double = 0.3
    var tickSpacing: CGFloat = 0
    var axis: Axis = .horizontal

    // Eleven fixed marks, like the reference design. Their positions never
    // depend on exposureBias; only the value changes after a swipe.
    private let tickCount = 11
    private let middleTickIndex = 5

    @State private var dragStartTranslation: CGFloat?
    private let hapticGenerator = UISelectionFeedbackGenerator()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(0..<tickCount, id: \.self) { index in
                    tickMark(isMiddle: index == middleTickIndex)
                        .position(tickPosition(index: index, geo: geo))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { drag in
                        if dragStartTranslation == nil {
                            dragStartTranslation = axis == .horizontal
                                ? drag.translation.width
                                : drag.translation.height
                            hapticGenerator.prepare()
                        }
                    }
                    .onEnded { drag in
                        let translation = axis == .horizontal
                            ? drag.translation.width
                            : drag.translation.height

                        // One completed swipe = exactly one 0.3 EV change,
                        // with a single haptic tick confirming the increment.
                        // For the vertical ruler, swiping up increases EV and
                        // swiping down decreases EV.
                        let threshold: CGFloat = 18
                        if abs(translation) >= threshold {
                            let direction: Double
                            if axis == .vertical {
                                direction = translation < 0 ? 1 : -1
                            } else {
                                direction = translation > 0 ? 1 : -1
                            }

                            let next = value + direction * step
                            let clamped = min(max(next, range.lowerBound), range.upperBound)
                            if clamped != value {
                                hapticGenerator.selectionChanged()
                            }
                            value = clamped
                        }

                        dragStartTranslation = nil
                    }
            )
        }
    }

    private func tickPosition(index: Int, geo: GeometryProxy) -> CGPoint {
        let fraction = CGFloat(index) / CGFloat(tickCount - 1)
        if axis == .vertical {
            return CGPoint(
                x: geo.size.width / 2,
                y: fraction * geo.size.height
            )
        } else {
            return CGPoint(
                x: fraction * geo.size.width,
                y: geo.size.height / 2
            )
        }
    }

    @ViewBuilder
    private func tickMark(isMiddle: Bool) -> some View {
        let longSide: CGFloat = isMiddle ? 22 : 13
        let thickness: CGFloat = isMiddle ? 2.5 : 1.5

        Capsule()
            .fill(.white.opacity(isMiddle ? 1 : 0.72))
            .frame(
                width: axis == .horizontal ? thickness : longSide,
                height: axis == .horizontal ? longSide : thickness
            )
    }
}

// MARK: - Liquid Glass helpers (with graceful fallback pre-iOS 26)

private extension View {
    @ViewBuilder
    func adaptiveGlass<S: Shape>(tint: Color? = nil, isInteractive: Bool = true, in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            let baseGlass: Glass = tint.map { Glass.regular.tint($0) } ?? Glass.regular
            self.glassEffect(isInteractive ? baseGlass.interactive() : baseGlass, in: shape)
        } else {
            self
                .background(tint ?? .clear, in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(.white.opacity(0.15), lineWidth: 1))
        }
    }

    /// An approximated inner shadow: a blurred, offset stroke of `shape`,
    /// masked back down to `shape`'s own interior so the blur can't spill
    /// outside its bounds. Offsetting on only one axis (e.g. `x: -1`) makes
    /// the shadow read as hugging that one edge rather than framing all
    /// sides evenly.
    @ViewBuilder
    func innerShadow<S: Shape>(
        _ shape: S,
        color: Color = .black,
        radius: CGFloat,
        x: CGFloat = 0,
        y: CGFloat = 0
    ) -> some View {
        self
            .clipShape(shape)
            .overlay(
                shape
                    .stroke(color, lineWidth: radius)
                    .offset(x: x, y: y)
                    .blur(radius: radius / 2)
                    .mask(shape)
            )
    }
}

@ViewBuilder
private func glassGroup<Content: View>(
    spacing: CGFloat = 20,
    @ViewBuilder content: () -> Content
) -> some View {
    // Keep every control's liquid-glass surface, but don't put them in a
    // shared GlassEffectContainer; that container animates nearby controls as
    // one bubbling group.
    content()
}

/// Only Auto and Cloudy share a glass container, so they retain their paired
/// bubbling interaction without coupling the rest of the camera controls.
@ViewBuilder
private func whiteBalanceGlassGroup<Content: View>(
    @ViewBuilder content: () -> Content
) -> some View {
    if #available(iOS 26.0, *) {
        GlassEffectContainer(spacing: 6) {
            content()
        }
    } else {
        content()
    }
}

// MARK: - Camera preview (full 4:3 sensor image, no crop)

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
        if #available(iOS 17.0, *) {
            connection.videoRotationAngle = 90
        } else {
            guard connection.isVideoOrientationSupported else { return }
            connection.videoOrientation = .portrait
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

private extension CameraManager {
    var exposureRange: ClosedRange<Double> {
        Double(minExposureBias)...Double(maxExposureBias)
    }
}

private extension Color {
    /// Convenience initializer for design-spec hex colors like "701F4E".
    init(hex: String) {
        let sanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        Scanner(string: sanitized).scanHexInt64(&value)
        let r = Double((value & 0xFF0000) >> 16) / 255.0
        let g = Double((value & 0x00FF00) >> 8) / 255.0
        let b = Double(value & 0x0000FF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}


#Preview {
    CameraView()
}
