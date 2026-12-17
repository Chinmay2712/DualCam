import Foundation

/// What the camera's sensor area is used as.
public enum SensorMode: String, CaseIterable, Codable, Sendable {
    /// Standard 16:9 video format, exactly what the Camera app records.
    case standard = "16:9"
    /// Full 4:3 sensor ("open gate"): the main recording is the same, but the
    /// second recording gets a much taller cut (≈1440p instead of 1080p).
    case fullSensor = "4:3"
}

/// A camera format reduced to what the chooser needs (built from
/// AVCaptureDevice.Format in the app).
public struct FormatCandidate: Equatable, Sendable {
    public var index: Int
    public var size: PixelSize
    public var minFPS: Double
    public var maxFPS: Double
    public var isTenBit: Bool
    public var supportsHLG: Bool
    /// Number of stabilization modes beyond "off"/"standard" it supports.
    public var stabilizationScore: Int
    public var isBinned: Bool

    public init(index: Int, size: PixelSize, minFPS: Double, maxFPS: Double, isTenBit: Bool,
                supportsHLG: Bool, stabilizationScore: Int, isBinned: Bool) {
        self.index = index; self.size = size; self.minFPS = minFPS; self.maxFPS = maxFPS
        self.isTenBit = isTenBit; self.supportsHLG = supportsHLG
        self.stabilizationScore = stabilizationScore; self.isBinned = isBinned
    }

    var is16x9: Bool { abs(size.width * 9 - size.height * 16) <= size.height / 50 }
    var is4x3: Bool { abs(size.width * 3 - size.height * 4) <= size.height / 50 }
}

public struct FormatChoice: Equatable, Sendable {
    public var index: Int
    public var size: PixelSize
    public var hdr: Bool
    public var sensorMode: SensorMode
}

public enum FormatChooser {
    /// Picks the best format for the request, falling back step by step:
    /// full sensor → standard 16:9, then HDR → SDR. nil if nothing can run at `fps`.
    public static func choose(_ formats: [FormatCandidate], fps: Int, hdr: Bool,
                              sensor: SensorMode) -> FormatChoice? {
        let sensors: [SensorMode] = sensor == .fullSensor ? [.fullSensor, .standard] : [.standard]
        let hdrs: [Bool] = hdr ? [true, false] : [false]
        for h in hdrs {
            for s in sensors {
                if let f = best(formats, fps: fps, hdr: h, sensor: s) {
                    return FormatChoice(index: f.index, size: f.size, hdr: h, sensorMode: s)
                }
            }
        }
        return nil
    }

    /// Frame rates (from `wanted`) that some format can record at.
    public static func availableFrameRates(_ formats: [FormatCandidate], wanted: [Int] = [24, 25, 30, 60, 120]) -> [Int] {
        wanted.filter { fps in
            formats.contains { $0.minFPS <= Double(fps) + 0.01 && $0.maxFPS >= Double(fps) - 0.01 && ($0.is16x9 || $0.is4x3) }
        }
    }

    static func best(_ formats: [FormatCandidate], fps: Int, hdr: Bool, sensor: SensorMode) -> FormatCandidate? {
        let maxWidth = sensor == .standard ? 3840 : 4032
        let ok = formats.filter { f in
            guard f.minFPS <= Double(fps) + 0.01, f.maxFPS >= Double(fps) - 0.01 else { return false }
            guard f.size.width <= maxWidth else { return false }
            guard sensor == .standard ? f.is16x9 : f.is4x3 else { return false }
            return hdr ? (f.isTenBit && f.supportsHLG) : !f.isTenBit
        }
        return ok.max { a, b in
            if a.size.pixels != b.size.pixels { return a.size.pixels < b.size.pixels }
            if a.stabilizationScore != b.stabilizationScore { return a.stabilizationScore < b.stabilizationScore }
            if a.isBinned != b.isBinned { return a.isBinned }      // prefer not binned
            return a.index > b.index                               // earlier listed wins ties
        }
    }
}
