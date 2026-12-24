import SwiftUI

extension View {
    func cameraGlass<S: Shape>(tint: Color? = nil, isInteractive: Bool = true, in shape: S) -> some View {
        let glass = tint.map { Glass.regular.tint($0) } ?? Glass.regular
        return glassEffect(isInteractive ? glass.interactive() : glass, in: shape)
    }

    /// Masks the blurred stroke so the shadow stays within the shape.
    func innerShadow<S: Shape>(
        _ shape: S,
        color: Color,
        radius: CGFloat,
        x: CGFloat,
        y: CGFloat
    ) -> some View {
        clipShape(shape)
            .overlay {
                shape
                    .stroke(color, lineWidth: radius)
                    .offset(x: x, y: y)
                    .blur(radius: radius / 2)
                    .mask(shape)
            }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
