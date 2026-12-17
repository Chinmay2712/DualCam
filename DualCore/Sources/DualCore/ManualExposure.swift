import Foundation

/// Shutter speeds offered for video, as fractions of a second (1/x).
public enum ShutterSpeeds {
    /// Common speeds plus the frame rate itself and the 180° rule (1/(2·fps)),
    /// limited to what the camera can do and to at most one frame long.
    /// Returned as denominators, slowest first (30, 48, 50, 60, …).
    public static func denominators(fps: Int, minSeconds: Double, maxSeconds: Double) -> [Int] {
        let standard = [25, 30, 40, 48, 50, 60, 80, 100, 120, 125, 160, 200, 240, 250, 320, 400, 500,
                        640, 800, 1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000]
        let longest = min(maxSeconds, 1 / Double(max(fps, 1)))
        let all = Set(standard + [fps, 2 * fps])
        return all
            .filter { d in
                let s = 1 / Double(d)
                return s <= longest + 1e-9 && s >= minSeconds - 1e-9
            }
            .sorted()
    }

    /// "1/50", "1/8000".
    public static func label(seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        return "1/\(Int((1 / seconds).rounded()))"
    }

    /// ISO that keeps the picture equally bright when the shutter changes
    /// from `fromSeconds` to `toSeconds`, clamped to the camera's range.
    public static func compensatedISO(iso: Float, fromSeconds: Double, toSeconds: Double,
                                      minISO: Float, maxISO: Float) -> Float {
        guard fromSeconds > 0, toSeconds > 0 else { return min(max(iso, minISO), maxISO) }
        let wanted = iso * Float(fromSeconds / toSeconds)
        return min(max(wanted, minISO), maxISO)
    }
}

/// White-balance presets (Kelvin), like the ones in pro camera apps.
public enum WhiteBalancePreset: String, CaseIterable, Sendable {
    case auto, tungsten, fluorescent, daylight, cloudy, shade

    public var kelvin: Float? {
        switch self {
        case .auto: return nil
        case .tungsten: return 3200
        case .fluorescent: return 4000
        case .daylight: return 5500
        case .cloudy: return 6500
        case .shade: return 7500
        }
    }

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .tungsten: return "Tungsten"
        case .fluorescent: return "Fluor."
        case .daylight: return "Daylight"
        case .cloudy: return "Cloudy"
        case .shade: return "Shade"
        }
    }
}
