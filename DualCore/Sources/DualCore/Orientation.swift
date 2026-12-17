import Foundation

/// How the phone is physically held. The app's UI stays portrait, like the
/// Camera app, so this comes from the motion sensors, not from UIKit (which
/// also keeps working when the user has rotation lock on).
public enum HoldOrientation: String, Sendable {
    case portrait
    /// Top of the phone points left (rotated counter-clockwise).
    case landscapeLeft
    /// Top of the phone points right (rotated clockwise).
    case landscapeRight
    case upsideDown

    /// Clockwise angle the on-screen icons must turn to stay upright.
    public var iconRotation: Double {
        switch self {
        case .portrait: return 0
        case .landscapeLeft: return 90
        case .landscapeRight: return -90
        case .upsideDown: return 180
        }
    }

    public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }

    /// From the device-motion gravity vector (x right, y up, z out of the
    /// screen; portrait upright is (0, -1, 0)). Keeps `previous` when the phone
    /// lies flat or sits near a 45° boundary, so it does not flicker.
    public static func from(gravityX x: Double, gravityY y: Double, gravityZ z: Double,
                            previous: HoldOrientation) -> HoldOrientation {
        if abs(z) > 0.8 { return previous }
        let threshold = 0.6
        if y < -threshold && abs(y) > abs(x) { return .portrait }
        if y > threshold && abs(y) > abs(x) { return .upsideDown }
        // Top to the left: the device's +x axis points up, so gravity is -x.
        if x < -threshold && abs(x) > abs(y) { return .landscapeLeft }
        if x > threshold && abs(x) > abs(y) { return .landscapeRight }
        return previous
    }

    /// Clockwise rotation (0/90/180/270) to tag a recording with so it plays
    /// upright. `portraitAngle` is the camera's rotation for an upright phone
    /// (90 for iPhone cameras, from AVCaptureDevice.RotationCoordinator).
    ///
    /// Turning the phone rolls the back camera one way and the front camera
    /// (which faces the other way) the opposite way.
    public func captureAngle(portraitAngle: Int, isFrontCamera: Bool) -> Int {
        let turn: Int
        switch self {
        case .portrait: turn = 0
        case .landscapeLeft: turn = -90
        case .landscapeRight: turn = 90
        case .upsideDown: turn = 180
        }
        let angle = portraitAngle + (isFrontCamera ? -turn : turn)
        return ((angle % 360) + 360) % 360
    }
}

/// Which way each file plays, decided when recording starts.
public struct RecordingRoles: Equatable, Sendable {
    /// Clockwise rotation written into both files.
    public let rotation: Int
    /// The main (full-quality) recording plays as a vertical video.
    public var mainIsVertical: Bool { rotation == 90 || rotation == 270 }

    public init(rotation: Int) { self.rotation = rotation }

    /// Display size of a buffer-space output once the rotation is applied.
    public func displaySize(of buffer: PixelSize) -> PixelSize {
        mainIsVertical ? PixelSize(buffer.height, buffer.width) : buffer
    }
}
