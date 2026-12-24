import SwiftUI
import UIKit

struct CaptureModePicker: View {
    let selection: CameraManager.CaptureMode
    let rotation: Angle
    let onSelect: (CameraManager.CaptureMode) -> Void

    private var captureModeSelectedGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: 0x3B1100), Color(hex: 0x8C3605)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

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

    var body: some View {
        VStack(spacing: 0) {
            ForEach(CameraManager.CaptureMode.allCases) { mode in
                let isSelected = selection == mode
                let icon = Image(systemName: mode == .slow ? "tortoise.fill" : "hare.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .rotationEffect(rotation)

                Button {
                    onSelect(mode)
                } label: {
                    ZStack(alignment: mode == .slow ? .top : .bottom) {
                        Color.clear
                            .frame(width: 62, height: 73)

                        if isSelected {
                            captureModeIndicator
                                .padding(.horizontal, 3)
                                .padding(mode == .slow ? .top : .bottom, 3)
                                .overlay {
                                    icon.foregroundStyle(.white)
                                }
                        } else {
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                icon.foregroundStyle(.white.opacity(0.25))
                                Spacer(minLength: 0)
                            }
                            .frame(width: 62, height: 73)
                            .padding(mode == .slow ? .bottom : .top, 8)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
                .accessibilityIdentifier("camera.captureMode.\(mode.rawValue)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .background {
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
}

struct ZoomCaptureDial: View {
    let zoom: CGFloat
    let isDialEnabled: Bool
    let allowsZoomIn: Bool
    let isCaptureEnabled: Bool
    @Binding var angle: CGFloat
    let onVelocityChanged: (CGFloat) -> Void
    let capture: () -> Void

    private let dialSize: CGFloat = 210
    private let centerCircleSize: CGFloat = 70
    private let anchorCircleSize: CGFloat = 140
    private let maximumAngle: CGFloat = .pi / 8
    private let blueRingWidth: CGFloat = 6

    private var dialAccentOpacity: Double {
        isDialEnabled ? 1 : 0.35
    }

    private var blueRingGradient: LinearGradient {
        LinearGradient(
            colors: [Color(hex: 0x114A8F), Color(hex: 0x4884C6)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var middleAndNibTint: Color {
        Color(hex: 0xAD91A1)
    }

    var body: some View {
        ZStack {
            Circle()
                .cameraGlass(isInteractive: false, in: Circle())

            Circle()
                .fill(middleAndNibTint)
                .frame(width: anchorCircleSize, height: anchorCircleSize)
                .opacity(dialAccentOpacity)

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
                Circle()
                    // Keep the dial the same size when the shutter is pressed.
                    .cameraGlass(tint: .white, isInteractive: false, in: Circle())
                    .frame(width: centerCircleSize, height: centerCircleSize)
                    .overlay {
                        Circle()
                            .stroke(blueRingGradient, lineWidth: blueRingWidth)
                            .frame(width: centerCircleSize, height: centerCircleSize)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shutter")
            .accessibilityIdentifier("camera.shutter")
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

struct ExposureRuler: View {
    let range: ClosedRange<Double>
    @Binding var value: Double

    private let step = 0.3
    private let tickCount = 11
    private let swipeThreshold: CGFloat = 18

    @GestureState private var isDragging = false
    private let hapticGenerator = UISelectionFeedbackGenerator()

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ForEach(0..<tickCount, id: \.self) { index in
                    let isMiddle = index == tickCount / 2
                    let fraction = CGFloat(index) / CGFloat(tickCount - 1)

                    Capsule()
                        .fill(.white.opacity(isMiddle ? 1 : 0.72))
                        .frame(width: isMiddle ? 22 : 13, height: isMiddle ? 2.5 : 1.5)
                        .position(x: geometry.size.width / 2, y: fraction * geometry.size.height)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 8)
                    .updating($isDragging) { _, dragging, _ in
                        dragging = true
                    }
                    .onEnded { drag in
                        adjustExposure(for: drag.translation.height)
                    }
            )
            .onChange(of: isDragging) { _, dragging in
                if dragging {
                    hapticGenerator.prepare()
                }
            }
        }
    }

    private func adjustExposure(for translation: CGFloat) {
        guard abs(translation) >= swipeThreshold else { return }

        // A completed upward swipe increases EV by one step.
        let next = value + (translation < 0 ? step : -step)
        let clamped = min(max(next, range.lowerBound), range.upperBound)
        if clamped != value {
            hapticGenerator.selectionChanged()
        }
        value = clamped
    }
}
