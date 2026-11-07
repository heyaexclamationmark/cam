//
//  dngconvo.swift
//  cam
//
//  Created by hy 2024 on 8/21/26.
//

import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Converts Adobe Digital Negative (DNG) RAW images to JPEG files.
///
/// A zoom factor crops the developed RAW image around its center. The crop is
/// intentionally exported at its cropped dimensions.
enum DNGConverter {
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

    /// Converts the DNG at `dngPath` to a JPEG at `jpegPath`.
    ///
    /// - Parameters:
    ///   - dngPath: Absolute or relative filesystem path of the source DNG.
    ///   - jpegPath: Destination filesystem path for the JPEG. Its parent
    ///     directory must already exist.
    /// - Returns: The destination URL, after a successful conversion.
    @discardableResult
    static func convert(
        dngPath: String,
        jpegPath: String,
        zoomFactor: CGFloat = 1
    ) throws -> URL {
        try convert(
            dngURL: URL(fileURLWithPath: dngPath),
            jpegURL: URL(fileURLWithPath: jpegPath),
            zoomFactor: zoomFactor
        )
    }

    /// Converts `dngURL` to `jpegURL` using 90% JPEG quality.
    ///
    /// A value greater than 1 for `zoomFactor` performs a centered digital
    /// zoom before the RAW-development finishing steps.
    @discardableResult
    static func convert(
        dngURL: URL,
        jpegURL: URL,
        zoomFactor: CGFloat = 1
    ) throws -> URL {
        // Develop the DNG as RAW rather than relying on Core Image's default
        // file decode, matching the development controls from main.swift.
        guard let rawFilter = CIRAWFilter(imageURL: dngURL) else {
            throw ConversionError.cannotCreateRAWFilter(dngURL)
        }

        rawFilter.neutralTemperature += 0
        rawFilter.detailAmount = 0
        rawFilter.luminanceNoiseReductionAmount = 0.0
        rawFilter.colorNoiseReductionAmount = 1.5
        rawFilter.localToneMapAmount = 0
        rawFilter.boostAmount = 0.67
        rawFilter.isLensCorrectionEnabled = false
        rawFilter.isGamutMappingEnabled = false
        rawFilter.exposure = 0

        guard let image = rawFilter.outputImage else {
            throw ConversionError.cannotReadDNG(dngURL)
        }

        // CIRAWFilter develops the sensor image, while the DNG stores the
        // physical capture orientation in ImageIO metadata. Apply that
        // orientation before cropping so a landscape-held capture is also
        // landscape in the processed JPEG.
     
        let orientedImage = image

        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw ConversionError.unsupportedColorSpace
        }

        let zoom = max(zoomFactor, 1)
        let outputImage: CIImage

        if zoom > 1 {
            let extent = orientedImage.extent
            let cropRect = CGRect(
                x: extent.midX - extent.width / (2 * zoom),
                y: extent.midY - extent.height / (2 * zoom),
                width: extent.width / zoom,
                height: extent.height / zoom
            )

     
            outputImage = orientedImage
                .cropped(to: cropRect)
      /*           .transformed(
                     by: CGAffineTransform(
                         translationX: -cropRect.minX,
                         y: -cropRect.minY
                     )
                 )
             .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))   */
        } else {
            outputImage = orientedImage
        }

        let vibrantImage = outputImage.applyingFilter(
            "CIVibrance",
            parameters: ["inputAmount": 0.15]
        )

        // Overlay a lightly blurred version of the developed image, matching
        // main.swift's softening pass without allowing Gaussian blur to grow
        // the exported image extent.
        let blurredImage = vibrantImage
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2])
            .cropped(to: vibrantImage.extent)
        let blurredLayer = blurredImage.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.20)
            ]
        )
        let finalImage = blurredLayer.composited(over: vibrantImage)
     

        let context = CIContext()
        try context.writeJPEGRepresentation(
            of: finalImage,
            to: jpegURL,
            colorSpace: sRGB,
            options: [
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 1.00
            ]
        )

        return jpegURL
    }


}
