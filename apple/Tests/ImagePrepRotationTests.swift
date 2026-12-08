import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

final class ImagePrepRotationTests: XCTestCase {
    private let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
    private let context = CIContext()

    func testQuestionStemIsStraightenedFromEveryQuarterTurn() throws {
        try checkAllOrientations(of: sample("page1"), named: "page1")
    }

    func testGraphKeepsItsInputOrientationOrIsStraightened() throws {
        try checkAllOrientations(of: sample("page2"), named: "page2", mayKeepInput: true)
    }

    func testAnswerOptionsAreStraightenedFromEveryQuarterTurn() throws {
        try checkAllOrientations(of: sample("page3"), named: "page3")
    }

    @MainActor
    func testSimplifiedChineseIsStraightenedFromEveryQuarterTurn() throws {
        let size = CGSize(width: 1000, height: 800)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            UIColor.white.setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 43),
                                                            .foregroundColor: UIColor.black]
            let lines = ["请写出你的解题过程，并说明理由。", "下面哪一个选项最符合题目的要求？", "阅读材料，完成后面的三个小题。"]
            for (index, line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: 40, y: 120 + index * 132), withAttributes: attributes)
            }
        }
        try checkAllOrientations(of: XCTUnwrap(image.cgImage), named: "Simplified Chinese")
    }

    func testStraightenedImageFitsByteAndPixelLimits() throws {
        let reference = try variants(of: sample("page1"))
        let input = try png(from: reference[1])
        var limits = Limits.fallback
        limits.maxImageBytes = 30_000
        limits.maxImagePixels = 1_000_000

        let jpeg = try ImagePrep.jpeg(from: input, limits: limits)
        let output = try decoded(jpeg)
        XCTAssertLessThanOrEqual(jpeg.count, limits.maxImageBytes)
        XCTAssertLessThanOrEqual(output.width * output.height, limits.maxImagePixels)
        XCTAssertEqual(try closestOrientation(to: output, among: reference), 0)
    }

    private func checkAllOrientations(of upright: CGImage, named page: String, mayKeepInput: Bool = false) throws {
        let reference = try variants(of: upright)
        for (index, rotated) in reference.enumerated() {
            let input = try png(from: rotated)
            let jpeg = try ImagePrep.jpeg(from: input, limits: .fallback)
            let output = try decoded(jpeg)
            let result = try closestOrientation(to: output, among: reference)
            XCTAssertTrue(result == 0 || (mayKeepInput && result == index),
                          "\(page) entered at \(90 * index)° clockwise and came back at \(90 * result)°")
        }
    }

    private func sample(_ page: String) throws -> CGImage {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: page, withExtension: "jpg",
                                                          subdirectory: "SamplePhotos"))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200
        ] as CFDictionary))
    }

    private func variants(of upright: CGImage) throws -> [CGImage] {
        try orientations.map {
            let rotated = CIImage(cgImage: upright).oriented($0)
            return try XCTUnwrap(context.createCGImage(rotated, from: rotated.extent))
        }
    }

    private func png(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertNil(properties?[kCGImagePropertyOrientation])
        return data as Data
    }

    private func decoded(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    // Compare the output against all four reference rasters. This checks 180° turns
    // independently of Vision and allows for the JPEG encoder's pixel changes.
    private func closestOrientation(to image: CGImage, among reference: [CGImage]) throws -> Int {
        let output = try signature(of: image)
        let candidates = try reference.enumerated().compactMap { index, candidate -> (index: Int, distance: Double)? in
            guard (candidate.width > candidate.height) == (image.width > image.height) else { return nil }
            let expected = try signature(of: candidate)
            let sum = zip(output, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            return (index, Double(sum) / Double(output.count))
        }.sorted { $0.distance < $1.distance }
        let closest = try XCTUnwrap(candidates.first)
        XCTAssertLessThan(closest.distance, 6, "Output should match a reference within about 2% average luminance")
        XCTAssertGreaterThan(candidates[1].distance - closest.distance, 1, "The matching reference should be unique")
        return closest.index
    }

    private func signature(of image: CGImage) throws -> [UInt8] {
        let side = 64
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                            bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: pixels, count: side * side))
    }
}
