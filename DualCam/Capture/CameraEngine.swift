import AVFoundation
import DualCore
import UIKit

/// Stabilization the user can pick; falls back to the best the format supports.
enum StabilizationChoice: String, CaseIterable, Codable {
    case off, standard, cinematic, enhanced

    var label: String {
        switch self {
        case .off: return "Off"
        case .standard: return "Standard"
        case .cinematic: return "Cinematic"
        case .enhanced: return "Enhanced"
        }
    }

    /// Modes to try, best first.
    var modes: [AVCaptureVideoStabilizationMode] {
        switch self {
        case .off: return [.off]
        case .standard: return [.standard]
        case .cinematic: return [.cinematicExtended, .cinematic, .standard]
        case .enhanced:
            if #available(iOS 18.0, *) {
                return [.cinematicExtendedEnhanced, .cinematicExtended, .cinematic, .standard]
            }
            return [.cinematicExtended, .cinematic, .standard]
        }
    }

    static func label(for mode: AVCaptureVideoStabilizationMode) -> String {
        if #available(iOS 18.0, *), mode == .cinematicExtendedEnhanced { return "Enhanced" }
        switch mode {
        case .off: return "Off"
        case .standard: return "Standard"
        case .cinematic, .cinematicExtended: return "Cinematic"
        default: return "Auto"
        }
    }
}

struct CaptureSettings: Equatable, Codable {
    var resolution: MainResolution = .uhd4K
    var fps = 30
    var hdr = true
    var sensor: SensorMode = .standard
    var stabilization: StabilizationChoice = .standard
    var hevc = true
}

/// One lens button: what it says (0.5, 1, 2, 5) and the device zoom factor.
struct ZoomPreset: Equatable, Hashable {
    var display: CGFloat
    var factor: CGFloat
}

/// What the camera is actually doing, reported to the UI after every change.
struct EngineInfo {
    var device: AVCaptureDevice
    var isFront: Bool
    var formatSize: PixelSize
    var plan: DualPlan
    var hdr: Bool
    var sensor: SensorMode
    var fps: Int
    var fpsOptions: [Int]
    var hdrAvailable: Bool
    var fullSensorAvailable: Bool
    var stabilization: String
    var zoomPresets: [ZoomPreset]
    var zoomMultiplier: CGFloat
    var minZoom: CGFloat
    var maxZoom: CGFloat
    var hasTorch: Bool
    var exposureBiasRange: ClosedRange<Float>
}

/// Receives the second recording's frames for the small preview window.
protocol FrameSink: AnyObject {
    func show(_ buffer: CVPixelBuffer, at time: CMTime)
}

/// Owns the capture session and the recording pipeline.
///
/// One camera stream feeds both recordings: the main recording is the camera
/// frame itself (or a 16:9 cut of the 4:3 sensor), the second is a 9:16 cut of
/// it scaled on the GPU. Session work runs on `sessionQueue`; every video and
/// audio buffer arrives on `dataQueue`, which also owns the recorder.
final class CameraEngine: NSObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "dualcam.session")
    private let dataQueue = DispatchQueue(label: "dualcam.data", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    /// Low-latency feed for the small horizontal window. The recording output
    /// can be ~1 s behind with Cinematic/Enhanced stabilization; this one uses
    /// preview stabilization (or none), so the window keeps up like the main
    /// preview does.
    private let previewOutput = AVCaptureVideoDataOutput()
    private let previewQueue = DispatchQueue(label: "dualcam.preview", qos: .userInteractive)
    private var hasPreviewOutput = false
    /// Clock the sample timestamps are on; used to mark when record/stop
    /// were pressed.
    private var syncClock: CMClock = CMClockGetHostTimeClock()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?

    // Session-queue state.
    private var device: AVCaptureDevice?
    private var settings = CaptureSettings()
    private var torchOn = false
    private var focusLocked = false
    private var subjectObserver: NSObjectProtocol?

    // Data-queue state.
    private let cropper = FrameCropper()
    private var plan: DualPlan?
    private var planResolution: MainResolution = .uhd4K
    private var wantedResolution: MainResolution = .uhd4K
    private var pixelFormat: OSType = 0
    private var mainPool: CVPixelBufferPool?
    private var secondPool: CVPixelBufferPool?
    private var recorder: DualRecorder?
    private var pendingStart: PendingStart?
    private var audioHint: CMFormatDescription?
    private var lastTick: CMTime = .invalid
    private var stopAt: CMTime = .invalid
    private var stopWork: DispatchWorkItem?

    // Preview-queue state.
    private let previewCropper = FrameCropper()
    private var previewPlan: DualPlan?
    private var previewFormat: OSType = 0
    private var previewPool: CVPixelBufferPool?

    private struct PendingStart {
        var rotation: Int
        var fps: Int
        var hdr: Bool
        var hevc: Bool
        var bitrate: Int
        var audioSettings: [String: Any]?
        var hasAudio: Bool
        /// When record was pressed, on `syncClock`.
        var startTime: CMTime
    }

    /// Set from the main thread before the session starts.
    var frameSink: FrameSink?

    // Callbacks, always delivered on the main queue.
    var onInfo: ((EngineInfo) -> Void)?
    var onRecordingStarted: (() -> Void)?
    var onDuration: ((Double) -> Void)?
    var onRecordingFinished: ((Result<RecordedPair, Error>) -> Void)?
    var onInterrupted: (() -> Void)?
    var onSubjectAreaReset: (() -> Void)?

    // MARK: Setup

    func configure(settings: CaptureSettings, audioAllowed: Bool, completion: @escaping (Bool) -> Void) {
        sessionQueue.async {
            self.settings = settings
            guard let device = Self.bestDevice(front: false) ?? Self.bestDevice(front: true),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority
            self.session.automaticallyConfiguresCaptureDeviceForWideColor = false
            if self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                self.device = device
            }
            if audioAllowed, let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic), self.session.canAddInput(micInput) {
                self.session.addInput(micInput)
                self.audioInput = micInput
            }
            // Keep every frame for the recordings (the crop is cheap; drops would stutter).
            self.videoOutput.alwaysDiscardsLateVideoFrames = false
            self.videoOutput.setSampleBufferDelegate(self, queue: self.dataQueue)
            if self.session.canAddOutput(self.videoOutput) { self.session.addOutput(self.videoOutput) }
            self.audioOutput.setSampleBufferDelegate(self, queue: self.dataQueue)
            if self.session.canAddOutput(self.audioOutput) { self.session.addOutput(self.audioOutput) }
            self.previewOutput.alwaysDiscardsLateVideoFrames = true
            self.previewOutput.setSampleBufferDelegate(self, queue: self.previewQueue)
            if self.session.canAddOutput(self.previewOutput) {
                // Optional: if the phone refuses any of this, the small window
                // just shows the recording feed (as in earlier builds).
                self.hasPreviewOutput = self.safely("preview feed") {
                    self.previewOutput.deliversPreviewSizedOutputBuffers = true
                    self.session.addOutput(self.previewOutput)
                }
            }
            self.session.commitConfiguration()
            if let clock = self.session.synchronizationClock { self.syncClock = clock }

            self.observeSession()
            self.applyFormat(resetZoom: true)
            self.session.startRunning()
            self.publishInfo()
            DispatchQueue.main.async { completion(self.device != nil) }
        }
    }

    func start() { sessionQueue.async { if !self.session.isRunning { self.session.startRunning(); self.reapplyTorch() } } }
    func stop() { sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } } }

    /// Back: the multi-lens virtual camera, so 0.5×/1×/2×/5× switch smoothly
    /// like the Camera app (also while recording). Front: the selfie camera.
    static func bestDevice(front: Bool) -> AVCaptureDevice? {
        if front {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        for t in types { if let d = found.first(where: { $0.deviceType == t }) { return d } }
        return nil
    }

    func update(settings new: CaptureSettings) {
        sessionQueue.async {
            let old = self.settings
            self.settings = new
            let formatChanged = old.fps != new.fps || old.hdr != new.hdr || old.sensor != new.sensor
            if formatChanged {
                self.applyFormat(resetZoom: false)
            } else if old.stabilization != new.stabilization {
                self.session.beginConfiguration()
                self.applyStabilization()
                self.session.commitConfiguration()
            }
            self.dataQueue.async { self.wantedResolution = new.resolution }
            self.publishInfo()
        }
    }

    func flipCamera() {
        sessionQueue.async {
            let front = !(self.device?.position == .front)
            guard let next = Self.bestDevice(front: front), let input = try? AVCaptureDeviceInput(device: next) else { return }
            self.session.beginConfiguration()
            if let old = self.videoInput { self.session.removeInput(old) }
            if self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                self.device = next
            } else if let old = self.videoInput {
                self.session.addInput(old)
            }
            self.session.commitConfiguration()
            self.focusLocked = false
            self.observeSubjectArea()
            self.applyFormat(resetZoom: true)
            self.publishInfo()
        }
    }

    // MARK: Format

    private static let yuvFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]

    private static func candidates(_ device: AVCaptureDevice) -> [FormatCandidate] {
        device.formats.enumerated().compactMap { pair -> FormatCandidate? in
            let (i, f) = pair
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard yuvFormats.contains(sub) else { return nil }
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let ranges = f.videoSupportedFrameRateRanges
            var extraModes: [AVCaptureVideoStabilizationMode] = [.cinematic, .cinematicExtended]
            if #available(iOS 18.0, *) { extraModes.append(.cinematicExtendedEnhanced) }
            return FormatCandidate(
                index: i,
                size: PixelSize(Int(d.width), Int(d.height)),
                minFPS: ranges.map(\.minFrameRate).min() ?? 0,
                maxFPS: ranges.map(\.maxFrameRate).max() ?? 0,
                isTenBit: sub == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                supportsHLG: f.supportedColorSpaces.contains(.HLG_BT2020),
                stabilizationScore: extraModes.filter { f.isVideoStabilizationModeSupported($0) }.count,
                isBinned: f.isVideoBinned)
        }
    }

    /// Picks and applies the best camera format for the settings. Session queue.
    private func applyFormat(resetZoom: Bool) {
        guard let device else { return }
        let cands = Self.candidates(device)
        let rates = FormatChooser.availableFrameRates(cands)
        var fps = settings.fps
        if !rates.contains(fps) { fps = rates.contains(30) ? 30 : (rates.last ?? 30) }
        guard let choice = FormatChooser.choose(cands, fps: fps, hdr: settings.hdr, sensor: settings.sensor) else { return }
        let format = device.formats[choice.index]
        settings.fps = fps

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let formatSet = safely("camera format") {
            device.activeFormat = format
        }
        guard formatSet else { return }
        safely("camera settings") {
        if choice.hdr, format.supportedColorSpaces.contains(.HLG_BT2020) {
            device.activeColorSpace = .HLG_BT2020
        } else if format.supportedColorSpaces.contains(.sRGB) {
            device.activeColorSpace = .sRGB
        }
        let frame = CMTime(value: 1, timescale: CMTimeScale(fps))
        if format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(fps) + 0.01 && $0.maxFrameRate >= Double(fps) - 0.01 }) {
            device.activeVideoMinFrameDuration = frame
            device.activeVideoMaxFrameDuration = frame
        }
        if resetZoom {
            let one = 1 / Self.zoomMultiplier(device)
            device.videoZoomFactor = min(max(one, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = true }
        device.isSubjectAreaChangeMonitoringEnabled = true
        }
        focusLocked = false

        let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let pf = videoOutput.availableVideoPixelFormatTypes.contains(sub)
            ? sub : (choice.hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        safely("recording pixel format") {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pf]
        }
        if hasPreviewOutput {
            let ppf = previewOutput.availableVideoPixelFormatTypes.contains(pf) ? pf : previewOutput.availableVideoPixelFormatTypes.first ?? pf
            safely("preview pixel format") {
                previewOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: ppf]
            }
        }
        for output in [videoOutput, previewOutput] {
            if let c = output.connection(with: .video), c.isVideoMirroringSupported {
                // Recordings are kept un-mirrored (true view); only the preview mirrors.
                safely("mirroring") {
                    c.automaticallyAdjustsVideoMirroring = false
                    c.isVideoMirrored = false
                }
            }
        }
        applyStabilization()
        reapplyTorch()
    }

    private var appliedStabilization: AVCaptureVideoStabilizationMode = .off

    private func applyStabilization() {
        guard let device, let c = videoOutput.connection(with: .video), c.isVideoStabilizationSupported else {
            appliedStabilization = .off
            return
        }
        // Try the wanted mode, then each weaker one, then off.
        var mode: AVCaptureVideoStabilizationMode = .off
        for m in settings.stabilization.modes where device.activeFormat.isVideoStabilizationModeSupported(m) {
            if safely("stabilization", { c.preferredVideoStabilizationMode = m }) {
                mode = m
                break
            }
        }
        if mode == .off { safely("stabilization off") { c.preferredVideoStabilizationMode = .off } }
        appliedStabilization = mode

        // The small window: low-latency preview stabilization when the
        // recording is stabilized, so it looks the same but keeps up. iOS
        // only allows it on some feeds, so fall back to none if refused.
        if hasPreviewOutput, let pc = previewOutput.connection(with: .video), pc.isVideoStabilizationSupported {
            var previewSet = false
            if mode != .off, #available(iOS 18.0, *), device.activeFormat.isVideoStabilizationModeSupported(.previewOptimized) {
                previewSet = safely("preview stabilization") { pc.preferredVideoStabilizationMode = .previewOptimized }
            }
            if !previewSet { safely("preview stabilization off") { pc.preferredVideoStabilizationMode = .off } }
        }
    }

    /// Runs camera configuration that AVFoundation may reject by raising an
    /// Objective-C exception (which would otherwise end the app).
    @discardableResult
    private func safely(_ what: String, _ body: () -> Void) -> Bool {
        do {
            try ObjCExceptions.run(body)
            return true
        } catch {
            NSLog("DualCam: %@ refused: %@", what, error.localizedDescription)
            return false
        }
    }

    static func zoomMultiplier(_ device: AVCaptureDevice) -> CGFloat {
        if #available(iOS 18.0, *) { return device.displayVideoZoomFactorMultiplier }
        return device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera } ? 0.5 : 1
    }

    private func publishInfo() {
        guard let device else { return }
        let cands = Self.candidates(device)
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let size = PixelSize(Int(dims.width), Int(dims.height))
        let mult = Self.zoomMultiplier(device)

        var factors: [CGFloat] = [device.minAvailableVideoZoomFactor]
        factors += device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let twoX = 2 / mult
        if device.position == .back, factors.contains(where: { abs($0 - 1 / mult) < 0.01 }),
           !factors.contains(where: { abs($0 * mult - 2) < 0.05 }), twoX <= device.maxAvailableVideoZoomFactor {
            factors.append(twoX)
        }
        let presets = Array(Set(factors.map { ZoomPreset(display: ($0 * mult * 10).rounded() / 10, factor: $0) }))
            .sorted { $0.factor < $1.factor }
        let topLens = presets.last?.factor ?? 1
        let maxZoom = min(device.maxAvailableVideoZoomFactor, max(topLens * 5, 5 / mult))

        let fullSensor = FormatChooser.choose(cands, fps: settings.fps, hdr: false, sensor: .fullSensor)?.sensorMode == .fullSensor
        let hdrOK = cands.contains { $0.isTenBit && $0.supportsHLG && $0.maxFPS >= Double(settings.fps) - 0.01 }
        let isHDR = device.activeColorSpace == .HLG_BT2020
        let sensor: SensorMode = abs(size.width * 3 - size.height * 4) <= size.height / 50 ? .fullSensor : .standard
        let info = EngineInfo(
            device: device,
            isFront: device.position == .front,
            formatSize: size,
            plan: DualPlan(source: size, main: settings.resolution),
            hdr: isHDR,
            sensor: sensor,
            fps: settings.fps,
            fpsOptions: FormatChooser.availableFrameRates(cands),
            hdrAvailable: hdrOK,
            fullSensorAvailable: fullSensor,
            stabilization: StabilizationChoice.label(for: appliedStabilization),
            zoomPresets: presets,
            zoomMultiplier: mult,
            minZoom: device.minAvailableVideoZoomFactor,
            maxZoom: maxZoom,
            hasTorch: device.hasTorch,
            exposureBiasRange: device.minExposureTargetBias...device.maxExposureTargetBias)
        DispatchQueue.main.async { self.onInfo?(info) }
    }

    // MARK: Controls

    private func withDevice(_ body: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            body(d)
            d.unlockForConfiguration()
        }
    }

    func setZoom(_ factor: CGFloat, animated: Bool) {
        withDevice { d in
            let f = min(max(factor, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
            if animated { d.ramp(toVideoZoomFactor: f, withRate: 8) } else { d.videoZoomFactor = f }
        }
    }

    /// `point` is in device coordinates (0…1, landscape). `lock` = AE/AF lock.
    func focus(at point: CGPoint, lock: Bool) {
        withDevice { d in
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
            if lock {
                if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            } else if d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusMode = .continuousAutoFocus
            }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = point }
            if lock, d.isExposureModeSupported(.autoExpose) {
                d.exposureMode = .autoExpose
            } else if d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = .continuousAutoExposure
            }
            d.setExposureTargetBias(0)
            self.focusLocked = lock
        }
    }

    func setExposureBias(_ ev: Float) {
        withDevice { d in d.setExposureTargetBias(min(max(ev, d.minExposureTargetBias), d.maxExposureTargetBias)) }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async {
            self.torchOn = on
            self.reapplyTorch()
        }
    }

    private func reapplyTorch() {
        guard let d = device, d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
        let mode: AVCaptureDevice.TorchMode = torchOn ? .on : .off
        if d.isTorchModeSupported(mode) { d.torchMode = mode }
        d.unlockForConfiguration()
    }

    private func observeSession() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
            self?.onInterrupted?()
        }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] _ in
            self?.onInterrupted?()
            self?.start()
        }
        observeSubjectArea()
    }

    /// When the scene changes a lot, go back to continuous centre focus (like
    /// the Camera app) unless AE/AF is locked.
    private func observeSubjectArea() {
        if let subjectObserver { NotificationCenter.default.removeObserver(subjectObserver) }
        guard let device else { return }
        subjectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: device, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                guard !self.focusLocked, let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
                let centre = CGPoint(x: 0.5, y: 0.5)
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = centre }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = centre }
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                d.unlockForConfiguration()
                DispatchQueue.main.async { self.onSubjectAreaReset?() }
            }
        }
    }

    // MARK: Recording

    /// Starts both recordings at the next camera frame. `rotation` is the
    /// clockwise angle (0/90/180/270) that makes the main recording upright.
    func startRecording(rotation: Int) {
        sessionQueue.async {
            let hevc = self.settings.hevc || self.settings.hdr
            let codec: AVVideoCodecType = hevc ? .hevc : .h264
            var bitrate = 0
            if self.videoOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov).contains(codec),
               let rec = self.videoOutput.recommendedVideoSettings(forVideoCodecType: codec, assetWriterOutputFileType: .mov),
               let comp = rec[AVVideoCompressionPropertiesKey] as? [String: Any],
               let rate = comp[AVVideoAverageBitRateKey] as? NSNumber {
                bitrate = rate.intValue
            }
            let audio = self.audioInput == nil ? nil : self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
            let pending = PendingStart(rotation: rotation, fps: self.settings.fps, hdr: self.device?.activeColorSpace == .HLG_BT2020,
                                       hevc: hevc, bitrate: bitrate, audioSettings: audio,
                                       hasAudio: self.audioInput != nil, startTime: CMClockGetTime(self.syncClock))
            self.dataQueue.async {
                guard self.recorder == nil else { return }
                self.pendingStart = pending
                self.tryBeginRecording()
            }
        }
    }

    /// Stops (or cancels a start that has not begun yet). Always reports back
    /// through `onRecordingFinished`. Goes through the session queue so it is
    /// ordered after any `startRecording` call.
    ///
    /// The files end at the moment stop was pressed. Stabilized frames arrive
    /// late, so the recorder keeps taking frames until the first one from
    /// after that moment shows up (or 3 s pass, e.g. when the camera stopped).
    func stopRecording() {
        sessionQueue.async {
            let now = CMClockGetTime(self.syncClock)
            self.dataQueue.async {
                guard let recorder = self.recorder else {
                    self.pendingStart = nil
                    DispatchQueue.main.async { self.onRecordingFinished?(.failure(RecorderError.cancelled)) }
                    return
                }
                guard !self.stopAt.isValid else { return }
                self.stopAt = now
                recorder.endTime = now
                let work = DispatchWorkItem { [weak self] in self?.finishRecording() }
                self.stopWork = work
                self.dataQueue.asyncAfter(deadline: .now() + 3, execute: work)
            }
        }
    }

    /// Closes the files now. Data queue.
    private func finishRecording() {
        stopWork?.cancel()
        stopWork = nil
        stopAt = .invalid
        guard let recorder else { return }
        self.recorder = nil
        recorder.finish { result in
            DispatchQueue.main.async { self.onRecordingFinished?(result) }
        }
    }

    /// Starts the writers once the frame plan and (briefly) the first
    /// microphone buffer are there: the audio track must exist before writing
    /// starts or the files are silent. Data queue.
    private func tryBeginRecording() {
        guard let p = pendingStart, recorder == nil, let plan else { return }
        let waited = (CMClockGetTime(syncClock) - p.startTime).seconds
        if p.hasAudio && audioHint == nil && waited < 0.5 { return }
        pendingStart = nil
        beginRecording(p, plan: plan)
    }

    private func beginRecording(_ p: PendingStart, plan: DualPlan) {
        let config = RecorderConfig(plan: plan, roles: RecordingRoles(rotation: p.rotation), fps: p.fps, hdr: p.hdr,
                                    hevc: p.hevc, recommendedBitrate: p.bitrate,
                                    audioSettings: p.audioSettings, audioFormatHint: audioInput == nil ? nil : audioHint)
        do {
            let r = try DualRecorder(config: config, folder: FileManager.default.temporaryDirectory)
            guard r.start(at: p.startTime) else { throw RecorderError.writerFailed }
            recorder = r
            lastTick = .invalid
            stopAt = .invalid
            DispatchQueue.main.async { self.onRecordingStarted?() }
        } catch {
            DispatchQueue.main.async { self.onRecordingFinished?(.failure(error)) }
        }
    }

    // MARK: Frames (data queue)

    private func rebuildPlan(size: PixelSize, format: OSType) {
        let p = DualPlan(source: size, main: wantedResolution)
        plan = p
        planResolution = wantedResolution
        pixelFormat = format
        mainPool = p.mainIsPassThrough ? nil : FrameCropper.makePool(size: p.mainOutput, pixelFormat: format)
        secondPool = FrameCropper.makePool(size: p.secondOutput, pixelFormat: format)
    }

    fileprivate func handleVideo(_ sample: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let size = PixelSize(CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        guard size.width >= size.height else { return }
        let format = CVPixelBufferGetPixelFormatType(pixels)
        // The format can only change while not recording (controls are locked).
        if recorder == nil, plan?.source != size || format != pixelFormat || planResolution != wantedResolution {
            rebuildPlan(size: size, format: format)
        }
        guard let plan else { return }

        tryBeginRecording()
        let recording = recorder != nil && time >= (recorder?.startTime ?? .positiveInfinity)

        // First frame from after the stop press: the files are complete.
        if let recorder, stopAt.isValid, time > stopAt, recorder.state == .writing {
            finishRecording()
            return
        }

        // Without the separate preview feed, the window shows these frames.
        guard recording || !hasPreviewOutput else { return }
        let second = secondPool.flatMap { cropper.render(pixels, crop: plan.secondCrop, from: $0) }
        if let second, !hasPreviewOutput { frameSink?.show(second, at: time) }

        guard recording, let recorder else { return }
        let main: CVPixelBuffer? = plan.mainIsPassThrough
            ? pixels
            : mainPool.flatMap { cropper.render(pixels, crop: plan.mainCrop, from: $0) }
        recorder.appendVideo(main: main, second: second, at: time)

        if recorder.state == .failed {
            finishRecording()
            return
        }
        if !lastTick.isValid || (time - lastTick).seconds >= 0.25 {
            lastTick = time
            let d = recorder.duration
            DispatchQueue.main.async { self.onDuration?(d) }
        }
    }

    fileprivate func handleAudio(_ sample: CMSampleBuffer) {
        if let fd = CMSampleBufferGetFormatDescription(sample) { audioHint = fd }
        tryBeginRecording()
        recorder?.appendAudio(sample)
    }

    /// Preview queue: crop the low-latency feed the same way as the second
    /// recording and show it in the small window.
    fileprivate func handlePreview(_ sample: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let size = PixelSize(CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels))
        guard size.width >= size.height else { return }
        let format = CVPixelBufferGetPixelFormatType(pixels)
        if previewPlan?.source != size || format != previewFormat {
            // Second-recording cut at preview size (never upscaled).
            let p = DualPlan(source: size, main: .hd1080)
            previewPlan = p
            previewFormat = format
            previewPool = FrameCropper.makePool(size: p.secondOutput, pixelFormat: format, minimumCount: 4)
        }
        guard let plan = previewPlan, let pool = previewPool,
              let second = previewCropper.render(pixels, crop: plan.secondCrop, from: pool) else { return }
        frameSink?.show(second, at: CMSampleBufferGetPresentationTimeStamp(sample))
    }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            handleVideo(sampleBuffer)
        } else if output === previewOutput {
            handlePreview(sampleBuffer)
        } else {
            handleAudio(sampleBuffer)
        }
    }
}
