# DualCam

Records a **vertical and a horizontal video at the same time** from one camera, and saves both to Photos.

- The vertical video fills the screen. The horizontal video plays live in a small window above the record button. Both previews show exactly what goes into each file.
- **Standard 16:9** (default): the vertical video is the full camera frame, the same as the Camera app's (4K, HDR, stabilized). The horizontal video is cut from the middle and saved as 1080p.
- **Full sensor 4:3** (Settings): uses the whole sensor. The vertical video is still 4K and the horizontal one goes up to 1440p, where the camera allows it.
- If you hold the phone sideways the roles swap: the full-quality file becomes the horizontal one.
- Controls: 0.5×/1×/2×/5× lenses with smooth switching (also while recording), pinch zoom, tap to focus/expose, long press for AE/AF lock, exposure slider, torch, 4K/HD, 24/25/30/60 (and 120 where available) fps, HDR (HLG 10-bit), stabilization (Standard/Cinematic/Enhanced), HEVC or H.264, grid, front camera.

## Build

There's no Mac needed. Each push to `main` runs `.github/workflows/ios.yml` on a GitHub macOS runner. It tests `DualCore` (crop and orientation math), generates the project with XcodeGen and builds an unsigned `DualCam.ipa`. Download it from the run's Artifacts and install it with Sideloadly.

## Layout

- `DualCore/`: pure Swift with unit tests. It covers how the frame is cut (`DualPlan`), picking the camera format (`FormatChooser`) and rotation (`HoldOrientation`).
- `DualCam/Capture/`: the capture session, the GPU crop (`FrameCropper`), the two-writer recorder (`DualRecorder`), previews, motion and saving.
- `DualCam/Camera/`: the SwiftUI screen, settings and the view model.
