import Foundation
import Combine
import AVFoundation
import UIKit
import QuartzCore

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()

    @Published private(set) var isReady = false
    @Published private(set) var selectedLens: Lens = .one
    @Published private(set) var whiteBalance: WhiteBalance = .auto
    @Published private(set) var exposureBias: Float = 0
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var isRawCaptureInProgress = false
    @Published private(set) var isCaptureBlackout = false
    @Published private(set) var captureReview: CaptureReview?
    @Published private(set) var flashMode: AVCaptureDevice.FlashMode = .off
    @Published private(set) var isFlashAvailable = false
    @Published private(set) var isLensSwitchInProgress = false
    @Published private(set) var selectedZoomControl: CGFloat = 1
    @Published var lastError: String?
    @Published private(set) var minExposureBias: Float = -2
    @Published private(set) var maxExposureBias: Float = 2
    @Published private(set) var captureMode: CaptureMode = .slow

    var isZoomDialEnabled: Bool {
        !isRawCaptureInProgress && !isLensSwitchInProgress
    }

    var canIncreaseZoomWithDial: Bool {
        selectedLens != .four
    }

    var effectiveFocalLengthMM: Int {
        selectedLens.focalLength(for: zoomFactor)
    }

    struct CaptureReview {
        let id = UUID()
        let jpegData: Data
        let rotation: Double
    }

    private struct Capture {
        let mode: CaptureMode
        let zoom: CGFloat
        let reviewRotation: Double
    }

    private struct ZoomSettle {
        let id = UUID()
        let startedAt: CFTimeInterval
        let requiredFrames: Int
        let minimumDuration: TimeInterval
        let completion: () -> Void
        var frameCount = 0
    }

    private let sessionQueue = DispatchQueue(label: "DNGCamera.session")
    private var currentDevice: AVCaptureDevice?
    private var photoDelegate: PhotoDelegate?
    // Mutated on sessionQueue. The published settings mirror the device state for SwiftUI.
    private var configuredCaptureMode: CaptureMode = .slow
    private var activeCapture: Capture?
    private var photoRotation: CGFloat = 90
    private let maximumAutomaticISO: Float = 500

    // Delivered frames confirm when the new zoom has reached the sensor pipeline.
    private let zoomSettleOutput = AVCaptureVideoDataOutput()
    private var zoomSettle: ZoomSettle?
    private var lastDeviceSwitchTime: CFTimeInterval = -.infinity
    private let recentSwitchWindow: TimeInterval = 1
    private let zoomSettleTimeout: TimeInterval = 0.5
    private let focusExposureSettleTimeout: TimeInterval = 1
    private let focusExposureSettlePollInterval: TimeInterval = 0.03

    override init() {
        super.init()

        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateOrientation),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )

        sessionQueue.async { [weak self] in
            self?.configure()
        }
    }

    deinit {
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session and controls

    func start() {
        sessionQueue.async { [weak self] in
            guard let self, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    /// Fast mode crops the developed RAW while keeping the wide preview at native 1×.
    func setCaptureMode(_ mode: CaptureMode) {
        guard !isRawCaptureInProgress else { return }

        sessionQueue.async { [weak self] in
            guard let self, self.activeCapture == nil, mode != self.configuredCaptureMode else { return }
            self.applyCaptureMode(mode)
        }
    }

    func selectZoomControl(_ zoom: CGFloat) {
        switch zoom {
        case ..<1:
            selectLens(.half, preset: zoom)
        case 4...:
            selectLens(.four, preset: zoom, wideZoom: 4)
        default:
            selectLens(.one, preset: zoom, wideZoom: zoom)
        }
    }

    func switchToWideFromUltrawideDial() {
        guard selectedLens == .half else { return }
        selectLens(.one, preset: 1, wideZoom: 1)
    }

    func selectTelephotoForMaximumZoom() {
        selectLens(.four, preset: 4, wideZoom: 4)
    }

    func returnToWideLensAtMaximumZoom() {
        guard selectedLens == .four else { return }

        // Start at the handoff point so the ongoing gesture can continue below 4×.
        selectLens(.one, preset: 1, wideZoom: 4)
    }

    private func selectLens(_ lens: Lens, preset: CGFloat, wideZoom: CGFloat? = nil) {
        guard !isRawCaptureInProgress, !isLensSwitchInProgress else { return }

        let previousPreset = selectedZoomControl
        let previousZoom = zoomFactor
        selectedZoomControl = preset
        if let wideZoom {
            setZoom(wideZoom)
        }

        guard lens != selectedLens else { return }

        isLensSwitchInProgress = true
        sessionQueue.async { [weak self] in
            guard let self else { return }

            let didSwitch = self.activeCapture == nil && self.switchLens(to: lens)
            DispatchQueue.main.async {
                if !didSwitch {
                    self.selectedZoomControl = previousPreset
                    if self.zoomFactor != previousZoom {
                        self.setZoom(previousZoom)
                    }
                }
                self.isLensSwitchInProgress = false
            }
        }
    }

    func setWhiteBalance(_ mode: WhiteBalance) {
        sessionQueue.async { [weak self] in
            guard let self,
                  let device = self.currentDevice else {
                return
            }

            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if self.applyWhiteBalance(mode, to: device) {
                    self.publish(\.whiteBalance, mode)
                }
            } catch {
                self.publishError(error)
            }
        }
    }

    func setExposureBias(_ value: Float) {
        sessionQueue.async { [weak self] in
            guard let self,
                  let device = self.currentDevice else {
                return
            }

            let clamped = min(
                max(value, device.minExposureTargetBias),
                device.maxExposureTargetBias
            )

            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                guard device.isExposureModeSupported(
                    .continuousAutoExposure
                ) else {
                    return
                }

                device.exposureMode = .continuousAutoExposure
                device.setExposureTargetBias(
                    self.captureExposureBias(for: clamped, device: device),
                    completionHandler: nil
                )

                self.publish(\.exposureBias, clamped)
            } catch {
                self.publishError(error)
            }
        }
    }

    func cycleFlashMode() {
        sessionQueue.async { [weak self] in
            guard let self, self.currentDevice != nil else { return }
            let supported = self.photoOutput.supportedFlashModes
            let candidates: [AVCaptureDevice.FlashMode] = [.off, .on, .auto]
            let available = candidates.filter { supported.contains($0) }
            guard let currentIndex = available.firstIndex(of: self.flashMode) else {
                self.publish(\.flashMode, .off)
                return
            }

            self.publish(\.flashMode, available[(currentIndex + 1) % available.count])
        }
    }

    /// Updates the wide camera's actual hardware zoom. Bayer RAW capture later
    /// temporarily returns the device to 1× for its separate RAW request.
    func setZoom(_ zoom: CGFloat) {
        guard !isRawCaptureInProgress else { return }
        let requestedZoom = min(max(zoom, 1), 4)

        zoomFactor = requestedZoom

        sessionQueue.async { [weak self] in
            guard let self,
                  self.currentDevice?.deviceType == .builtInWideAngleCamera,
                  self.activeCapture == nil else {
                return
            }
            if self.configuredCaptureMode == .slow {
                self.setHardwareZoom(requestedZoom)
            }
        }
    }

    @objc func updateOrientation() {
        sessionQueue.async { [weak self] in
            self?.applyCurrentDeviceOrientation()
        }
    }

    // MARK: - RAW capture

    func capture() {
        sessionQueue.async { [weak self] in
            self?.captureOnSessionQueue()
        }
    }

    private func captureOnSessionQueue() {
        guard activeCapture == nil else { return }
        guard let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first else {
            publishError(CameraError.rawUnavailable)
            return
        }

        let orientation = UIDevice.current.orientation
        applyCurrentDeviceOrientation(orientation)

        let isWide = currentDevice?.deviceType == .builtInWideAngleCamera
        let capture = Capture(
            mode: configuredCaptureMode,
            zoom: isWide ? zoomFactor : 1,
            reviewRotation: displayRotationDegrees(for: orientation)
        )
        activeCapture = capture

        if capture.mode == .fast, isWide {
            setHardwareZoom(1)
        }

        let shutterLensPosition = capture.mode == .slow && isWide && capture.zoom > 1
            ? captureCurrentLensPositionUsingKVO()
            : nil

        // Hide the preview before returning the wide camera to its native 1× framing.
        DispatchQueue.main.sync {
            self.isCaptureBlackout = capture.mode == .slow
            self.isRawCaptureInProgress = true
        }

        switch capture.mode {
        case .fast:
            submitRAWRequest(rawFormat: rawFormat, capture: capture)
        case .slow:
            captureSlowRAW(rawFormat: rawFormat, capture: capture, lockedLensPosition: shutterLensPosition)
        }
    }

    /// Takes a KVO `.initial` snapshot of the wide camera's current
    /// `lensPosition`. `.initial` causes the observer to receive the value
    /// immediately when it is registered, rather than waiting for autofocus
    /// to move. This is intentionally called before the RAW capture path
    /// changes the hardware zoom.
    private func captureCurrentLensPositionUsingKVO() -> Float? {
        guard let device = currentDevice,
              device.deviceType == .builtInWideAngleCamera else {
            return nil
        }

        var position: Float?
        let observation = device.observe(
            \.lensPosition,
            options: [.initial, .new]
        ) { _, change in
            position = change.newValue ?? device.lensPosition
        }

        // `.initial` delivers synchronously, so the position above has been
        // populated before the observer is invalidated.
        observation.invalidate()
        return position
    }

    private func captureSlowRAW(
        rawFormat: OSType,
        capture: Capture,
        lockedLensPosition: Float?
    ) {
        let waitForFocusAndCapture: () -> Void = { [weak self] in
            self?.waitForFocusAndExposureToSettle { [weak self] in
                guard let self else { return }

                if let lockedLensPosition, let device = self.currentDevice {
                    self.lockFocusForRAW(at: lockedLensPosition, on: device)
                }
                self.submitRAWRequest(rawFormat: rawFormat, capture: capture)
            }
        }

        guard currentDevice?.deviceType == .builtInWideAngleCamera else {
            waitForFocusAndCapture()
            return
        }

        setHardwareZoom(1)

        // A new input can deliver a burst of transitional frames before it is ready.
        let recentlySwitched = CACurrentMediaTime() - lastDeviceSwitchTime < recentSwitchWindow
        waitForZoomSettle(
            requiredFrames: recentlySwitched ? 6 : 3,
            minimumDuration: recentlySwitched ? 0.15 : 0,
            execute: waitForFocusAndCapture
        )
    }

    /// Locks the wide camera at the lens position sampled at shutter time.
    /// This is performed only after the zoom-reset/settle sequence has
    /// completed, so the DNG itself is captured with manual focus at that
    /// position.
    private func lockFocusForRAW(
        at lensPosition: Float,
        on device: AVCaptureDevice
    ) {
        guard device.isFocusModeSupported(.locked) else {
            return
        }

        let clampedPosition = min(max(lensPosition, 0), 1)

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            device.setFocusModeLocked(
                lensPosition: clampedPosition,
                completionHandler: nil
            )
        } catch {
            publishError(error)
        }
    }

    private func restoreAutomaticFocus(on device: AVCaptureDevice?) {
        guard let device,
              device.isFocusModeSupported(.continuousAutoFocus) else {
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.focusMode = .continuousAutoFocus
        } catch {
            publishError(error)
        }
    }

    /// Bayer RAW uses speed prioritization, so wait for focus and exposure before submitting.
    private func waitForFocusAndExposureToSettle(execute completion: @escaping () -> Void) {
        waitForFocusAndExposureToSettle(
            deadline: CACurrentMediaTime() + focusExposureSettleTimeout,
            execute: completion
        )
    }

    private func waitForFocusAndExposureToSettle(
        deadline: CFTimeInterval,
        execute completion: @escaping () -> Void
    ) {
        guard let device = currentDevice,
              (device.isAdjustingFocus || device.isAdjustingExposure),
              CACurrentMediaTime() < deadline else {
            completion()
            return
        }

        sessionQueue.asyncAfter(deadline: .now() + focusExposureSettlePollInterval) { [weak self] in
            self?.waitForFocusAndExposureToSettle(deadline: deadline, execute: completion)
        }
    }

    private func waitForZoomSettle(
        requiredFrames: Int,
        minimumDuration: TimeInterval,
        execute completion: @escaping () -> Void
    ) {
        let wait = ZoomSettle(
            startedAt: CACurrentMediaTime(),
            requiredFrames: requiredFrames,
            minimumDuration: minimumDuration,
            completion: completion
        )
        zoomSettle = wait

        let waitID = wait.id
        sessionQueue.asyncAfter(deadline: .now() + zoomSettleTimeout) { [weak self] in
            guard let self, self.zoomSettle?.id == waitID else { return }
            self.completeZoomSettle()
        }
    }

    private func completeZoomSettle() {
        let completion = zoomSettle?.completion
        zoomSettle = nil
        completion?()
    }

    private func submitRAWRequest(rawFormat: OSType, capture: Capture) {
        let rawSettings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        capISOForCaptureIfNeeded(on: currentDevice)
        rawSettings.flashMode = supportedFlashMode(for: flashMode)
        // Bayer RAW requires speed prioritization even on outputs configured for quality.
        rawSettings.photoQualityPrioritization = .speed

        let delegate = PhotoDelegate { [weak self] result in
            guard let self else { return }

            switch result {
            case .success(let dngData):
                DispatchQueue.global(qos: .userInitiated).async {
                    self.exportCapture(dngData, capture: capture)
                }
            case .failure(let error):
                self.sessionQueue.async {
                    self.finishCapture(.failure(error))
                }
            }
        }

        photoDelegate = delegate
        photoOutput.capturePhoto(with: rawSettings, delegate: delegate)
    }

    private func exportCapture(_ dngData: Data, capture: Capture) {
        do {
            let jpegData = try PhotoExport.develop(dngData, zoomFactor: capture.zoom)
            sessionQueue.async {
                self.finishCapture(.success(jpegData))
            }
            PhotoExport.save(
                jpegData: jpegData,
                dngData: capture.mode == .slow ? dngData : nil
            ) { [weak self] error in
                guard let self, let error else { return }
                Task { @MainActor in
                    self.lastError = error.localizedDescription
                }
            }
        } catch {
            sessionQueue.async {
                self.finishCapture(.failure(error))
            }
        }
    }

    private func finishCapture(_ result: Result<Data, Error>) {
        guard let capture = activeCapture else { return }

        if capture.mode == .slow, currentDevice?.deviceType == .builtInWideAngleCamera {
            setHardwareZoom(zoomFactor)
        }
        restoreAutomaticFocus(on: currentDevice)
        restoreAutomaticExposure(on: currentDevice)
        activeCapture = nil

        DispatchQueue.main.async {
            switch result {
            case .success(let jpegData):
                self.showCaptureReview(jpegData: jpegData, rotation: capture.reviewRotation)
            case .failure(let error):
                self.captureReview = nil
                self.lastError = error.localizedDescription
            }

            self.isCaptureBlackout = false
            self.isRawCaptureInProgress = false
        }
    }

    private func showCaptureReview(jpegData: Data, rotation: Double) {
        let review = CaptureReview(jpegData: jpegData, rotation: rotation)
        captureReview = review
        let reviewID = review.id

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.captureReview?.id == reviewID else { return }
            self.captureReview = nil
        }
    }

    /// The camera's continuous-auto-exposure API does not offer an ISO limit.
    /// At capture time, preserve auto exposure below ISO 500; if the current
    /// auto result exceeds the limit, use that exposure duration with ISO 500.
    private func capISOForCaptureIfNeeded(on device: AVCaptureDevice?) {
        guard let device,
              device.iso > maximumAutomaticISO,
              device.isExposureModeSupported(.custom) else {
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.setExposureModeCustom(
                duration: device.exposureDuration,
                iso: maximumAutomaticISO,
                completionHandler: nil
            )
        } catch {
            publishError(error)
        }
    }

    // MARK: - AVFoundation configuration

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo

        defer {
            session.commitConfiguration()
        }

        guard let device = makeDevice(for: selectedLens) else {
            publishErrorMessage("No supported rear camera is available.")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)

            guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
                publishErrorMessage("Unable to configure the camera.")
                return
            }

            session.addInput(input)
            session.addOutput(photoOutput)
            // This app captures Bayer RAW only, whose per-photo priority is
            // required to be `.speed`; preparing the output for `.quality`
            // therefore provides no benefit.
            photoOutput.maxPhotoQualityPrioritization = .speed

            // Added once for the lifetime of the session (not per-capture,
            // and not per-lens) purely to observe real frame delivery. We
            // never read its pixel buffers, so drop late frames instead of
            // queuing them.
            zoomSettleOutput.setSampleBufferDelegate(self, queue: sessionQueue)
            zoomSettleOutput.alwaysDiscardsLateVideoFrames = true
            if session.canAddOutput(zoomSettleOutput) {
                session.addOutput(zoomSettleOutput)
            }

            currentDevice = device
            lastDeviceSwitchTime = CACurrentMediaTime()

            configureDevice(device)

            let dngAvailable = photoOutput.availableRawPhotoFileTypes.contains(.dng)
            let minBias = device.minExposureTargetBias
            let maxBias = device.maxExposureTargetBias
            let flashAvailable = !photoOutput.supportedFlashModes.isEmpty
            DispatchQueue.main.async {
                self.minExposureBias = minBias
                self.maxExposureBias = maxBias
                self.isFlashAvailable = flashAvailable
                self.isReady = dngAvailable
            }
        } catch {
            publishError(error)
        }
    }

    private func switchLens(to lens: Lens) -> Bool {
        guard let newDevice = makeDevice(for: lens) else {
            publishErrorMessage("\(lens.rawValue) is not available.")
            return false
        }

        guard let oldInput = session.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).first else {
            publishErrorMessage("Camera input is unavailable.")
            return false
        }

        do {
            let newInput = try AVCaptureDeviceInput(device: newDevice)
            session.beginConfiguration()
            session.removeInput(oldInput)

            guard session.canAddInput(newInput) else {
                if session.canAddInput(oldInput) {
                    session.addInput(oldInput)
                }
                session.commitConfiguration()
                publishErrorMessage("\(lens.rawValue) cannot be selected.")
                return false
            }

            session.addInput(newInput)
            // Apply the remembered wide zoom before the first frame after a handoff.
            configureDevice(newDevice)
            session.commitConfiguration()

            currentDevice = newDevice
            lastDeviceSwitchTime = CACurrentMediaTime()
            let minBias = newDevice.minExposureTargetBias
            let maxBias = newDevice.maxExposureTargetBias
            let flashAvailable = !photoOutput.supportedFlashModes.isEmpty

            DispatchQueue.main.async {
                self.selectedLens = lens
                self.minExposureBias = minBias
                self.maxExposureBias = maxBias
                self.isFlashAvailable = flashAvailable
            }
            return true
        } catch {
            publishError(error)
            return false
        }
    }

    private func displayRotationDegrees(for orientation: UIDeviceOrientation) -> Double {
        switch orientation {
        case .portrait:
            return 0
        case .portraitUpsideDown:
            return 180
        case .landscapeLeft:
            return 90
        case .landscapeRight:
            return -90
        default:
            return 0
        }
    }

    /// Photo rotation follows the physical phone while the interface stays portrait.
    private func applyCurrentDeviceOrientation(_ orientation: UIDeviceOrientation = UIDevice.current.orientation) {
        switch orientation {
        case .portrait: photoRotation = 90
        case .portraitUpsideDown: photoRotation = 270
        case .landscapeLeft: photoRotation = 0
        case .landscapeRight: photoRotation = 180
        default: break // Keep the last usable orientation when the phone is flat.
        }

        if let connection = photoOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(photoRotation) {
            connection.videoRotationAngle = photoRotation
        }
    }

    private func makeDevice(for lens: Lens) -> AVCaptureDevice? {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInUltraWideCamera,
                .builtInWideAngleCamera,
                .builtInTelephotoCamera
            ],
            mediaType: .video,
            position: .back
        )

        return discoverySession.devices.first {
            $0.deviceType == lens.deviceType
        }
    }

    private func configureDevice(_ device: AVCaptureDevice) {
        let globalExposure = exposureBias
        let globalWhiteBalance = whiteBalance

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            // A newly selected wide lens should resume the user's actual zoom.
            // The RAW capture path temporarily overrides this to 1×.
            if device.deviceType == .builtInWideAngleCamera {
                device.videoZoomFactor = min(
                    max(configuredCaptureMode == .slow ? zoomFactor : 1, 1),
                    min(device.activeFormat.videoMaxZoomFactor, 4)
                )
            } else {
                device.videoZoomFactor = 1
            }

            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
                device.setExposureTargetBias(
                    captureExposureBias(for: globalExposure, device: device),
                    completionHandler: nil
                )
            }

            applyWhiteBalance(globalWhiteBalance, to: device)

            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }

        } catch {
            publishError(error)
        }
    }

    @discardableResult
    private func applyWhiteBalance(_ mode: WhiteBalance, to device: AVCaptureDevice) -> Bool {
        switch mode {
        case .auto:
            guard device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return false }
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        case .cloudy:
            setCustomWhiteBalance(temperature: 6900, tint: 10, on: device)
        case .daylight:
            setCustomWhiteBalance(temperature: 5500, tint: 10, on: device)
        case .shade:
            setCustomWhiteBalance(temperature: 7500, tint: 10, on: device)
        case .tungsten:
            setCustomWhiteBalance(temperature: 2850, tint: 0, on: device)
        case .fluorescent:
            setCustomWhiteBalance(temperature: 3800, tint: 21, on: device)
        case .flash:
            setCustomWhiteBalance(temperature: 5500, tint: 0, on: device)
        }
        return true
    }

    private func setCustomWhiteBalance(
        temperature: Float,
        tint: Float,
        on device: AVCaptureDevice
    ) {
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            return
        }

        let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
            temperature: temperature,
            tint: tint
        )
        let gains = device.deviceWhiteBalanceGains(for: values)
        let clamped = clamped(gains, for: device)

        device.setWhiteBalanceModeLocked(
            with: clamped,
            completionHandler: nil
        )
    }

    private func clamped(
        _ gains: AVCaptureDevice.WhiteBalanceGains,
        for device: AVCaptureDevice
    ) -> AVCaptureDevice.WhiteBalanceGains {
        let maxGain = device.maxWhiteBalanceGain
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(gains.redGain, 1), maxGain),
            greenGain: min(max(gains.greenGain, 1), maxGain),
            blueGain: min(max(gains.blueGain, 1), maxGain)
        )
    }

    private func setHardwareZoom(_ zoom: CGFloat) {
        guard let device = currentDevice,
              device.deviceType == .builtInWideAngleCamera else {
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.videoZoomFactor = min(
                max(zoom, 1),
                min(device.activeFormat.videoMaxZoomFactor, 4)
            )
        } catch {
            publishError(error)
        }
    }

    private func applyCaptureMode(_ mode: CaptureMode) {
        guard let device = currentDevice else { return }

        configuredCaptureMode = mode

        if device.deviceType == .builtInWideAngleCamera {
            setHardwareZoom(mode == .slow ? zoomFactor : 1)
        }

        publish(\.captureMode, mode)
    }

    private func restoreAutomaticExposure(on device: AVCaptureDevice?) {
        guard let device,
              device.isExposureModeSupported(.continuousAutoExposure) else {
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.exposureMode = .continuousAutoExposure
            device.setExposureTargetBias(
                captureExposureBias(for: exposureBias, device: device),
                completionHandler: nil
            )
        } catch {
            publishError(error)
        }
    }

    private func captureExposureBias(
        for displayedBias: Float,
        device: AVCaptureDevice
    ) -> Float {
        let captureBias = displayedBias - captureBiasOffset(for: device)
        return min(
            max(captureBias, device.minExposureTargetBias),
            device.maxExposureTargetBias
        )
    }

    /// Use the selected zoom because slow RAW capture temporarily resets the hardware zoom to 1×.
    private func captureBiasOffset(for device: AVCaptureDevice) -> Float {
        switch device.deviceType {
        case .builtInUltraWideCamera:
            return 0.5
        case .builtInTelephotoCamera:
            return 0.7
        case .builtInWideAngleCamera:
            return zoomFactor > 2 ? 0.9 : 0.5
        default:
            return 0.0
        }
    }

    private func supportedFlashMode(
        for requestedMode: AVCaptureDevice.FlashMode
    ) -> AVCaptureDevice.FlashMode {
        photoOutput.supportedFlashModes.contains(requestedMode) ? requestedMode : .off
    }

    private func publish<Value>(_ property: ReferenceWritableKeyPath<CameraManager, Value>, _ value: Value) {
        DispatchQueue.main.async {
            self[keyPath: property] = value
        }
    }

    private func publishError(_ error: Error) {
        publishErrorMessage(error.localizedDescription)
    }

    private func publishErrorMessage(_ message: String) {
        publish(\.lastError, message)
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    // The delegate runs on sessionQueue, where all zoom-settle state is updated.
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let wait = zoomSettle else { return }

        let frameCount = wait.frameCount + 1
        if frameCount >= wait.requiredFrames,
           CACurrentMediaTime() - wait.startedAt >= wait.minimumDuration {
            completeZoomSettle()
        } else {
            zoomSettle?.frameCount = frameCount
        }
    }
}

private enum CameraError: LocalizedError {
    case rawUnavailable
    case missingPhotoData

    var errorDescription: String? {
        switch self {
        case .rawUnavailable:
            return "RAW capture is not available on this camera."
        case .missingPhotoData:
            return "The camera did not return photo data."
        }
    }
}

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Result<Data, Error>) -> Void

    init(completion: @escaping (Result<Data, Error>) -> Void) {
        self.completion = completion
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            completion(.failure(error))
            return
        }

        guard let data = photo.fileDataRepresentation() else {
            completion(.failure(CameraError.missingPhotoData))
            return
        }

        completion(.success(data))
    }
}
