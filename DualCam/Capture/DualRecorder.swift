import AVFoundation
import DualCore
import VideoToolbox

/// What one recording session produces.
struct RecordedPair {
    var mainURL: URL
    var secondURL: URL
    var roles: RecordingRoles
    var duration: Double
}

/// Settings fixed for the length of one recording.
struct RecorderConfig {
    var plan: DualPlan
    var roles: RecordingRoles
    var fps: Int
    var hdr: Bool
    /// Apple Log / Log 2: keep the camera's own colour tags.
    var log: Bool = false
    var hevc: Bool
    /// Bitrate the system recommends for the full camera frame (0 if none).
    var recommendedBitrate: Int
    var audioSettings: [String: Any]?
    var audioFormatHint: CMFormatDescription?
}

/// Writes the main and second recordings side by side with two AVAssetWriters
/// that start at the same timestamp and get the same audio, so the two files
/// line up frame for frame. Use from one serial queue only.
final class DualRecorder {
    enum State { case notStarted, writing, finishing, finished, failed }

    private let config: RecorderConfig
    private let mainWriter: AVAssetWriter
    private let secondWriter: AVAssetWriter
    private let mainVideo: AVAssetWriterInput
    private let secondVideo: AVAssetWriterInput
    private let mainAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let secondAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private var mainAudio: AVAssetWriterInput?
    private var secondAudio: AVAssetWriterInput?
    // Sound arrives on time while stabilized frames come up to ~1 s late, so
    // the writer may briefly not take more sound; hold it here, never drop it.
    private var mainAudioQueue: [CMSampleBuffer] = []
    private var secondAudioQueue: [CMSampleBuffer] = []

    private(set) var state: State = .notStarted
    private(set) var startTime: CMTime = .invalid
    /// Moment the user pressed stop. Audio after it is dropped; video stops
    /// at the first frame after it (stabilized frames arrive up to ~1 s late).
    var endTime: CMTime = .invalid
    private(set) var lastTime: CMTime = .invalid
    private(set) var droppedFrames = 0
    let mainURL: URL
    let secondURL: URL

    init(config: RecorderConfig, folder: URL) throws {
        self.config = config
        let stamp = Self.fileStamp()
        let mainName = config.roles.mainIsVertical ? "Vertical" : "Horizontal"
        let secondName = config.roles.mainIsVertical ? "Horizontal" : "Vertical"
        mainURL = folder.appendingPathComponent("DualCam_\(stamp)_\(mainName).mov")
        secondURL = folder.appendingPathComponent("DualCam_\(stamp)_\(secondName).mov")
        try? FileManager.default.removeItem(at: mainURL)
        try? FileManager.default.removeItem(at: secondURL)

        mainWriter = try AVAssetWriter(outputURL: mainURL, fileType: .mov)
        secondWriter = try AVAssetWriter(outputURL: secondURL, fileType: .mov)

        let rotation = CGAffineTransform(rotationAngle: CGFloat(config.roles.rotation) * .pi / 180)
        mainVideo = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(config, size: config.plan.mainOutput))
        secondVideo = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(config, size: config.plan.secondOutput))
        for input in [mainVideo, secondVideo] {
            input.expectsMediaDataInRealTime = true
            input.transform = rotation
        }
        mainAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: mainVideo, sourcePixelBufferAttributes: nil)
        secondAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: secondVideo, sourcePixelBufferAttributes: nil)

        guard mainWriter.canAdd(mainVideo), secondWriter.canAdd(secondVideo) else {
            throw RecorderError.cannotAddInput("video")
        }
        mainWriter.add(mainVideo)
        secondWriter.add(secondVideo)

        if let hint = config.audioFormatHint {
            let settings = config.audioSettings ?? Self.fallbackAudioSettings(hint)
            let a1 = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: hint)
            let a2 = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: hint)
            a1.expectsMediaDataInRealTime = true
            a2.expectsMediaDataInRealTime = true
            if mainWriter.canAdd(a1), secondWriter.canAdd(a2) {
                mainWriter.add(a1); secondWriter.add(a2)
                mainAudio = a1; secondAudio = a2
            }
        }
    }

    /// Starts both files at `time`, the moment the user pressed record (on
    /// the capture clock), so sound and picture both begin exactly there even
    /// when stabilized frames arrive late.
    func start(at time: CMTime) -> Bool {
        guard state == .notStarted else { return false }
        guard mainWriter.startWriting(), secondWriter.startWriting() else {
            state = .failed
            return false
        }
        mainWriter.startSession(atSourceTime: time)
        secondWriter.startSession(atSourceTime: time)
        startTime = time
        state = .writing
        return true
    }

    /// Appends one frame to both files (frames before the start are skipped).
    func appendVideo(main: CVPixelBuffer?, second: CVPixelBuffer?, at time: CMTime) {
        guard state == .writing, time >= startTime else { return }
        if mainWriter.status == .failed || secondWriter.status == .failed {
            state = .failed
            return
        }
        if let main {
            if mainVideo.isReadyForMoreMediaData { mainAdaptor.append(main, withPresentationTime: time) } else { droppedFrames += 1 }
        }
        if let second {
            if secondVideo.isReadyForMoreMediaData { secondAdaptor.append(second, withPresentationTime: time) } else { droppedFrames += 1 }
        }
        lastTime = time
        drainAudio()
    }

    func appendAudio(_ buffer: CMSampleBuffer) {
        guard state == .writing else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard t >= startTime else { return }
        if endTime.isValid && t > endTime { return }
        if mainAudio != nil { mainAudioQueue.append(buffer) }
        if secondAudio != nil { secondAudioQueue.append(buffer) }
        drainAudio()
    }

    private func drainAudio() {
        Self.drain(&mainAudioQueue, into: mainAudio)
        Self.drain(&secondAudioQueue, into: secondAudio)
    }

    private static func drain(_ queue: inout [CMSampleBuffer], into input: AVAssetWriterInput?) {
        guard let input else { queue.removeAll(); return }
        var sent = 0
        while sent < queue.count, input.isReadyForMoreMediaData {
            input.append(queue[sent])
            sent += 1
        }
        queue.removeFirst(sent)
        // ~8 s of sound at most; past that the writer is stuck anyway.
        if queue.count > 400 { queue.removeFirst(queue.count - 400) }
    }

    var duration: Double {
        guard startTime.isValid, lastTime.isValid else { return 0 }
        return (lastTime - startTime).seconds
    }

    /// Closes both files. Calls back on an arbitrary queue.
    func finish(_ done: @escaping (Result<RecordedPair, Error>) -> Void) {
        guard state == .writing, lastTime.isValid else {
            if state == .writing { state = .notStarted }   // no picture at all: discard
            let wasFailed = state == .failed
            state = .finished
            for w in [mainWriter, secondWriter] where w.status == .writing { w.cancelWriting() }
            try? FileManager.default.removeItem(at: mainURL)
            try? FileManager.default.removeItem(at: secondURL)
            let error: Error = wasFailed ? (mainWriter.error ?? secondWriter.error ?? RecorderError.writerFailed) : RecorderError.tooShort
            done(.failure(error))
            return
        }
        state = .finishing
        drainAudio()
        mainAudioQueue.removeAll(); secondAudioQueue.removeAll()
        [mainVideo, secondVideo].forEach { $0.markAsFinished() }
        [mainAudio, secondAudio].forEach { $0?.markAsFinished() }

        let group = DispatchGroup()
        group.enter(); mainWriter.finishWriting { group.leave() }
        group.enter(); secondWriter.finishWriting { group.leave() }
        let roles = config.roles, duration = self.duration
        group.notify(queue: .global(qos: .userInitiated)) { [self] in
            state = .finished
            if mainWriter.status == .completed, secondWriter.status == .completed {
                done(.success(RecordedPair(mainURL: mainURL, secondURL: secondURL, roles: roles, duration: duration)))
            } else {
                done(.failure(mainWriter.error ?? secondWriter.error ?? RecorderError.writerFailed))
            }
        }
    }

    // MARK: Settings

    static func videoSettings(_ c: RecorderConfig, size: PixelSize) -> [String: Any] {
        let hevc = c.hevc || c.hdr            // 10-bit HDR needs HEVC
        let bitrate: Int
        if c.recommendedBitrate > 0 {
            bitrate = scaledBitrate(base: c.recommendedBitrate, basePixels: c.plan.source.pixels, pixels: size.pixels)
        } else {
            bitrate = fallbackBitrate(size: size, fps: c.fps, hevc: hevc)
        }
        // Flat log pictures keep more fine detail for grading: give them more room.
        let rate = c.log ? bitrate * 3 / 2 : bitrate
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: rate,
            AVVideoExpectedSourceFrameRateKey: c.fps,
            AVVideoMaxKeyFrameIntervalKey: c.fps,
        ]
        if hevc {
            compression[AVVideoProfileLevelKey] = (c.hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String
        } else {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let color: [String: Any] = c.hdr ? [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ] : [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // Log has no standard tag here: the frames carry the camera's own
        // Apple Log tags, which the encoder copies when none are forced.
        if !c.log { settings[AVVideoColorPropertiesKey] = color }
        return settings
    }

    static func fallbackAudioSettings(_ hint: CMFormatDescription) -> [String: Any] {
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(hint)?.pointee
        let rate = asbd?.mSampleRate ?? 48_000
        let channels = Int(asbd?.mChannelsPerFrame ?? 1)
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels > 1 ? 256_000 : 128_000,
        ]
    }

    private static func fileStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }
}

enum RecorderError: LocalizedError, Equatable {
    case cannotAddInput(String)
    case writerFailed
    case tooShort
    case cancelled

    var errorDescription: String? {
        switch self {
        case .cannotAddInput(let what): return "Could not set up the \(what) recorder."
        case .writerFailed: return "Recording failed while writing the files."
        case .tooShort: return "Recording was too short."
        case .cancelled: return "Recording cancelled."
        }
    }
}
