# Cam

Cam is a personal RAW camera app I built out of frustration with the zoom controls in third-party camera apps. Its main feature is a **digicam-inspired zoom dial** that lets you choose any zoom amount between **1× and 4×**. Push the dial through 4× and Cam automatically switches from the zoomed wide camera to the physical 4× telephoto lens.

Cam is currently tuned for the **iPhone 17 Pro** and its 4× telephoto camera.

## How zoom and capture work

In **Slow mode**, the viewfinder uses Apple’s live camera zoom to show the framing you chose. When you press the shutter, the viewfinder briefly blacks out, like a digicam. During that blackout, Cam resets the wide camera to its native 1×, captures a Bayer RAW DNG, and restores your preview zoom.

Cam develops the 1× DNG with Core Image and digitally crops the result to match your framing before exporting the JPEG. I built this workflow to keep the live preview sharp and avoid the smoothing and compression artifacts I was seeing in zoomed ProRAW captures.

| Mode | Wide-camera viewfinder | Saved to Photos |
| --- | --- | --- |
| **Slow** | Apple’s live camera zoom with a brief shutter blackout | Native DNG and cropped JPEG |
| **Fast** | Native 1× with a crop guide | Cropped JPEG |

## Run on an iPhone

1. Open `cam.xcodeproj` in Xcode and select the `cam` scheme.
2. Connect an iPhone 17 Pro running iOS 26.2 or later and select it as the run destination.
3. Under the **project’s Build Settings**, set **Development Team** to your Apple development team so the app and test targets inherit it.
4. Build and run. Allow camera access and permission to add photos when prompted.

## Project structure

| File | Responsibility |
| --- | --- |
| `DNGCameraApp.swift` | App entry point |
| `CameraView.swift` | Camera screen layout and control wiring |
| `CameraViewfinder.swift` | Live preview, crop guide, and JPEG review |
| `CaptureControls.swift` | Zoom dial, shutter, exposure ruler, and mode picker |
| `CameraStyle.swift` | Shared SwiftUI styling |
| `CameraManager.swift` | Camera session, lens handoff, and RAW capture |
| `CameraSettings.swift` | Camera options and focal-length readouts |
| `DNGConverter.swift` | RAW development, digital cropping, and JPEG conversion |
| `PhotoExport.swift` | Temporary files and saving to Photos |

## Tests

Run **Product → Test** in Xcode with the iPhone selected. To include the capture smoke test with `xcodebuild test`, set `TEST_RUNNER_CAMERA_CAPTURE_SMOKE_TEST=1`. It takes a shot in each mode and saves the test images to Photos.
