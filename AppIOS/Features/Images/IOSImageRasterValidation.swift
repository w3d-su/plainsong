import Foundation
import ImageIO

/// Signatures select the policy; bounded thumbnail decoding proves this is a complete
/// image payload without allocating full-resolution RGBA buffers (prevents decompression bombs).
enum IOSImageRasterValidation {
    /// Rejects images above 64 megapixels (e.g. decompression bombs) before decoding pixels.
    static let maximumPixelCount: Int64 = 64_000_000
    static let maximumSidePixels = 16384

    static func hasSafeDimensions(_ source: CGImageSource) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              width <= maximumSidePixels, height <= maximumSidePixels
        else { return false }
        return Int64(width) * Int64(height) <= maximumPixelCount
    }

    static func isCompleteImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              hasSafeDimensions(source)
        else { return false }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 16,
            kCGImageSourceShouldCache: false,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return false }
        return thumbnail.width > 0 && thumbnail.height > 0
    }
}
