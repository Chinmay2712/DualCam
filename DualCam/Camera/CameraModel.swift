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
    @Published private(set) var aeLocked = false
    @Published private(set) var afLocked = false
    var aeafLocked: Bool { aeLocked && afLocked }
    /// Pro controls: nil = automatic.
    @Published private(set) var manualShutter: Double?
    @Published private(set) var manualISO: Float?
    @Published private(set) var manualKelvin: Float?
    @Published private(set) var tint: Float = 0
    @Published private(set) var wbPreset: WhiteBalancePreset = .auto
    @Published private(set) var manualFocus: Float?
    @Published private(set) var live: LiveReadings?
    @Published var showPro = false { didSet { showPro ? startLiveReadings() : stopLiveReadings() } }
    @Published var proPanel: ProControl?
    /// Where the small window's picture comes from (shown in Settings).
    @Published private(set) var windowSource: WindowSource = .recordingFeed

    enum ProControl: String, CaseIterable, Identifiable {
        case ev, shutter, iso, wb, focus, aperture
        var id: String { rawValue }
    }

    enum WindowSource: String {
        case live = "Live view"
        case previewFeed = "Preview feed"
        case recordingFeed = "Recording feed"
    }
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
    private var liveTimer: Timer?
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
                if self.manualShutter == nil && !self.aeLocked { self.exposureBias = 0 }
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
                        if ok { self.setUpWindowSource() }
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
        let reconfigured = info?.configID != new.configID
        info = new
        secondView.setSourceSize(CGSize(width: new.formatSize.width, height: new.formatSize.height))
        if windowSource != .live { windowSource = new.previewFeed ? .previewFeed : .recordingFeed }
        if reconfigured {
            // A new camera format starts in full auto.
            manualShutter = nil
            manualISO = nil
            manualKelvin = nil
            wbPreset = .auto
            tint = 0
            manualFocus = nil
            aeLocked = false
            afLocked = false
            exposureBias = 0
        }
        if settings.fps != new.fps { settings.fps = new.fps; persist() }
        if deviceChanged {
            zoom = min(max(1 / new.zoomMultiplier, new.minZoom), new.maxZoom)
            focusPoint = nil
            followRotation(of: new.device, mirrored: new.isFront)
            if torchOn { engine.setTorch(true) }
        }
        // Keep the live previews' framing identical to the stabilized recording.
        if #available(iOS 18.0, *) {
            let wanted: AVCaptureVideoStabilizationMode = new.stabilization == "Off" ? .off : .previewOptimized
            for layer in [mainView.previewLayer, secondView.liveLayer].compactMap({ $0 }) {
                guard let c = layer.connection, c.isVideoStabilizationSupported else { continue }
                if (try? ObjCExceptions.run({ c.preferredVideoStabilizationMode = wanted })) == nil {
                    try? ObjCExceptions.run { c.preferredVideoStabilizationMode = .off }
                }
            }
        }
    }

    /// The window always uses the frame feed: a second live view takes the
    /// camera away from the big preview on some iPhones (it goes black).
    private func setUpWindowSource() {
        windowSource = info?.previewFeed == true ? .previewFeed : .recordingFeed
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
        if let c = secondView.liveLayer?.connection, c.isVideoRotationAngleSupported(angle) {
            c.videoRotationAngle = angle
        }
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

    /// SDR / HDR / Apple Log / Apple Log 2.
    func setColor(_ c: ColorMode) {
        change {
            $0.logMode = c.isLog ? c : nil
            $0.hdr = c != .sdr
        }
        if c.isLog { show("Log looks flat and grey on screen. Grade it in an editor (or apply a LUT).") }
    }

    func cycleColor() {
        let modes = info?.colorModes ?? [.sdr, .hlg]
        guard !modes.isEmpty else { return }
        let i = modes.firstIndex(of: settings.color) ?? -1
        setColor(modes[(i + 1) % modes.count])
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
        afLocked = lock
        manualFocus = nil
        if manualShutter == nil {
            aeLocked = lock
            exposureBias = 0
        }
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

    // MARK: Pro controls

    var exposureIsManual: Bool { manualShutter != nil }

    /// Shutter speeds to offer (seconds), slowest first.
    var shutterChoices: [Double] {
        guard let caps = info?.manual else { return [] }
        return ShutterSpeeds.denominators(fps: info?.fps ?? 30, minSeconds: caps.minShutter, maxSeconds: caps.maxShutter)
            .map { 1 / Double($0) }
    }

    /// Picks a shutter speed. Coming from auto, ISO is set so the picture
    /// keeps the same brightness.
    func setShutter(_ seconds: Double) {
        guard let caps = info?.manual, caps.exposure else { return }
        let iso = manualISO ?? live.map {
            ShutterSpeeds.compensatedISO(iso: $0.iso, fromSeconds: $0.shutter, toSeconds: seconds,
                                         minISO: caps.minISO, maxISO: caps.maxISO)
        }
        manualShutter = seconds
        manualISO = iso ?? caps.minISO
        aeLocked = false
        engine.setExposure(shutter: seconds, iso: manualISO)
    }

    func setISO(_ iso: Float) {
        guard let caps = info?.manual, caps.exposure else { return }
        manualISO = min(max(iso, caps.minISO), caps.maxISO)
        if manualShutter == nil { manualShutter = live?.shutter ?? caps.maxShutter }
        aeLocked = false
        engine.setExposure(shutter: manualShutter, iso: manualISO)
    }

    func autoExposure() {
        manualShutter = nil
        manualISO = nil
        aeLocked = false
        exposureBias = 0
        engine.setExposure(shutter: nil, iso: nil)
        engine.setExposureBias(0)
    }

    func setWhiteBalance(preset: WhiteBalancePreset) {
        wbPreset = preset
        manualKelvin = preset.kelvin
        if preset == .auto { tint = 0 }
        engine.setWhiteBalance(kelvin: manualKelvin, tint: tint)
    }

    func setKelvin(_ k: Float) {
        wbPreset = WhiteBalancePreset.allCases.first { $0.kelvin == k } ?? .auto
        manualKelvin = k
        engine.setWhiteBalance(kelvin: k, tint: tint)
    }

    func setTint(_ t: Float) {
        tint = t
        if manualKelvin == nil { manualKelvin = live?.kelvin ?? 5500 }
        engine.setWhiteBalance(kelvin: manualKelvin, tint: t)
    }

    func setFocus(_ position: Float) {
        manualFocus = position
        afLocked = false
        focusPoint = nil
        engine.setLensPosition(position)
    }

    func autoFocus() {
        manualFocus = nil
        afLocked = false
        engine.setLensPosition(nil)
    }

    func toggleAELock() {
        guard manualShutter == nil else { return }
        aeLocked.toggle()
        engine.setAELock(aeLocked)
        hapticTap()
    }

    func toggleAFLock() {
        manualFocus = nil
        afLocked.toggle()
        engine.setAFLock(afLocked)
        hapticTap()
    }

    private func startLiveReadings() {
        liveTimer?.invalidate()
        readLiveNow()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readLiveNow() }
        }
    }

    private func stopLiveReadings() {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    private func readLiveNow() {
        engine.readLive { [weak self] r in
            MainActor.assumeIsolated {
                guard let self, self.live != r else { return }
                self.live = r
            }
        }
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
