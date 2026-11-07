import Foundation
import Photos
import Combine
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import QuartzCore

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()

    @Published private(set) var isRunning = false
    @Published private(set) var isReady = false
    @Published var selectedLens: Lens = .one
    @Published var whiteBalance: WhiteBalance = .auto
    @Published var exposureBias: Float = 0
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var isRawCaptureInProgress = false
    @Published private(set) var isCaptureBlackout = false
    @Published private(set) var processedCaptureJPEGData: Data?
    /// Rotation of the captured review image, snapshotted at shutter time.
    /// This affects only the review overlay; the app interface remains portrait.
    @Published private(set) var processedCaptureDisplayRotation: Double = 0
    @Published private(set) var flashMode: AVCaptureDevice.FlashMode = .off
    @Published private(set) var isFlashAvailable = false
    @Published private(set) var isTelephotoHandoffInProgress = false
    @Published private(set) var isDirectTelephotoSwitchInProgress = false
    @Published private(set) var isWideReturnHandoffInProgress = false
    @Published private(set) var isUltrawideSwitchInProgress = false
    @Published private(set) var selectedZoomControl: CGFloat = 1
    @Published var lastError: String?
    @Published private(set) var minExposureBias: Float = -2
    @Published private(set) var maxExposureBias: Float = 2
    @Published private(set) var captureMode: CaptureMode = .slow

    /// Ultrawide has no digital zoom control. Telephoto accepts only a
    /// zoom-out gesture so it can hand back to wide at 4×.
    var isZoomDialEnabled: Bool {
        !isRawCaptureInProgress
            && !isTelephotoHandoffInProgress
            && !isDirectTelephotoSwitchInProgress
            && !isWideReturnHandoffInProgress
            && !isUltrawideSwitchInProgress
    }
    var canIncreaseZoomWithDial: Bool {
        (selectedLens == .one || selectedLens == .half)
            && !isUltrawideSwitchInProgress
            && !isDirectTelephotoSwitchInProgress
    }

    /// Effective 35mm-equivalent focal length shown by the zoom dial.
    /// The wide-camera values are calibrated to the requested displayed
    /// focal lengths rather than simply multiplying 24 mm by zoom.
    var effectiveFocalLengthMM: Int {
        switch selectedLens {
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

    var isLensSwitchInProgress: Bool {
        isTelephotoHandoffInProgress
            || isDirectTelephotoSwitchInProgress
            || isWideReturnHandoffInProgress
    }

    var displayedZoomFactor: CGFloat {
        zoomFactor
    }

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
    }

    enum WhiteBalance: String, CaseIterable, Identifiable {
        case auto = "AUTO"
        case cloudy = "CLOUDY"
        case daylight = "DAYLIGHT"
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

    private let sessionQueue = DispatchQueue(label: "DNGCamera.session")
    private var currentDevice: AVCaptureDevice?
    private var photoDelegate: PhotoDelegate?
    private var isCapturing = false
    /// Session-queue source of truth. `captureMode` is the UI mirror and is
    /// published on the main actor after the device has been configured.
    private var configuredCaptureMode: CaptureMode = .slow
    private var activeCaptureMode: CaptureMode?

    /// Last reliable physical device orientation. Face-up/face-down/unknown
    /// orientations do not change this value. The UI can remain portrait while
    /// the captured photo still follows how the phone is being held.
    private var currentCaptureOrientation: AVCaptureVideoOrientation = .portrait

    /// For a zoomed wide-camera RAW capture, the autofocus lens position is
    /// sampled at the instant the shutter request reaches the session queue.
    /// That value is then used to lock the wide camera's focus after the
    /// hardware zoom has returned to 1×, so the RAW frame is captured at the
    /// same focus distance the user was seeing at the zoomed framing.
    private var lockedCaptureLensPosition: Float?
    /// AVFoundation has no continuous-auto-exposure ISO ceiling API. This is
    /// the highest ISO requested when a format itself allows such a limit.
    /// Normal operation remains continuous auto exposure.
    private let maximumAutomaticISO: Float = 500

    /// A persistent, otherwise-unused video output whose only job is to give
    /// us real frame timestamps. `AVCaptureDevice.videoZoomFactor` reflects
    /// the value you *requested* the instant you set it — not when the
    /// sensor/ISP has actually delivered a frame at that crop. Waiting on a
    /// fixed delay before requesting a RAW photo is a guess; counting actual
    /// delivered frames after the zoom reset is not. All access to the
    /// settle-tracking state below happens on `sessionQueue`, since that is
    /// also the sample buffer delegate's callback queue.
    private let zoomSettleOutput = AVCaptureVideoDataOutput()
    private var isWaitingForZoomSettle = false
    private var zoomSettleFrameCount = 0
    private var zoomSettleStartTime: CFTimeInterval = 0
    private var zoomSettleRequiredFrames = 0
    private var zoomSettleMinimumDuration: TimeInterval = 0
    private var zoomSettleCompletion: (() -> Void)?
    /// Frames needed after requesting 1× before we trust the sensor has
    /// actually settled there, when the wide device has already been
    /// streaming for a while (a simple digital-zoom change on a live
    /// pipeline). A couple of frames of margin is cheap since the preview
    /// is already blacked out during this window.
    private let baseZoomSettleFrames = 3
    /// A brand-new `AVCaptureDeviceInput` (e.g. the wide-return handoff from
    /// telephoto) can, right after `commitConfiguration()`, deliver a small
    /// burst of buffered/transitional frames almost immediately — which can
    /// satisfy a plain frame count before real settling time has actually
    /// elapsed. Require more frames, and a real elapsed-time floor, for a
    /// short window after any input swap.
    private let recentSwitchZoomSettleFrames = 6
    private let baseZoomSettleMinimumDuration: TimeInterval = 0
    private let recentSwitchZoomSettleMinimumDuration: TimeInterval = 0.15
    private let recentSwitchWindow: TimeInterval = 1.0
    private var lastDeviceSwitchTime: CFTimeInterval = -.infinity
    /// Upper bound in case frames stop arriving entirely (e.g. the app was
    /// backgrounded mid-capture). Ensures capture can never hang forever.
    private let zoomSettleTimeout: TimeInterval = 0.5
    /// How long a user-initiated shutter press will wait for autofocus/
    /// autoexposure to stop actively adjusting before capturing anyway.
    /// Chosen to comfortably cover a normal AF sweep without making a
    /// deliberately-timed shot (sports, low light) feel unresponsive.
    private let focusExposureSettleTimeout: TimeInterval = 1.0
    private let focusExposureSettlePollInterval: TimeInterval = 0.03

    override init() {
        super.init()

        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(deviceOrientationDidChange),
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

    func start() {
        sessionQueue.async { [weak self] in
            guard let self, !self.session.isRunning else { return }
            self.session.startRunning()
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    func setLens(_ lens: Lens) {
        guard lens != selectedLens, !isRawCaptureInProgress else { return }
        sessionQueue.async { [weak self] in
            self?.switchLens(to: lens)
        }
    }

    /// Slow mode preserves the original physical-wide-zoom workflow. Fast
    /// mode deliberately keeps the wide camera at its native 1× stream; its
    /// zoom is represented only by the composition guide and DNG crop.
    func setCaptureMode(_ mode: CaptureMode) {
        guard mode != captureMode, !isRawCaptureInProgress else { return }

        sessionQueue.async { [weak self] in
            guard let self, !self.isCapturing else { return }
            self.applyCaptureMode(mode)
        }
    }

    /// Selects a digital zoom on the wide camera.
    func selectWideZoom(_ zoom: CGFloat) {
        guard !isRawCaptureInProgress else { return }
        setZoom(zoom)
        setLens(.one)
    }

    /// Handles taps on the separate lens/preset control row. Its selection is
    /// intentionally independent of the zoom dial, which retains its own
    /// value while the nib is turned.
    func selectZoomControl(_ zoom: CGFloat) {
        guard !isRawCaptureInProgress else { return }
        setSelectedZoomControl(zoom)

        switch zoom {
        case ..<1:
            setTelephotoHandoffInProgress(false)
            setDirectTelephotoSwitchInProgress(false)
            setLens(.half)

        case 4...:
            // A direct 4× control tap is a normal lens switch, not the
            // seamless wide-to-telephoto handoff used by the nib.
            setZoom(4)
            setTelephotoHandoffInProgress(false)
            setDirectTelephotoSwitchInProgress(true)
            setLens(.four)

        default:
            setZoom(zoom)
            setTelephotoHandoffInProgress(false)
            setDirectTelephotoSwitchInProgress(false)
            setLens(.one)
        }
    }

    /// Called by the zoom dial when the user pushes inward from the
    /// ultrawide lens. The first inward movement switches to the native
    /// 1× wide camera without applying any zoom.
    func switchToWideFromUltrawideDial() {
        guard selectedLens == .half,
              !isRawCaptureInProgress,
              !isUltrawideSwitchInProgress else {
            return
        }

        setUltrawideSwitchInProgress(true)
        setSelectedZoomControl(1)
        setZoom(1)
        setLens(.one)
    }

    func selectTelephotoForMaximumZoom() {
        setDirectTelephotoSwitchInProgress(false)
        setTelephotoHandoffInProgress(true)
        setSelectedZoomControl(4)

        // 4× is now supplied by the physical telephoto lens. Keep the dial's
        // displayed value at 4×. Preview and conversion stop applying the
        // wide camera's digital crop once the physical lens is active.
        setZoom(4)
        setLens(.four)
    }

    func returnToWideLensAtMaximumZoom() {
        guard selectedLens == .four, !isWideReturnHandoffInProgress else { return }

        // Resume digital zoom on the wide camera at the handoff point. The
        // next backward dial tick then continues below 4×.
        setWideReturnHandoffInProgress(true)
        setSelectedZoomControl(1)
        setZoom(4)
        setLens(.one)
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

                switch mode {
                case .auto:
                    guard device.isWhiteBalanceModeSupported(
                        .continuousAutoWhiteBalance
                    ) else {
                        return
                    }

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

                // This is now GLOBAL, not per-lens.
                DispatchQueue.main.async {
                    self.whiteBalance = mode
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

                // This is now GLOBAL, not per-lens.
                DispatchQueue.main.async {
                    self.exposureBias = clamped
                }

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
            guard let currentIndex = available.firstIndex(of: self.flashMode),
                  !available.isEmpty else {
                self.setFlashMode(.off)
                return
            }

            self.setFlashMode(available[(currentIndex + 1) % available.count])
        }
    }

    /// Updates the wide camera's actual hardware zoom. Bayer RAW capture later
    /// temporarily returns the device to 1× for its separate RAW request.
    func setZoom(_ zoom: CGFloat) {
        guard !isRawCaptureInProgress else { return }
        let requestedZoom = min(max(zoom, 1), 4)

        let update = {
            self.zoomFactor = requestedZoom
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }

        sessionQueue.async { [weak self] in
            guard let self,
                  self.currentDevice?.deviceType == .builtInWideAngleCamera,
                  !self.isRawCaptureInProgress else {
                return
            }
            if self.configuredCaptureMode == .slow {
                self.setHardwareZoom(requestedZoom)
            }
        }
    }

    /// Updates the photo connection from the phone's physical orientation.
    /// This intentionally does not use the window/interface orientation because
    /// the camera UI is locked to portrait.
    func updateOrientation() {
        sessionQueue.async { [weak self] in
            self?.applyCurrentDeviceOrientation()
        }
    }

    @objc private func deviceOrientationDidChange() {
        sessionQueue.async { [weak self] in
            self?.applyCurrentDeviceOrientation()
        }
    }
    func capture() {
        sessionQueue.async { [weak self] in
            self?.captureOnSessionQueue()
        }
    }

    private func captureOnSessionQueue() {
        guard !isCapturing else { return }
        guard !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty else {
            publishErrorMessage("RAW capture is not available on this camera.")
            return
        }

        isCapturing = true
        activeCaptureMode = configuredCaptureMode
        applyCurrentDeviceOrientation()
        setProcessedCaptureDisplayRotation(
            displayRotationDegrees(for: UIDevice.current.orientation)
        )

        let zoomAtCapture = selectedLens == .one ? zoomFactor : 1

        if configuredCaptureMode == .fast {
            captureFastRAW(atZoom: zoomAtCapture)
            return
        }

        // Only zoomed captures from the wide camera use the focus-lock
        // handoff. At 1× (and on the other physical lenses), normal autofocus
        // behavior is left untouched.
        let shouldLockLensPosition =
            currentDevice?.deviceType == .builtInWideAngleCamera
            && zoomAtCapture > 1
            && zoomAtCapture <= 4

        let shutterLensPosition = shouldLockLensPosition
            ? captureCurrentLensPositionUsingKVO()
            : nil

        // Slow mode: hide the preview
        // before returning the wide sensor to 1×, then capture one unzoomed
        // DNG and derive the JPEG from that RAW image.
        setCaptureBlackout(true)
        captureRAW(
            atZoom: zoomAtCapture,
            lockedLensPosition: shutterLensPosition
        )
    }

    /// Fast mode is intentionally isolated from `captureRAW`. The preview
    /// has remained at native 1× wide hardware zoom for the entire mode, so
    /// there is no physical reset, blackout, focus handoff, or settle wait.
    private func captureFastRAW(atZoom zoomAtCapture: CGFloat) {
        guard let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first else {
            finishCapture(with: CameraError.rawUnavailable)
            return
        }

        if currentDevice?.deviceType == .builtInWideAngleCamera {
            // This should already be 1× from mode selection. Retaining this
            // assignment makes the invariant explicit without entering slow
            // mode's frame-settle path.
            setHardwareZoom(1)
        }

        setRawCaptureInProgress(true)
        submitRAWRequest(rawFormat: rawFormat, zoomAtCapture: zoomAtCapture)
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

    private func captureRAW(
        atZoom zoomAtCapture: CGFloat,
        lockedLensPosition: Float?
    ) {
        guard let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first else {
            finishCapture(with: CameraError.rawUnavailable)
            return
        }

        // The preview is black while the wide device resets. A RAW DNG must
        // never be requested with its hardware video zoom applied.
        setRawCaptureInProgress(true)

        let submitRequest: () -> Void = { [weak self] in
            guard let self else { return }

            if let lockedLensPosition,
               let device = self.currentDevice,
               device.deviceType == .builtInWideAngleCamera {
                self.lockFocusForRAW(at: lockedLensPosition, on: device)
            }

            self.submitRAWRequest(
                rawFormat: rawFormat,
                zoomAtCapture: zoomAtCapture
            )
        }

        // Bayer RAW is forced to `.speed` prioritization below, which — unlike
        // `.balanced`/`.quality` — tells AVFoundation to capture whatever
        // frame is available right now rather than waiting for focus/exposure
        // to settle first. If autofocus is actively hunting when that happens,
        // the frame landing in the buffer can be paired with lens-position-
        // dependent calibration data (e.g. shading correction) for a
        // different lens position than the one actually captured, which is
        // what produces a garbled DNG rather than merely a soft one. Higher
        // digital zoom crops to less contrast for AF to lock onto, so hunting
        // — and this failure mode — is far more common there. Wait it out.
        let captureRAWRequest: () -> Void = { [weak self] in
            guard let self else { return }
            self.waitForFocusAndExposureToSettle(execute: submitRequest)
        }

        guard currentDevice?.deviceType == .builtInWideAngleCamera else {
            captureRAWRequest()
            return
        }

        setHardwareZoom(1)

        // `videoZoomFactor` reflects the value we just requested the instant
        // we set it — it does not tell us when the sensor/ISP has actually
        // delivered a frame at that crop. Requesting the RAW photo before
        // that happens is what produces a torn/zoomed DNG. Wait for real,
        // confirmed frames instead of guessing a delay. If the wide device
        // was only just (re)started — e.g. the wide-return handoff from
        // telephoto — demand more margin, since a fresh input can burst a
        // few transitional frames right after reconnecting.
        let recentlySwitched = (CACurrentMediaTime() - lastDeviceSwitchTime) < recentSwitchWindow
        waitForZoomSettle(
            requiredFrames: recentlySwitched ? recentSwitchZoomSettleFrames : baseZoomSettleFrames,
            minimumDuration: recentlySwitched ? recentSwitchZoomSettleMinimumDuration : baseZoomSettleMinimumDuration,
            execute: captureRAWRequest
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
            lockedCaptureLensPosition = clampedPosition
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

        lockedCaptureLensPosition = nil
    }

    /// Polls (rather than using KVO, to stay consistent with this file's
    /// existing session-queue recursion style) until the current device
    /// reports it is no longer actively driving focus or exposure, or until
    /// `focusExposureSettleTimeout` elapses — whichever comes first. The
    /// timeout exists so a scene AF can never lock onto (blank wall, very low
    /// light, moving subject) doesn't block a user-initiated shutter press
    /// forever.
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

    /// Waits until both `requiredFrames` frames have actually been delivered
    /// since this call, and at least `minimumDuration` of real time has
    /// elapsed, then runs `completion` on `sessionQueue`. The duration floor
    /// exists because a just-reconnected device input can deliver a burst of
    /// buffered/transitional frames almost instantly, which would otherwise
    /// satisfy a frame count before real settling time has passed. Falls
    /// back to a timeout so a stalled session (e.g. backgrounding mid-
    /// capture) can never hang the capture indefinitely.
    private func waitForZoomSettle(
        requiredFrames: Int,
        minimumDuration: TimeInterval,
        execute completion: @escaping () -> Void
    ) {
        zoomSettleFrameCount = 0
        zoomSettleStartTime = CACurrentMediaTime()
        zoomSettleRequiredFrames = requiredFrames
        zoomSettleMinimumDuration = minimumDuration
        zoomSettleCompletion = completion
        isWaitingForZoomSettle = true

        sessionQueue.asyncAfter(deadline: .now() + zoomSettleTimeout) { [weak self] in
            self?.completeZoomSettleIfNeeded()
        }
    }

    /// Runs the pending completion at most once, whether triggered by the
    /// frame-count delegate callback or by the timeout fallback.
    private func completeZoomSettleIfNeeded() {
        guard isWaitingForZoomSettle else { return }
        isWaitingForZoomSettle = false
        let completion = zoomSettleCompletion
        zoomSettleCompletion = nil
        completion?()
    }

    private func submitRAWRequest(
        rawFormat: OSType,
        zoomAtCapture: CGFloat
    ) {
        guard isCapturing else { return }

        let rawSettings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        capISOForCaptureIfNeeded(on: currentDevice)
        rawSettings.flashMode = supportedFlashMode(for: flashMode)
        // Bayer RAW has a stricter AVFoundation rule than processed photos:
        // it must always use `.speed`, even when the output permits `.quality`.
        rawSettings.photoQualityPrioritization = .speed

        let delegate = PhotoDelegate { [weak self] result in
            guard let self else { return }
            self.sessionQueue.async {
                switch result {
                case .success(let dngData):
                    self.isCapturing = false
                    let mode = self.activeCaptureMode ?? .slow
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.saveDNG(
                            dngData,
                            zoomFactor: zoomAtCapture,
                            captureMode: mode
                        )
                    }
                case .failure(let error):
                    self.finishCapture(with: error)
                }
            }
        }

        photoDelegate = delegate
        photoOutput.capturePhoto(with: rawSettings, delegate: delegate)
    }

    private func finishCapture(with error: Error) {
        isCapturing = false
        if activeCaptureMode == .slow, selectedLens == .one {
            setHardwareZoom(zoomFactor)
        }
        activeCaptureMode = nil
        setRawCaptureInProgress(false)
        restoreAutomaticFocus(on: currentDevice)
        restoreAutomaticExposure(on: currentDevice)
        setCaptureBlackout(false)
        setProcessedCaptureJPEGData(nil)
        setProcessedCaptureDisplayRotation(0)
        publishError(error)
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

    private func completeCapture(
        withProcessedJPEG jpegData: Data,
        captureMode: CaptureMode
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if captureMode == .slow, self.selectedLens == .one {
                self.setHardwareZoom(self.zoomFactor)
            }
            self.activeCaptureMode = nil
            self.setRawCaptureInProgress(false)
            self.restoreAutomaticFocus(on: self.currentDevice)
            self.restoreAutomaticExposure(on: self.currentDevice)
            self.setProcessedCaptureJPEGData(jpegData)
            self.setCaptureBlackout(false)

            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.setProcessedCaptureJPEGData(nil)
                self?.setProcessedCaptureDisplayRotation(0)
            }
        }
    }

    private func completeCaptureAfterFailure(_ error: Error) {
        sessionQueue.async { [weak self] in
            self?.finishCapture(with: error)
        }
    }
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

    private func switchLens(to lens: Lens) {
        guard let newDevice = makeDevice(for: lens) else {
            publishErrorMessage("\(lens.rawValue) is not available.")
            return
        }

        do {
            let newInput = try AVCaptureDeviceInput(device: newDevice)

            session.beginConfiguration()

            guard let oldInput = session.inputs.first(where: {
                $0 is AVCaptureDeviceInput
            }) as? AVCaptureDeviceInput else {
                session.commitConfiguration()
                publishErrorMessage("Camera input is unavailable.")
                return
            }

            session.removeInput(oldInput)

            guard session.canAddInput(newInput) else {
                if session.canAddInput(oldInput) {
                    session.addInput(oldInput)
                }

                session.commitConfiguration()
                publishErrorMessage("\(lens.rawValue) cannot be selected.")
                return
            }

            session.addInput(newInput)
            // Configure the incoming camera before committing the session.
            // In particular, returning from telephoto to wide starts the wide
            // feed at its remembered 4× hardware zoom instead of showing a
            // transient 1× frame.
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
                self.isTelephotoHandoffInProgress = false
                self.isDirectTelephotoSwitchInProgress = false
                self.isWideReturnHandoffInProgress = false
                self.isUltrawideSwitchInProgress = false
            }

        } catch {
            publishError(error)
        }
    }
    private func updatePhotoOrientation() {
        applyCurrentDeviceOrientation()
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

    /// The app's interface stays portrait, so interfaceOrientation cannot be
    /// used to determine how the photograph should be saved. UIDevice reports
    /// the physical orientation independently of the locked UI.
    private func applyCurrentDeviceOrientation() {
        let deviceOrientation = UIDevice.current.orientation

        switch deviceOrientation {
        case .portrait:
            currentCaptureOrientation = .portrait

        case .portraitUpsideDown:
            currentCaptureOrientation = .portraitUpsideDown

        case .landscapeLeft:
            // UIDevice orientation is viewed from the front of the phone;
            // AVCapture's landscape values use the camera coordinate system.
            currentCaptureOrientation = .landscapeRight

        case .landscapeRight:
            currentCaptureOrientation = .landscapeLeft

        default:
            // faceUp, faceDown, and unknown are not reliable capture
            // orientations. Keep the last known orientation.
            break
        }

        if let photoConnection = photoOutput.connection(with: .video),
           photoConnection.isVideoOrientationSupported {
            photoConnection.videoOrientation = currentCaptureOrientation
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

        for device in discoverySession.devices {
            print("Camera found:", device.localizedName, device.deviceType)
        }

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

            // MARK: Exposure

            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
                device.setExposureTargetBias(
                    captureExposureBias(for: globalExposure, device: device),
                    completionHandler: nil
                )
            }

            // MARK: White Balance

            switch globalWhiteBalance {
            case .auto:
                if device.isWhiteBalanceModeSupported(
                    .continuousAutoWhiteBalance
                ) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }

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

            // MARK: Focus

            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }

        } catch {
            publishError(error)
        }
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

    private func clampedExposureDuration(
        _ duration: CMTime,
        for device: AVCaptureDevice
    ) -> CMTime {
        if CMTimeCompare(duration, device.activeFormat.minExposureDuration) < 0 {
            return device.activeFormat.minExposureDuration
        }
        if CMTimeCompare(duration, device.activeFormat.maxExposureDuration) > 0 {
            return device.activeFormat.maxExposureDuration
        }
        return duration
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

        DispatchQueue.main.async {
            self.captureMode = mode
        }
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

    /// The gap between the displayed exposure bias and what's actually
    /// requested on the device varies by physical lens, and for the wide
    /// lens, by digital zoom level.
    ///
    /// This must key off `zoomFactor` — the user's logical/displayed zoom —
    /// rather than `device.videoZoomFactor`. `captureRAW` temporarily forces
    /// `videoZoomFactor` to 1× on the wide device while it waits for the
    /// sensor to genuinely settle before taking the shot (see
    /// `waitForZoomSettle`); reading the live hardware zoom here would
    /// misclassify every zoomed-in wide capture as "under 2×" for that
    /// entire window, silently picking the wrong offset right when the
    /// photo is actually taken. `zoomFactor` is unaffected by that reset —
    /// it's restored to the hardware only after capture completes — so it
    /// reflects the zoom the user actually chose throughout.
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

    private func setFlashMode(_ mode: AVCaptureDevice.FlashMode) {
        let update = {
            self.flashMode = mode
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setCaptureBlackout(_ isBlackout: Bool) {
        let update = {
            self.isCaptureBlackout = isBlackout
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.sync(execute: update)
        }
    }

    private func setProcessedCaptureJPEGData(_ data: Data?) {
        let update = {
            self.processedCaptureJPEGData = data
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setProcessedCaptureDisplayRotation(_ rotation: Double) {
        let update = {
            self.processedCaptureDisplayRotation = rotation
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setRawCaptureInProgress(_ inProgress: Bool) {
        let update = {
            self.isRawCaptureInProgress = inProgress
        }

        if Thread.isMainThread {
            update()
        } else {
            // The capture queue waits for the blackout state to reach SwiftUI
            // before it changes the physical camera zoom.
            DispatchQueue.main.sync(execute: update)
        }
    }

    private func saveDNG(
        _ data: Data,
        zoomFactor: CGFloat,
        captureMode: CaptureMode
    ) {
        let filename = Self.filenameDate()
        let dngFilename = "DNG-\(filename).dng"
        let jpgFilename = "DNG-\(filename).jpg"

        let tempDirectory = FileManager.default.temporaryDirectory
        let dngURL = tempDirectory.appendingPathComponent(dngFilename)
        let jpgURL = tempDirectory.appendingPathComponent(jpgFilename)

        do {
            // 1. Write the captured DNG to a temporary file
            try data.write(to: dngURL)

            // 2. Convert DNG -> JPEG
            try DNGConverter.convert(
                dngURL: dngURL,
                jpegURL: jpgURL,
                zoomFactor: zoomFactor
            )

            // 3. Read the converted JPEG
            let jpegData = try Data(contentsOf: jpgURL)

            // Put the hardware zoom back while the converted JPEG covers the
            // preview. Once the one-second review disappears, the live feed
            // is already restored to its pre-capture framing.
            completeCapture(
                withProcessedJPEG: jpegData,
                captureMode: captureMode
            )

            // 4. Save the JPEG in both modes. FAST MODE ONLY: omit the DNG
            // Photos asset; the temporary DNG above is still required for
            // conversion and is removed after this transaction completes.
            PHPhotoLibrary.shared().performChanges { [weak self] in
                // FAST MODE ONLY: remove this `if` block to restore saving
                // the DNG to Photos for every capture mode.
                if captureMode == .slow {
                    let dngRequest = PHAssetCreationRequest.forAsset()
                    let dngOptions = PHAssetResourceCreationOptions()
                    dngOptions.originalFilename = dngFilename
                    dngOptions.contentType = .dng

                    dngRequest.addResource(
                        with: .photo,
                        data: data,
                        options: dngOptions
                    )
                }

                // Save JPEG
                let jpegRequest = PHAssetCreationRequest.forAsset()
                let jpegOptions = PHAssetResourceCreationOptions()
                jpegOptions.originalFilename = jpgFilename
                jpegOptions.contentType = .jpeg

                jpegRequest.addResource(
                    with: .photo,
                    data: jpegData,
                    options: jpegOptions
                )

            } completionHandler: { [weak self] success, error in
                // Delete temporary files
                try? FileManager.default.removeItem(at: dngURL)
                try? FileManager.default.removeItem(at: jpgURL)

                guard let self else { return }

                if let error {
                    self.publishError(error)
                } else if !success {
                    self.publishErrorMessage(
                        "The DNG and converted JPEG could not be saved to Photos."
                    )
                }
            }

        } catch {
            // Clean up if conversion fails
            try? FileManager.default.removeItem(at: dngURL)
            try? FileManager.default.removeItem(at: jpgURL)

            completeCaptureAfterFailure(error)
        }
    }

    private static func filenameDate() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    private func publishError(_ error: Error) {
        publishErrorMessage(error.localizedDescription)
    }

    private func publishErrorMessage(_ message: String) {
        DispatchQueue.main.async {
            self.lastError = message
        }
    }

    private func setTelephotoHandoffInProgress(_ inProgress: Bool) {
        let update = {
            self.isTelephotoHandoffInProgress = inProgress
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setDirectTelephotoSwitchInProgress(_ inProgress: Bool) {
        let update = {
            self.isDirectTelephotoSwitchInProgress = inProgress
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setWideReturnHandoffInProgress(_ inProgress: Bool) {
        let update = {
            self.isWideReturnHandoffInProgress = inProgress
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setUltrawideSwitchInProgress(_ inProgress: Bool) {
        let update = {
            self.isUltrawideSwitchInProgress = inProgress
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func setSelectedZoomControl(_ zoom: CGFloat) {
        let update = {
            self.selectedZoomControl = zoom
        }

        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    // Runs on sessionQueue (the delegate queue set in `configure()`), same
    // as every other mutation of the zoom-settle state, so no extra
    // synchronization is needed here.
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard isWaitingForZoomSettle else { return }

        zoomSettleFrameCount += 1
        let elapsed = CACurrentMediaTime() - zoomSettleStartTime
        if zoomSettleFrameCount >= zoomSettleRequiredFrames && elapsed >= zoomSettleMinimumDuration {
            completeZoomSettleIfNeeded()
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

