import Foundation
import Photos
import UniformTypeIdentifiers

nonisolated enum PhotoExport {
    static func develop(_ dngData: Data, zoomFactor: CGFloat) throws -> Data {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }

        let dngURL = directory.appendingPathComponent("capture.dng")
        let jpegURL = directory.appendingPathComponent("capture.jpg")

        try dngData.write(to: dngURL)
        try DNGConverter.convert(dngURL: dngURL, jpegURL: jpegURL, zoomFactor: zoomFactor)
        return try Data(contentsOf: jpegURL)
    }

    static func save(
        jpegData: Data,
        dngData: Data?,
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "DNG-\(formatter.string(from: Date()))"

        PHPhotoLibrary.shared().performChanges {
            if let dngData {
                addPhoto(dngData, filename: "\(filename).dng", type: .dng)
            }
            addPhoto(jpegData, filename: "\(filename).jpg", type: .jpeg)
        } completionHandler: { success, error in
            completion(success ? nil : error ?? SaveError.failed)
        }
    }

    private static func addPhoto(_ data: Data, filename: String, type: UTType) {
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = filename
        options.contentType = type
        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
    }

    private enum SaveError: LocalizedError {
        case failed

        var errorDescription: String? {
            "The capture could not be saved to Photos."
        }
    }
}
