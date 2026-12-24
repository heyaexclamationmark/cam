import AVFoundation
import Foundation

extension CameraManager {
    enum Lens: String, CaseIterable, Identifiable, Hashable {
        case half = "0.5x"
        case one = "1x"
        case four = "4x"
        var id: String { rawValue }

        var deviceType: AVCaptureDevice.DeviceType {
            switch self {
            case .half: return .builtInUltraWideCamera
            case .one: return .builtInWideAngleCamera
            case .four: return .builtInTelephotoCamera
            }
        }

        /// Wide-angle values follow the calibrated 35 mm-equivalent readout.
        func focalLength(for zoomFactor: CGFloat) -> Int {
            switch self {
            case .half:
                return 14

            case .four:
                return 100

            case .one:
                let zoom = min(max(zoomFactor, 1), 4)

                switch zoom {
                case 1..<1.5:
                    return Int(round(interpolate(zoom, x0: 1, y0: 24, x1: 1.5, y1: 35)))
                case 1.5..<2:
                    return Int(round(interpolate(zoom, x0: 1.5, y0: 35, x1: 2, y1: 48)))
                case 2..<2.8:
                    return Int(round(interpolate(zoom, x0: 2, y0: 48, x1: 2.8, y1: 69)))
                default:
                    return Int(round(interpolate(zoom, x0: 2.8, y0: 69, x1: 4, y1: 96)))
                }
            }
        }

        private func interpolate(
            _ x: CGFloat,
            x0: CGFloat,
            y0: CGFloat,
            x1: CGFloat,
            y1: CGFloat
        ) -> CGFloat {
            y0 + (x - x0) * (y1 - y0) / (x1 - x0)
        }
    }

    enum WhiteBalance: String, CaseIterable, Identifiable {
        case auto = "AUTO"
        case daylight = "DAYLIGHT"
        case cloudy = "CLOUDY"
        case shade = "SHADE"
        case tungsten = "TUNGSTEN"
        case fluorescent = "FLUORESCENT"
        case flash = "FLASH"

        var id: String { rawValue }
    }

    enum CaptureMode: String, CaseIterable, Identifiable {
        case slow
        case fast

        var id: String { rawValue }
        var title: String { rawValue.uppercased() }
    }
}
