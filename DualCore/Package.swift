// swift-tools-version:5.9
import PackageDescription

// Pure-Swift logic for DualCam: how the camera frame is cut into the two
// recordings, output sizes, bitrates and orientation. No UIKit or AVFoundation,
// so it is tested with `swift test` on the CI Mac.
let package = Package(
    name: "DualCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DualCore", targets: ["DualCore"]),
    ],
    targets: [
        .target(name: "DualCore"),
        .testTarget(name: "DualCoreTests", dependencies: ["DualCore"]),
    ]
)
