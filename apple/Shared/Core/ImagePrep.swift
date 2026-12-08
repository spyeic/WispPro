import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
#if os(iOS)
import Vision
#endif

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

        func thumbnail(maxSide: Int) throws -> CGImage {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                throw PrepError.unreadable
            }
            return image
        }

        var image = try thumbnail(maxSide: side)
        #if os(iOS)
        let correction = (try? straighteningOrientation(for: image)) ?? .up
        image = rotated(image, by: correction)
        #endif

        var quality: CGFloat = 0.85
        for attempt in 0..<8 {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw PrepError.encodeFailed
            }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw PrepError.encodeFailed }
            if out.length <= limits.maxImageBytes && image.width * image.height <= limits.maxImagePixels {
                return out as Data
            }
            if quality > 0.6 {
                quality -= 0.1
            } else if attempt < 7 {
                side = Int(Double(side) * 0.8)
                image = try thumbnail(maxSide: side)
                #if os(iOS)
                image = rotated(image, by: correction)
                #endif
            }
        }
        throw PrepError.tooLarge
    }

    #if os(iOS)
    /// Accurate Vision recognizes text in any quarter turn and returns oriented line corners.
    /// Those corners let one OCR request score all four possible corrections.
    private static func straighteningOrientation(for image: CGImage) throws -> CGImagePropertyOrientation {
        let longestSide = max(image.width, image.height)
        let scale = min(1, 1000.0 / Double(longestSide))
        // A failed downscale is equivalent to having no orientation evidence.
        guard let sample = scale == 1 ? image : rasterize(
            image, width: max(1, Int(Double(image.width) * scale)), height: max(1, Int(Double(image.height) * scale))
        ) else { return .up }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans"]
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: sample, orientation: .up).perform([request])

        var scores: [CGImagePropertyOrientation: Double] = [:]
        var lines: [CGImagePropertyOrientation: Int] = [:]
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            // Count alphabetic characters (including Han characters). Axis ticks and
            // isolated math symbols should contribute little or no evidence.
            let letters = candidate.string.filter(\.isLetter).count
            guard letters >= 3 else { continue }
            let dx = (observation.bottomRight.x - observation.bottomLeft.x) * CGFloat(sample.width)
            let dy = (observation.bottomRight.y - observation.bottomLeft.y) * CGFloat(sample.height)
            let correction: CGImagePropertyOrientation
            if abs(dx) > 2 * abs(dy) {
                correction = dx > 0 ? .up : .down
            } else if abs(dy) > 2 * abs(dx) {
                correction = dy > 0 ? .right : .left
            } else {
                continue
            }
            scores[correction, default: 0] += Double(letters) * Double(candidate.confidence)
            lines[correction, default: 0] += 1
        }

        guard let best = scores.max(by: { $0.value < $1.value }), best.key != .up,
              lines[best.key, default: 0] >= 2, best.value >= 18 else { return .up }
        // Require a clear lead over every other correction, including leaving it upright.
        let runnerUp = scores.filter { $0.key != best.key }.values.max() ?? 0
        return best.value >= max(runnerUp + 12, runnerUp * 2) ? best.key : .up
    }

    private static func rotated(_ image: CGImage, by orientation: CGImagePropertyOrientation) -> CGImage {
        let width = image.width
        let height = image.height
        switch orientation {
        case .right:
            let transform = CGAffineTransform(translationX: 0, y: CGFloat(width)).rotated(by: -.pi / 2)
            return rasterize(image, width: height, height: width, transform: transform) ?? image
        case .down:
            let transform = CGAffineTransform(translationX: CGFloat(width), y: CGFloat(height)).rotated(by: .pi)
            return rasterize(image, width: width, height: height, transform: transform) ?? image
        case .left:
            let transform = CGAffineTransform(translationX: CGFloat(height), y: 0).rotated(by: .pi / 2)
            return rasterize(image, width: height, height: width, transform: transform) ?? image
        default:
            return image
        }
    }

    private static func rasterize(_ image: CGImage, width: Int, height: Int,
                                  transform: CGAffineTransform? = nil) -> CGImage? {
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        if let transform {
            context.concatenate(transform)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        } else {
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return context.makeImage()
    }
    #endif
}
