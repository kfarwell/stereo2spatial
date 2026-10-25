import Foundation
import ImageIO

/// Guards against decompression bombs: a small, highly compressed image (e.g. a
/// 30000x30000 PNG) can decode into gigabytes of pixels. The pixel dimensions
/// live in the image header, so they can be read without decoding the full
/// image, letting oversized inputs be rejected before any large allocation.
enum ImageLimits {
    /// Max decoded pixels (width × height) accepted for an input image.
    /// 50 MP allows generous real photos while rejecting decompression bombs.
    static let maxPixels = 50_000_000

    enum ImageLimitError: Error, LocalizedError {
        case tooLarge
        var errorDescription: String? { "image dimensions exceed the allowed limit" }
    }

    /// Reads the primary image's pixel count from its header, or nil if the data
    /// isn't a readable image (those fail later during the actual decode).
    static func primaryPixelCount(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        // Crafted headers can report dimensions whose product overflows Int.
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? Int.max : pixels
    }

    /// Throws if the image's primary dimensions exceed `maxPixels`.
    static func ensureWithinLimit(_ data: Data) throws {
        if let pixels = primaryPixelCount(of: data), pixels > maxPixels {
            throw ImageLimitError.tooLarge
        }
    }

    /// Throws if `width * height` exceeds `maxPixels` (or overflows). Bounds
    /// pixel-buffer allocations for images that skip the primary-upload check:
    /// embedded XMP payloads, container members, GIF frames.
    static func ensureWithinLimit(width: Int, height: Int) throws {
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        if overflow || pixels > maxPixels {
            throw ImageLimitError.tooLarge
        }
    }
}
