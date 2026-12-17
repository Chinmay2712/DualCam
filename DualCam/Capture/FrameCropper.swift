import CoreVideo
import DualCore
import VideoToolbox

/// Cuts a rectangle out of a camera buffer and scales it into a new buffer on
/// the GPU (VideoToolbox), keeping the pixel format, so 10-bit HDR stays
/// 10-bit and colours are not converted.
final class FrameCropper {
    private var session: VTPixelTransferSession?

    init() {
        var s: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &s)
        if let s {
            VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode,
                                 value: kVTScalingMode_CropSourceToCleanAperture)
            VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_DownsamplingMode,
                                 value: kVTDownsamplingMode_Average)
        }
        session = s
    }

    deinit {
        if let session { VTPixelTransferSessionInvalidate(session) }
    }

    /// Crops `rect` (buffer pixels) out of `source` and scales it to the pool's size.
    func render(_ source: CVPixelBuffer, crop rect: PixelRect, from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        guard let session else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let dest = out else { return nil }

        let w = Double(CVPixelBufferGetWidth(source)), h = Double(CVPixelBufferGetHeight(source))
        // Clean-aperture offsets are measured from the centre of the image.
        let aperture: [String: Any] = [
            kCVImageBufferCleanApertureWidthKey as String: rect.width,
            kCVImageBufferCleanApertureHeightKey as String: rect.height,
            kCVImageBufferCleanApertureHorizontalOffsetKey as String: Double(rect.x) + Double(rect.width) / 2 - w / 2,
            kCVImageBufferCleanApertureVerticalOffsetKey as String: Double(rect.y) + Double(rect.height) / 2 - h / 2,
        ]
        let key = kCVImageBufferCleanApertureKey
        let previous = CVBufferCopyAttachment(source, key, nil)
        CVBufferSetAttachment(source, key, aperture as CFDictionary, .shouldNotPropagate)
        let status = VTPixelTransferSessionTransferImage(session, from: source, to: dest)
        if let previous {
            CVBufferSetAttachment(source, key, previous, .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(source, key)
        }
        guard status == noErr else { return nil }

        // Carry colour tags (HLG / BT.709 etc.) over to the new buffer.
        CVBufferPropagateAttachments(source, dest)
        CVBufferRemoveAttachment(dest, key)
        return dest
    }

    static func makePool(size: PixelSize, pixelFormat: OSType, minimumCount: Int = 6) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: minimumCount]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &pool)
        return pool
    }
}
