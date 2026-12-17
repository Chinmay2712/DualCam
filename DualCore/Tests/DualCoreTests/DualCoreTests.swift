import XCTest
@testable import DualCore

final class DualPlanTests: XCTestCase {
    func testStandard4KIsPassThroughWith1080pSecond() {
        let p = DualPlan(source: PixelSize(3840, 2160), main: .uhd4K)
        XCTAssertTrue(p.mainIsPassThrough)
        XCTAssertEqual(p.mainOutput, PixelSize(3840, 2160))
        XCTAssertEqual(p.secondCrop, PixelRect(x: 1312, y: 0, width: 1214, height: 2160))
        XCTAssertEqual(p.secondOutput, PixelSize(1080, 1920))
    }

    func testFullSensorGivesTallerSecond() {
        let p = DualPlan(source: PixelSize(4032, 3024), main: .uhd4K)
        XCTAssertFalse(p.mainIsPassThrough)
        XCTAssertEqual(p.mainCrop, PixelRect(x: 0, y: 378, width: 4032, height: 2268))
        XCTAssertEqual(p.mainOutput, PixelSize(3840, 2160))
        XCTAssertEqual(p.secondCrop.size, PixelSize(1700, 3024))
        XCTAssertEqual(p.secondOutput, PixelSize(1440, 2560))
    }

    func testHDMainFrom4KSource() {
        let p = DualPlan(source: PixelSize(3840, 2160), main: .hd1080)
        XCTAssertFalse(p.mainIsPassThrough)
        XCTAssertEqual(p.mainOutput, PixelSize(1920, 1080))
        XCTAssertEqual(p.secondOutput, PixelSize(1080, 1920))
    }

    func testSmallSourceNeverScalesUp() {
        let p = DualPlan(source: PixelSize(1920, 1080), main: .uhd4K)
        XCTAssertTrue(p.mainIsPassThrough)
        XCTAssertEqual(p.secondOutput, PixelSize(540, 960))
        XCTAssertLessThanOrEqual(p.secondOutput.height, p.secondCrop.height)
    }

    func testCropsAreEvenAndInside() {
        for src in [PixelSize(3840, 2160), PixelSize(4032, 3024), PixelSize(1920, 1440), PixelSize(1280, 720)] {
            for res in MainResolution.allCases {
                let p = DualPlan(source: src, main: res)
                for r in [p.mainCrop, p.secondCrop] {
                    XCTAssertEqual(r.width % 2, 0); XCTAssertEqual(r.height % 2, 0)
                    XCTAssertGreaterThanOrEqual(r.x, 0); XCTAssertGreaterThanOrEqual(r.y, 0)
                    XCTAssertLessThanOrEqual(r.x + r.width, src.width)
                    XCTAssertLessThanOrEqual(r.y + r.height, src.height)
                }
                XCTAssertEqual(p.mainOutput.width % 2, 0)
                XCTAssertEqual(p.secondOutput.width % 2, 0)
                XCTAssertGreaterThan(p.secondOutput.height, p.secondOutput.width, "second is tall in buffer space")
                XCTAssertGreaterThan(p.mainOutput.width, p.mainOutput.height, "main is wide in buffer space")
            }
        }
    }

    func testBitrateScaling() {
        let base = 50_000_000
        XCTAssertEqual(scaledBitrate(base: base, basePixels: 3840 * 2160, pixels: 3840 * 2160), base)
        let quarter = scaledBitrate(base: base, basePixels: 3840 * 2160, pixels: 1920 * 1080)
        XCTAssertGreaterThan(quarter, base / 4)
        XCTAssertLessThan(quarter, base / 2)
        XCTAssertEqual(scaledBitrate(base: 0, basePixels: 1, pixels: 1), 4_000_000)
    }
}

final class OrientationTests: XCTestCase {
    func testGravityToHold() {
        XCTAssertEqual(HoldOrientation.from(gravityX: 0, gravityY: -1, gravityZ: 0, previous: .landscapeLeft), .portrait)
        XCTAssertEqual(HoldOrientation.from(gravityX: -1, gravityY: 0, gravityZ: 0, previous: .portrait), .landscapeLeft)
        XCTAssertEqual(HoldOrientation.from(gravityX: 1, gravityY: 0, gravityZ: 0, previous: .portrait), .landscapeRight)
        XCTAssertEqual(HoldOrientation.from(gravityX: 0, gravityY: 1, gravityZ: 0, previous: .portrait), .upsideDown)
        // Flat on a table or on the 45° line: keep what we had.
        XCTAssertEqual(HoldOrientation.from(gravityX: 0, gravityY: 0, gravityZ: -1, previous: .landscapeRight), .landscapeRight)
        XCTAssertEqual(HoldOrientation.from(gravityX: -0.7, gravityY: -0.7, gravityZ: 0, previous: .portrait), .portrait)
    }

    func testBackCameraAngles() {
        XCTAssertEqual(HoldOrientation.portrait.captureAngle(portraitAngle: 90, isFrontCamera: false), 90)
        XCTAssertEqual(HoldOrientation.landscapeLeft.captureAngle(portraitAngle: 90, isFrontCamera: false), 0)
        XCTAssertEqual(HoldOrientation.landscapeRight.captureAngle(portraitAngle: 90, isFrontCamera: false), 180)
        XCTAssertEqual(HoldOrientation.upsideDown.captureAngle(portraitAngle: 90, isFrontCamera: false), 270)
    }

    func testFrontCameraTurnsTheOtherWay() {
        XCTAssertEqual(HoldOrientation.portrait.captureAngle(portraitAngle: 90, isFrontCamera: true), 90)
        XCTAssertEqual(HoldOrientation.landscapeLeft.captureAngle(portraitAngle: 90, isFrontCamera: true), 180)
        XCTAssertEqual(HoldOrientation.landscapeRight.captureAngle(portraitAngle: 90, isFrontCamera: true), 0)
    }

    func testRoles() {
        let upright = RecordingRoles(rotation: 90)
        XCTAssertTrue(upright.mainIsVertical)
        XCTAssertEqual(upright.displaySize(of: PixelSize(3840, 2160)), PixelSize(2160, 3840))
        XCTAssertFalse(RecordingRoles(rotation: 0).mainIsVertical)
    }
}

final class FormatChooserTests: XCTestCase {
    let formats = [
        FormatCandidate(index: 0, size: PixelSize(1920, 1080), minFPS: 1, maxFPS: 240, isTenBit: false, supportsHLG: false, stabilizationScore: 1, isBinned: true),
        FormatCandidate(index: 1, size: PixelSize(3840, 2160), minFPS: 1, maxFPS: 60, isTenBit: false, supportsHLG: false, stabilizationScore: 3, isBinned: false),
        FormatCandidate(index: 2, size: PixelSize(3840, 2160), minFPS: 1, maxFPS: 60, isTenBit: true, supportsHLG: true, stabilizationScore: 3, isBinned: false),
        FormatCandidate(index: 3, size: PixelSize(4032, 3024), minFPS: 1, maxFPS: 30, isTenBit: false, supportsHLG: false, stabilizationScore: 0, isBinned: false),
        FormatCandidate(index: 4, size: PixelSize(4224, 3168), minFPS: 1, maxFPS: 30, isTenBit: false, supportsHLG: false, stabilizationScore: 0, isBinned: false),
    ]

    func testStandardSDRAndHDR() {
        XCTAssertEqual(FormatChooser.choose(formats, fps: 30, hdr: false, sensor: .standard)?.index, 1)
        XCTAssertEqual(FormatChooser.choose(formats, fps: 60, hdr: true, sensor: .standard)?.index, 2)
    }

    func testFullSensorFallsBackWhenFpsTooHigh() {
        XCTAssertEqual(FormatChooser.choose(formats, fps: 30, hdr: false, sensor: .fullSensor)?.index, 3)
        let c = FormatChooser.choose(formats, fps: 60, hdr: false, sensor: .fullSensor)
        XCTAssertEqual(c?.index, 1)
        XCTAssertEqual(c?.sensorMode, .standard)
    }

    func testHDRFallsBackToSDR() {
        let c = FormatChooser.choose(formats, fps: 120, hdr: true, sensor: .standard)
        XCTAssertEqual(c?.index, 0)
        XCTAssertEqual(c?.hdr, false)
    }

    func testFrameRates() {
        XCTAssertEqual(FormatChooser.availableFrameRates(formats), [24, 25, 30, 60, 120])
        XCTAssertNil(FormatChooser.choose(formats, fps: 480, hdr: false, sensor: .standard))
    }
}

final class ManualExposureTests: XCTestCase {
    func testShutterListFor30fps() {
        let d = ShutterSpeeds.denominators(fps: 30, minSeconds: 1.0 / 20000, maxSeconds: 1)
        XCTAssertEqual(d.first, 30)              // never longer than one frame
        XCTAssertTrue(d.contains(60))            // 180° rule
        XCTAssertFalse(d.contains(25))
        XCTAssertEqual(d, d.sorted())
        XCTAssertEqual(d.last, 10000)
    }

    func testShutterListRespectsCameraLimits() {
        let d = ShutterSpeeds.denominators(fps: 24, minSeconds: 1.0 / 4000, maxSeconds: 1)
        XCTAssertEqual(d.first, 24)
        XCTAssertTrue(d.contains(48))
        XCTAssertEqual(d.last, 4000)
        XCTAssertEqual(ShutterSpeeds.denominators(fps: 120, minSeconds: 1.0 / 8000, maxSeconds: 1).first, 120)
    }

    func testLabelsAndISO() {
        XCTAssertEqual(ShutterSpeeds.label(seconds: 1.0 / 50), "1/50")
        XCTAssertEqual(ShutterSpeeds.compensatedISO(iso: 100, fromSeconds: 1.0 / 50, toSeconds: 1.0 / 100, minISO: 32, maxISO: 3200), 200, accuracy: 0.01)
        XCTAssertEqual(ShutterSpeeds.compensatedISO(iso: 3000, fromSeconds: 1.0 / 50, toSeconds: 1.0 / 1000, minISO: 32, maxISO: 3200), 3200)
    }

    func testWhiteBalancePresets() {
        XCTAssertNil(WhiteBalancePreset.auto.kelvin)
        XCTAssertEqual(WhiteBalancePreset.daylight.kelvin, 5500)
    }
}

final class ColorModeTests: XCTestCase {
    private func f(_ i: Int, tenBit: Bool, hlg: Bool = false, is422: Bool = false, log: Bool = false, log2: Bool = false) -> FormatCandidate {
        FormatCandidate(index: i, size: PixelSize(3840, 2160), minFPS: 1, maxFPS: 30, isTenBit: tenBit,
                        supportsHLG: hlg, stabilizationScore: 0, isBinned: false,
                        is422: is422, supportsLog: log, supportsLog2: log2)
    }

    func testLog2FallsBackStepByStep() {
        let sdr = f(0, tenBit: false), hlg = f(1, tenBit: true, hlg: true)
        let log = f(2, tenBit: true, is422: true, log: true)
        let log2 = f(3, tenBit: true, is422: true, log: true, log2: true)
        XCTAssertEqual(FormatChooser.choose([sdr, hlg, log, log2], fps: 30, color: .appleLog2, sensor: .standard)?.index, 3)
        XCTAssertEqual(FormatChooser.choose([sdr, hlg, log], fps: 30, color: .appleLog2, sensor: .standard)?.color, .appleLog)
        XCTAssertEqual(FormatChooser.choose([sdr, hlg], fps: 30, color: .appleLog2, sensor: .standard)?.color, .hlg)
        XCTAssertEqual(FormatChooser.choose([sdr], fps: 30, color: .appleLog2, sensor: .standard)?.color, .sdr)
    }

    func testHDRAndSDRSkip422Formats() {
        let hlg422 = f(0, tenBit: true, hlg: true, is422: true, log: true)
        let hlg = f(1, tenBit: true, hlg: true)
        XCTAssertEqual(FormatChooser.choose([hlg422, hlg], fps: 30, hdr: true, sensor: .standard)?.index, 1)
        XCTAssertEqual(FormatChooser.availableColorModes([hlg422, hlg], fps: 30), [.hlg, .appleLog])
    }

    func testLogPrefers420() {
        let a = f(0, tenBit: true, is422: true, log: true), b = f(1, tenBit: true, log: true)
        XCTAssertEqual(FormatChooser.choose([a, b], fps: 30, color: .appleLog, sensor: .standard)?.index, 1)
    }
}
