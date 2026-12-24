import CoreGraphics
import Testing
@testable import cam

@MainActor
struct CameraGeometryTests {
    @Test(arguments: [
        (zoom: CGFloat(0.5), millimeters: 24),
        (zoom: CGFloat(1), millimeters: 24),
        (zoom: CGFloat(1.25), millimeters: 30),
        (zoom: CGFloat(1.5), millimeters: 35),
        (zoom: CGFloat(2), millimeters: 48),
        (zoom: CGFloat(2.4), millimeters: 59),
        (zoom: CGFloat(2.8), millimeters: 69),
        (zoom: CGFloat(4), millimeters: 96),
        (zoom: CGFloat(5), millimeters: 96)
    ])
    func wideLensReadoutUsesCalibratedFocalLength(testCase: (zoom: CGFloat, millimeters: Int)) {
        #expect(CameraManager.Lens.one.focalLength(for: testCase.zoom) == testCase.millimeters)
    }

    @Test func physicalLensesUseFixedFocalLengths() {
        #expect(CameraManager.Lens.half.focalLength(for: 4) == 14)
        #expect(CameraManager.Lens.four.focalLength(for: 1) == 100)
    }

    @Test func zoomCropPreservesCenterAndUsesCroppedDimensions() {
        let extent = CGRect(x: 40, y: -20, width: 4_000, height: 3_000)
        let cropped = extent.centeredZoomCrop(zoomFactor: 2)

        #expect(cropped == CGRect(x: 1_040, y: 730, width: 2_000, height: 1_500))
        #expect(extent.centeredZoomCrop(zoomFactor: 1) == extent)
        #expect(extent.centeredZoomCrop(zoomFactor: 0.5) == extent)
    }
}
