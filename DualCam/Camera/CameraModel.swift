import AVFoundation
import DualCore
import SwiftUI

/// UI state for the camera screen. Everything here is touched on the main
/// thread only; the engine calls back on the main queue.
@MainActor
final class CameraModel: ObservableObject {
    enum Access { case unknown, ready, denied, failed }

    @Published private(set) var access: Access = .unknown
    @Published private(set) var settings: CaptureSettings
    @Published private(set) var info: EngineInfo?
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var hold: HoldOrientation = .portrait
    @Published private(set) var torchOn = false
    @Published private(set) var exposureBias: Float = 0
    @Published private(set) var focusPoint: CGPoint?
    @Published private(set) var aeafLocked = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var saving = false
    @Published var toast: String?
    @Published var gridOn: Bool { didSet { UserDefaults.standard.set(gridOn, forKey: "grid") } }

    let engine = CameraEngine()
    let mainView = MainPreviewView()
    let secondView = SecondPreviewView()
    private let motion = MotionMonitor()
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var angleObservation: NSKeyValueObservation?
    private var portraitAngle: CGFloat = 90
    private var pinchStart: CGFloat?
    private var focusHideWork: DispatchWorkItem?
    private var toastWork: DispatchWorkItem?
    /// Keeps the app running while files are finished and saved after the
    /// user leaves the app mid-recording.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var stopRequested = false

    init() {
        if let data = UserDefaults.standard.data(forKey: "settings"),
           let saved = try? JSONDecoder().decode(CaptureSettings.self, from: data) {
            settings = saved
        } else {
            settings = CaptureSettings()
        }
        gridOn = UserDefaults.standard.bool(forKey: "grid")

        // Engine, gesture and motion callbacks all arrive on the main queue.
        engine.onInfo = { [weak self] info in MainActor.assumeIsolated { self?.apply(info) } }
        engine.onRecordingStarted = { [weak self] in
            MainActor.assumeIsolated {
                self?.isStarting = false
                self?.isRecording = true
                self?.elapsed = 0
            }
        }
        engine.onDuration = { [weak self] d in MainActor.assumeIsolated { self?.elapsed = d } }
        engine.onRecordingFinished = { [weak self] r in MainActor.assumeIsolated { self?.finished(r) } }
        engine.onInterrupted = { [weak self] in
            MainActor.assumeIsolated {
                _ = self?.requestStop()
            }
        }
        engine.onSubjectAreaReset = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.aeafLocked else { return }
                self.focusPoint = nil
                self.exposureBias = 0
            }
        }
        mainView.onTap = { [weak self] p in MainActor.assumeIsolated { self?.focus(at: p, lock: false) } }
        mainView.onLongPress = { [weak self] p in MainActor.assumeIsolated { self?.focus(at: p, lock: true) } }
        mainView.onPinch = { [weak self] scale, ended in
            MainActor.assumeIsolated {
                if ended { self?.pinchEnded() } else { self?.pinchChanged(scale) }
            }
        }
        motion.onChange = { [weak self] h in
            MainActor.assumeIsolated {
                guard let self else { return }
                withAnimation(.easeInOut(duration: 0.25)) { self.hold = h }
            }
        }
    }

    // MARK: Lifecycle

    func setup() {
        guard access == .unknown else { return }
        Task {
            let video = await AVCaptureDevice.requestAccess(for: .video)
            let audio = await AVCaptureDevice.requestAccess(for: .audio)
            await MainActor.run {
                guard video else { self.access = .denied; return }
                self.mainView.previewLayer.session = self.engine.session
                self.engine.frameSink = self.secondView
                self.engine.configure(settings: self.settings, audioAllowed: audio) { ok in
                    MainActor.assumeIsolated {
                        self.access = ok ? .ready : .failed
                        if !audio { self.show("Microphone is off: videos will have no sound.") }
                    }
                }
                self.motion.start()
            }
        }
    }

    func becameActive() {
        guard access == .ready else { return }
        engine.start()
        motion.start()
    }

    func wentToBackground() {
        requestStop()
        engine.stop()
        motion.stop()
    }

    private func apply(_ new: EngineInfo) {
        let deviceChanged = info?.device.uniqueID != new.device.uniqueID
        info = new
        if settings.fps != new.fps { settings.fps = new.fps; persist() }
        if deviceChanged {
            zoom = min(max(1 / new.zoomMultiplier, new.minZoom), new.maxZoom)
            aeafLocked = false
            focusPoint = nil
            exposureBias = 0
            followRotation(of: new.device, mirrored: new.isFront)
            if torchOn { engine.setTorch(true) }
        }
        // Keep the live preview's framing identical to the stabilized recording.
        if #available(iOS 18.0, *), let c = mainView.previewLayer.connection, c.isVideoStabilizationSupported {
            let wanted: AVCaptureVideoStabilizationMode = new.stabilization == "Off" ? .off : .previewOptimized
            if (try? ObjCExceptions.run({ c.preferredVideoStabilizationMode = wanted })) == nil {
                try? ObjCExceptions.run { c.preferredVideoStabilizationMode = .off }
            }
        }
    }

    /// The UI is portrait-only, so the preview angle only changes with the
    /// camera; it is also the "upright phone" angle used for recordings.
    private func followRotation(of device: AVCaptureDevice, mirrored: Bool) {
        let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: mainView.previewLayer)
        coordinator = c
        setPreviewAngle(c.videoRotationAngleForHorizonLevelPreview, mirrored: mirrored)
        angleObservation = c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor in self?.setPreviewAngle(angle, mirrored: mirrored) }
        }
    }

    private func setPreviewAngle(_ angle: CGFloat, mirrored: Bool) {
        portraitAngle = angle
        if let c = mainView.previewLayer.connection, c.isVideoRotationAngleSupported(angle) {
            c.videoRotationAngle = angle
        }
        secondView.setOrientation(angle: angle, mirrored: mirrored)
    }

    // MARK: Settings

    func change(_ body: (inout CaptureSettings) -> Void) {
        guard !isRecording, !isStarting else { return }
        var s = settings
        body(&s)
        guard s != settings else { return }
        settings = s
        persist()
        engine.update(settings: s)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "settings") }
    }

    func cycleFPS() {
        guard let options = info?.fpsOptions.filter({ $0 != 25 }), !options.isEmpty else { return }
        let i = options.firstIndex(of: settings.fps) ?? -1
        let next = options[(i + 1) % options.count]
        change { $0.fps = next }
    }

    func toggleTorch() {
        torchOn.toggle()
        engine.setTorch(torchOn)
    }

    func flipCamera() {
        guard !isRecording, !isStarting else { return }
        engine.flipCamera()
    }

    // MARK: Zoom, focus, exposure

    var zoomDisplay: CGFloat { zoom * (info?.zoomMultiplier ?? 1) }

    func selectPreset(_ p: ZoomPreset) {
        zoom = p.factor
        engine.setZoom(p.factor, animated: true)
    }

    func pinchChanged(_ scale: CGFloat) {
        guard let info else { return }
        if pinchStart == nil { pinchStart = zoom }
        zoom = min(max((pinchStart ?? zoom) * scale, info.minZoom), info.maxZoom)
        engine.setZoom(zoom, animated: false)
    }

    func pinchEnded() { pinchStart = nil }

    /// `point` in the main preview's coordinates.
    func focus(at point: CGPoint, lock: Bool) {
        let devicePoint = mainView.previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        engine.focus(at: devicePoint, lock: lock)
        focusPoint = point
        aeafLocked = lock
        exposureBias = 0
        focusHideWork?.cancel()
        if !lock {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.aeafLocked else { return }
                    withAnimation { self.focusPoint = nil }
                }
            }
            focusHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
        }
        if lock { hapticTap(.medium) }
    }

    func setExposure(_ ev: Float) {
        exposureBias = ev
        engine.setExposureBias(ev)
    }

    // MARK: Recording

    func toggleRecording() {
        guard access == .ready else { return }
        if isRecording || isStarting {
            if requestStop() { hapticTap(.medium) }
            return
        }
        stopRequested = false
        let rotation = hold.captureAngle(portraitAngle: Int(portraitAngle.rounded()), isFrontCamera: info?.isFront ?? false)
        isStarting = true
        elapsed = 0
        UIApplication.shared.isIdleTimerDisabled = true
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish recording") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
        engine.startRecording(rotation: rotation)
        hapticTap(.medium)
    }

    /// Asks the engine to stop once per recording. Returns false if there is
    /// nothing to stop or a stop is already on its way.
    @discardableResult
    private func requestStop() -> Bool {
        guard isRecording || isStarting, !stopRequested else { return false }
        stopRequested = true
        engine.stopRecording()
        return true
    }

    private func finished(_ result: Result<RecordedPair, Error>) {
        isRecording = false
        isStarting = false
        UIApplication.shared.isIdleTimerDisabled = false
        switch result {
        case .failure(let error):
            if (error as? RecorderError) != .cancelled { show(error.localizedDescription) }
            endBackgroundTask()
        case .success(let pair):
            saving = true
            let vertical = pair.roles.mainIsVertical ? pair.mainURL : pair.secondURL
            Task {
                let thumb = await LibrarySaver.thumbnail(for: vertical)
                var message = "Saved vertical + horizontal to Photos"
                do {
                    try await LibrarySaver.save([pair.mainURL, pair.secondURL])
                } catch {
                    message = error.localizedDescription
                    try? FileManager.default.removeItem(at: pair.mainURL)
                    try? FileManager.default.removeItem(at: pair.secondURL)
                }
                await MainActor.run {
                    self.saving = false
                    if let thumb { self.lastThumbnail = thumb }
                    self.show(message)
                    self.endBackgroundTask()
                }
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func show(_ message: String) {
        toastWork?.cancel()
        withAnimation { toast = message }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { withAnimation { self?.toast = nil } } }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func openPhotos() {
        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
    }

    // MARK: Labels

    /// "4K", "1440p", "1080p"… for a recording size.
    static func label(_ size: PixelSize) -> String {
        if size.longEdge >= 3840 { return "4K" }
        return "\(size.shortEdge)p"
    }

    /// What the two recordings will be, given how the phone is held now.
    var recordingSummary: (vertical: String, horizontal: String)? {
        guard let plan = info?.plan else { return nil }
        let main = Self.label(plan.mainOutput), second = Self.label(plan.secondOutput)
        return hold.isLandscape ? (second, main) : (main, second)
    }

    var timeText: String {
        let t = Int(elapsed)
        return String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
}

@MainActor
func hapticTap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
    UIImpactFeedbackGenerator(style: style).impactOccurred()
}
