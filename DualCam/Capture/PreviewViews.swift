import AVFoundation
import SwiftUI
import UIKit

/// Live camera preview for the main (full-quality) recording. Shown in a 9:16
/// frame with aspect-fill, it shows exactly the main recording's framing in
/// both sensor modes.
final class MainPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    /// Tap: focus + exposure at a point. Long press: AE/AF lock. Pinch: zoom.
    var onTap: ((CGPoint) -> Void)?
    var onLongPress: ((CGPoint) -> Void)?
    var onPinch: ((CGFloat, Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer.videoGravity = .resizeAspectFill
        backgroundColor = .black
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let long = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        long.minimumPressDuration = 0.6
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        tap.require(toFail: long)
        [tap, long, pinch].forEach(addGestureRecognizer)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ g: UITapGestureRecognizer) { onTap?(g.location(in: self)) }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        if g.state == .began { onLongPress?(g.location(in: self)) }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began, .changed: onPinch?(g.scale, false)
        default: onPinch?(g.scale, true)
        }
    }
}

/// Shows the second recording's actual frames (the cropped, scaled buffers
/// that go into the file), rotated upright for the portrait screen.
final class SecondPreviewView: UIView, FrameSink {
    private final class DisplayView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }

    private let display: DisplayView
    // Used from the camera's data queue (see show(_:at:)).
    nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer
    nonisolated(unsafe) private var formatDescription: CMVideoFormatDescription?
    private var angle: CGFloat = 90
    private var mirrored = false
    /// Preferred source: a second live preview of the camera, cut to the
    /// horizontal frame. Same low-latency path as the big preview.
    private(set) var liveLayer: AVCaptureVideoPreviewLayer?
    /// Camera frame size (landscape), to cut the live view like the recording.
    private var sourceSize = CGSize(width: 16, height: 9)

    override init(frame: CGRect) {
        let d = DisplayView()
        display = d
        renderer = d.displayLayer.sampleBufferRenderer
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        display.displayLayer.videoGravity = .resizeAspectFill
        display.displayLayer.preventsDisplaySleepDuringVideoPlayback = false
        addSubview(display)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `angle`: clockwise rotation that makes the camera buffer upright on a
    /// portrait screen. `mirrored`: front camera, flip like a mirror.
    func setOrientation(angle: CGFloat, mirrored: Bool) {
        self.angle = angle
        self.mirrored = mirrored
        setNeedsLayout()
    }

    /// Tries to show a second live view of `session` here. Returns false if
    /// iOS gives it no camera connection (then the frame feed is used).
    func attachLive(to session: AVCaptureSession) -> Bool {
        let live = AVCaptureVideoPreviewLayer(session: session)
        live.videoGravity = .resizeAspectFill
        guard let c = live.connection, c.isEnabled else {
            live.session = nil
            return false
        }
        layer.addSublayer(live)
        liveLayer = live
        display.isHidden = true
        setNeedsLayout()
        return true
    }

    func detachLive() {
        liveLayer?.session = nil
        liveLayer?.removeFromSuperlayer()
        liveLayer = nil
        display.isHidden = false
        setNeedsLayout()
    }

    func setSourceSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != sourceSize else { return }
        sourceSize = size
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let live = liveLayer {
            // The whole upright camera frame at window width; the window's
            // height then shows exactly the horizontal recording's cut.
            let tall = bounds.width * max(sourceSize.width, sourceSize.height) / min(sourceSize.width, sourceSize.height)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            live.frame = CGRect(x: 0, y: (bounds.height - tall) / 2, width: bounds.width, height: tall)
            CATransaction.commit()
        }
        let quarter = Int(angle.rounded()) % 180 != 0
        display.transform = .identity
        display.bounds = quarter
            ? CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            : CGRect(origin: .zero, size: bounds.size)
        display.center = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CGAffineTransform(rotationAngle: angle * .pi / 180)
        if mirrored { t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
        display.transform = t
    }

    /// Called on the camera's data queue.
    nonisolated func show(_ buffer: CVPixelBuffer, at time: CMTime) {
        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: buffer) {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &fd)
            formatDescription = fd
        }
        guard let fd = formatDescription else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: fd, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }
}

struct MainPreview: UIViewRepresentable {
    let view: MainPreviewView
    func makeUIView(context: Context) -> MainPreviewView { view }
    func updateUIView(_ uiView: MainPreviewView, context: Context) {}
}

struct SecondPreview: UIViewRepresentable {
    let view: SecondPreviewView
    func makeUIView(context: Context) -> SecondPreviewView { view }
    func updateUIView(_ uiView: SecondPreviewView, context: Context) {}
}
