import Foundation

/// Width × height in pixels.
public struct PixelSize: Equatable, Hashable, CustomStringConvertible, Sendable {
    public var width: Int
    public var height: Int
    public init(_ width: Int, _ height: Int) { self.width = width; self.height = height }
    public var pixels: Int { width * height }
    public var longEdge: Int { max(width, height) }
    public var shortEdge: Int { min(width, height) }
    public var description: String { "\(width)×\(height)" }
}

/// A rectangle in camera-buffer pixels.
public struct PixelRect: Equatable, CustomStringConvertible, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var size: PixelSize { PixelSize(width, height) }
    public var description: String { "\(width)×\(height) @ (\(x),\(y))" }
}

/// Resolution chosen for the main (full-quality) recording.
public enum MainResolution: String, CaseIterable, Codable, Sendable {
    case uhd4K = "4K"
    case hd1080 = "HD"

    /// Long edge of the 16:9 output.
    public var longEdge: Int { self == .uhd4K ? 3840 : 1920 }
}

/// How the camera frame is cut into the two recordings.
///
/// Everything here is in *buffer space*: the camera delivers landscape buffers
/// whose long side runs along the phone's long side. The **main** recording is
/// a 16:9 cut whose long side follows the buffer's width, so it gets the full
/// sensor quality. The **second** recording is a 9:16 cut (tall in buffer
/// space) whose long side follows the buffer's height.
///
/// Holding the phone upright, the buffer's width is vertical in the world, so
/// main = the vertical video and second = the horizontal video. Holding it
/// sideways swaps the roles; the file's rotation tag sorts that out.
public struct DualPlan: Equatable, CustomStringConvertible, Sendable {
    public let source: PixelSize
    public let mainCrop: PixelRect
    public let mainOutput: PixelSize
    public let secondCrop: PixelRect
    public let secondOutput: PixelSize

    /// The main recording is the camera buffer itself: no copy needed.
    public var mainIsPassThrough: Bool {
        mainCrop == PixelRect(x: 0, y: 0, width: source.width, height: source.height) && mainOutput == source
    }

    public var description: String {
        "source \(source): main \(mainCrop) → \(mainOutput), second \(secondCrop) → \(secondOutput)"
    }

    /// Standard 16:9 sizes (landscape) the second recording may be scaled to,
    /// largest first. It is never scaled up.
    static let standardSizes: [PixelSize] = [
        PixelSize(3840, 2160), PixelSize(2560, 1440), PixelSize(1920, 1080),
        PixelSize(1280, 720), PixelSize(960, 540),
    ]

    public init(source: PixelSize, main: MainResolution) {
        precondition(source.width >= source.height, "camera buffers are landscape")
        self.source = source

        // Main: largest centred 16:9 rect, long side along the buffer width.
        let mainSize: PixelSize
        if source.width * 9 >= source.height * 16 {
            mainSize = PixelSize(Self.even(source.height * 16 / 9), Self.even(source.height))
        } else {
            mainSize = PixelSize(Self.even(source.width), Self.even(source.width * 9 / 16))
        }
        mainCrop = Self.centred(mainSize, in: source)
        if mainSize.width > main.longEdge {
            mainOutput = PixelSize(main.longEdge, main.longEdge * 9 / 16)
        } else {
            mainOutput = mainSize
        }

        // Second: largest centred 9:16 rect, long side along the buffer height.
        let secondSize = PixelSize(Self.even(source.height * 9 / 16), Self.even(source.height))
        secondCrop = Self.centred(secondSize, in: source)
        // Never larger than the main recording, never scaled up.
        let cap = min(secondSize.height, mainOutput.width)
        if let std = Self.standardSizes.first(where: { $0.width <= cap }) {
            // Standard sizes are landscape; in buffer space the second cut is tall.
            secondOutput = PixelSize(std.height, std.width)
        } else {
            secondOutput = secondSize
        }
    }

    static func even(_ v: Int) -> Int { v & ~1 }

    static func centred(_ size: PixelSize, in source: PixelSize) -> PixelRect {
        PixelRect(x: even((source.width - size.width) / 2), y: even((source.height - size.height) / 2),
                  width: size.width, height: size.height)
    }
}

/// Encoder bitrate for an output, scaled from the bitrate the system
/// recommends for the full camera frame. Smaller frames get relatively more
/// bits per pixel (square-root-ish falloff), as the system camera does.
public func scaledBitrate(base: Int, basePixels: Int, pixels: Int, minimum: Int = 4_000_000) -> Int {
    guard base > 0, basePixels > 0, pixels > 0 else { return minimum }
    let ratio = Double(pixels) / Double(basePixels)
    let scaled = Double(base) * pow(ratio, 0.75)
    return max(minimum, Int(scaled.rounded()))
}

/// Fallback bitrate when the system gives no recommendation (HEVC ≈ 0.09 bits
/// per pixel per frame, H.264 ≈ 1.6× that).
public func fallbackBitrate(size: PixelSize, fps: Int, hevc: Bool) -> Int {
    let bpp = hevc ? 0.09 : 0.145
    return max(4_000_000, Int(Double(size.pixels) * Double(fps) * bpp))
}
