import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Develops a DNG and writes a centered, cropped JPEG at the resulting dimensions.
nonisolated enum DNGConverter {
    enum ConversionError: LocalizedError {
        case cannotReadDNG(URL)
        case cannotCreateRAWFilter(URL)
        case unsupportedColorSpace

        var errorDescription: String? {
            switch self {
            case .cannotReadDNG(let url):
                return "Could not read a DNG image at \(url.path)."
            case .cannotCreateRAWFilter(let url):
                return "Could not create a RAW filter for \(url.path)."
            case .unsupportedColorSpace:
                return "Could not create an sRGB color space for JPEG output."
            }
        }
    }

    private static let context = CIContext()

    static func convert(dngURL: URL, jpegURL: URL, zoomFactor: CGFloat) throws {
        guard let rawFilter = CIRAWFilter(imageURL: dngURL) else {
            throw ConversionError.cannotCreateRAWFilter(dngURL)
        }

        rawFilter.detailAmount = 0
        rawFilter.luminanceNoiseReductionAmount = 0
        rawFilter.colorNoiseReductionAmount = 1.5
        rawFilter.localToneMapAmount = 0
        rawFilter.boostAmount = 0.67
        rawFilter.isLensCorrectionEnabled = false
        rawFilter.isGamutMappingEnabled = false
        rawFilter.exposure = 0

        guard let image = rawFilter.outputImage else {
            throw ConversionError.cannotReadDNG(dngURL)
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw ConversionError.unsupportedColorSpace
        }

        let croppedImage = zoomFactor > 1
            ? image.cropped(to: image.extent.centeredZoomCrop(zoomFactor: zoomFactor))
            : image
        let vibrantImage = croppedImage.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.15])

        // Limit the softening layer to the original crop.
        let blurredLayer = vibrantImage
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2])
            .cropped(to: vibrantImage.extent)
            .applyingFilter(
                "CIColorMatrix",
                parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.2)]
            )

        try context.writeJPEGRepresentation(
            of: blurredLayer.composited(over: vibrantImage),
            to: jpegURL,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 1.0]
        )
    }
}

extension CGRect {
    nonisolated func centeredZoomCrop(zoomFactor: CGFloat) -> CGRect {
        guard zoomFactor > 1 else { return self }

        let croppedWidth = width / zoomFactor
        let croppedHeight = height / zoomFactor
        return CGRect(
            x: midX - croppedWidth / 2,
            y: midY - croppedHeight / 2,
            width: croppedWidth,
            height: croppedHeight
        )
    }
}
