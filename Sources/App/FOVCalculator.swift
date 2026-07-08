import Foundation
import ImageIO

/// Calculates horizontal field of view from image EXIF data
struct FOVCalculator {
    
    static func calculateImageHorizontalFOV(_ data: Data) -> Double? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let exifDict = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let focalLength = exifDict[kCGImagePropertyExifFocalLength] as? Double,
              let focalLenIn35mm = exifDict[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double,
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Double,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Double else {
            return nil
        }
        
        let cropFactor = focalLenIn35mm / focalLength
        let sensorDiagonal = 43.27 / cropFactor
        let aspectRatio = pixelWidth / pixelHeight
        let sensorWidth = sensorDiagonal * sqrt((aspectRatio * aspectRatio) / (aspectRatio * aspectRatio + 1))
        let horizontalFOV = 2 * atan(sensorWidth / (2 * focalLength)) * (180 / .pi)
        
        return round(horizontalFOV * 100) / 100
    }
}
