import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics

/// Converts any photo (HEIC, PNG screenshot, JPEG) to an upright JPEG inside the server limits.
enum ImagePrep {
    enum PrepError: Error, LocalizedError {
        case unreadable, encodeFailed, tooLarge
        var errorDescription: String? {
            switch self {
            case .unreadable: return "This image could not be read."
            case .encodeFailed: return "This image could not be converted to JPEG."
            case .tooLarge: return "This image is still too large after downscaling."
            }
        }
    }

    /// Longest side sent to the Mac. Enough for small print on a full page.
    static let defaultMaxSide = 3200

    static func pixelSize(of data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return CGSize(width: w, height: h)
    }

    static func jpeg(from data: Data, limits: Limits, maxSide: Int = defaultMaxSide) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let size = pixelSize(of: data) else { throw PrepError.unreadable }
        // Longest side bound by maxSide and by the pixel budget.
        let aspect = max(size.width, size.height) / max(min(size.width, size.height), 1)
        let byPixels = Int((Double(limits.maxImagePixels) * Double(aspect)).squareRoot())
        var side = min(maxSide, byPixels, Int(max(size.width, size.height)))
        var quality: CGFloat = 0.85
        for _ in 0..<8 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw PrepError.unreadable }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw PrepError.encodeFailed
            }
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw PrepError.encodeFailed }
            if out.length <= limits.maxImageBytes && cg.width * cg.height <= limits.maxImagePixels {
                return out as Data
            }
            if quality > 0.6 { quality -= 0.1 } else { side = Int(Double(side) * 0.8) }
        }
        throw PrepError.tooLarge
    }
}
