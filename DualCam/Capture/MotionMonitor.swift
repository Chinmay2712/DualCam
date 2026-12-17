import CoreMotion
import DualCore
import Foundation

/// Tracks how the phone is held (the UI itself stays portrait), so recordings
/// get the right rotation and the icons can turn, even with rotation lock on.
final class MotionMonitor {
    private let manager = CMMotionManager()
    private(set) var orientation: HoldOrientation = .portrait
    var onChange: ((HoldOrientation) -> Void)?

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 15
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let g = motion?.gravity else { return }
            let next = HoldOrientation.from(gravityX: g.x, gravityY: g.y, gravityZ: g.z, previous: self.orientation)
            if next != self.orientation {
                self.orientation = next
                self.onChange?(next)
            }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}
