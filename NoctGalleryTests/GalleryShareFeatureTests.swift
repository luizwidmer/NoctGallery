import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import UIKit
import XCTest
@testable import NoctGallery

final class GalleryShareFeatureTests: XCTestCase {
    func testFaceTrackingReviewTargetsTheOriginalCoverAndFrameAcrossRetries() {
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.3)
        let text = GalleryRedaction(rect: rect, detectionKind: .text)
        let first = GalleryRedaction(rect: rect, referenceTime: 1, detectionKind: .face, isOval: true)
        let second = GalleryRedaction(rect: rect, referenceTime: 3.5, detectionKind: .face, isOval: true)
        let third = GalleryRedaction(rect: rect, referenceTime: 10, detectionKind: .face, isOval: true)
        let covers = [text, first, second, third]
        var review = GalleryFaceTrackingReview()
        review.record([first, second, third], tracked: [first.id], start: 0, end: 10)
        XCTAssertEqual(review.targets(in: covers, duration: 10), [
            .init(id: second.id, number: 2, time: 3.5), .init(id: third.id, number: 3, time: 9.999)
        ])

        var otherItem = GalleryFaceTrackingReview()
        otherItem.record([first], tracked: [], start: 0, end: 10)
        XCTAssertEqual(otherItem.targets(in: [first], duration: 10).map(\.id), [first.id])
        review.record([second], tracked: [second.id], start: 0, end: 10)
        XCTAssertEqual(review.targets(in: covers, duration: 10).map(\.id), [third.id])
        var adjustedThird = third
        adjustedThird.rect.origin.x += 0.1
        XCTAssertTrue(review.discardEdited(in: [text, first, second, adjustedThird]))
        XCTAssertTrue(review.isEmpty)
        XCTAssertFalse(otherItem.isEmpty)
        XCTAssertFalse(otherItem.clearIfTrimChanged(start: 0, end: 10))
        XCTAssertTrue(otherItem.clearIfTrimChanged(start: 0.5, end: 10))
        XCTAssertTrue(otherItem.isEmpty)
    }

    @MainActor
    func testTextSuggestionsAreBoundedAndUpright() async throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480), format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            "SAMPLE 1234".draw(at: CGPoint(x: 70, y: 60), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 48), .foregroundColor: UIColor.black])
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let boxes = try await Task.detached { try GalleryRedactionSuggestions.detect(in: cgImage) }.value
        XCTAssertFalse(boxes.isEmpty)
        XCTAssertLessThanOrEqual(boxes.count, 100)
        XCTAssertTrue(boxes.allSatisfy(\.isValid))
        XCTAssertTrue(boxes.contains { $0.rect.minY < 0.3 && $0.rect.maxY < 0.5 })
    }
    func testRedactionIsBurnedIntoUprightExportAndMetadataInspectorReadsOutput() async throws {
        let original = try whiteImage()
        var configuration = ImageSanitizer.Configuration()
        configuration.outputFormat = .png
        let edited = try ImageSanitizer().sanitize(original, configuration: configuration, edits: .init(
            redactions: [.init(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.25))]))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(edited.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let blurred = try pixel(image, x: 10, y: 5)
        XCTAssertGreaterThan(blurred, 60, "Blur must replace detail without a black rectangle")
        XCTAssertLessThan(blurred, 220)
        XCTAssertLessThan(abs(Int(blurred) - Int(try pixel(image, x: 11, y: 5))), 15, "High-frequency detail must be smoothed")
        XCTAssertGreaterThan(try pixel(image, x: 10, y: 70), 245, "Bottom-left pixels must stay white")
        XCTAssertGreaterThan(try pixel(image, x: 75, y: 5), 245)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try edited.data.write(to: url)
        let inspection = try await GalleryExportInspection.inspect(url: url, kind: .photo)
        XCTAssertEqual(inspection.width, 100)
        XCTAssertEqual(inspection.height, 80)
        XCTAssertEqual(inspection.byteCount, edited.data.count)
        XCTAssertFalse(inspection.fields.contains { $0.name.contains("GPS") || $0.value == "source-secret" })
        XCTAssertTrue(try GalleryExportInspection.photoFields(original).contains { $0.value == "source-secret" })
    }

    func testShapedRedactionsChangeOnlyTheSelectedShapeInThePNG() throws {
        let original = try whiteImage()
        var configuration = ImageSanitizer.Configuration()
        configuration.outputFormat = .png
        let sanitizer = ImageSanitizer()

        func rendered(edits: GalleryShareEdits) throws -> CGImage {
            let result = try sanitizer.sanitize(original, configuration: configuration, edits: edits)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(result.data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }

        let control = try rendered(edits: .init())
        let outline = [GalleryNormalizedPoint(x: 0, y: 0), .init(x: 1, y: 0), .init(x: 0, y: 1)]
        for style in GalleryRedactionStyle.allCases {
            let bounds = CGRect(x: 0.1, y: 0.04, width: 0.4, height: 0.2)
            let polygon = GalleryRedaction(rect: bounds, style: style, outline: outline)
            var oval = GalleryRedaction(rect: bounds, style: style)
            oval.isOval = true
            for area in [polygon, oval] {
                let displayed = try rendered(edits: .init(redactions: [area]))
                let interior = try pixel(displayed, x: 23, y: 7)
                if style == .blur {
                    XCTAssertGreaterThan(interior, 60)
                    XCTAssertLessThan(interior, 220)
                    XCTAssertLessThan(abs(Int(interior) - Int(try pixel(displayed, x: 24, y: 7))), 15)
                } else {
                    XCTAssertEqual(interior, 0)
                    XCTAssertEqual(try pixel(displayed, x: 24, y: 7), 0)
                }
                for y in 17..<19 {
                    for x in 46..<49 {
                        XCTAssertEqual(try pixel(displayed, x: x, y: y), try pixel(control, x: x, y: y),
                                       "An unselected bounding-box corner must stay pixel-identical")
                    }
                }
            }
        }
    }

    func testTiltedOvalFollowsItsLongAxisInThePNG() throws {
        let original = try whiteImage()
        var configuration = ImageSanitizer.Configuration()
        configuration.outputFormat = .png

        func export(_ edits: GalleryShareEdits) throws -> CGImage {
            let result = try ImageSanitizer().sanitize(original, configuration: configuration, edits: edits)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(result.data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }

        let control = try export(.init())
        let angle = CGFloat.pi * 35 / 180
        let horizontal = CGPoint(x: 5 * cos(angle), y: 5 * sin(angle))
        let vertical = CGPoint(x: -14 * sin(angle), y: 14 * cos(angle))
        let width = 2 * hypot(horizontal.x, vertical.x)
        let height = 2 * hypot(horizontal.y, vertical.y)
        let bounds = CGRect(x: (25 - width / 2) / CGFloat(control.width),
                            y: (17 - height / 2) / CGFloat(control.height),
                            width: width / CGFloat(control.width), height: height / CGFloat(control.height))
        let axes = GalleryOvalAxes(horizontal: .init(x: horizontal.x / width, y: horizontal.y / height),
                                   vertical: .init(x: vertical.x / width, y: vertical.y / height))

        let originalContrast = abs(Int(try pixel(control, x: 30, y: 8)) - Int(try pixel(control, x: 31, y: 8)))
        XCTAssertGreaterThan(originalContrast, 100)
        for style in GalleryRedactionStyle.allCases {
            let oval = GalleryRedaction(rect: bounds, style: style, isOval: true, ovalAxes: axes)
            let rendered = try export(.init(redactions: [oval]))
            let leading = try pixel(rendered, x: 30, y: 8)
            let trailing = try pixel(rendered, x: 31, y: 8)
            if style == .blur {
                XCTAssertLessThan(abs(Int(leading) - Int(trailing)), 15, "The upper-right tip should blur")
                XCTAssertGreaterThan(leading, 60)
            } else {
                XCTAssertEqual(leading, 0)
                XCTAssertEqual(trailing, 0)
            }

            XCTAssertEqual(try pixel(rendered, x: 19, y: 8), try pixel(control, x: 19, y: 8),
                           "The opposite diagonal must stay pixel-identical")
            XCTAssertEqual(try pixel(rendered, x: 25, y: 5), try pixel(control, x: 25, y: 5),
                           "The old upright tip must stay pixel-identical")
        }
    }

    func testSolidCoverRemovesSourcePixelsEvenWhenBlurOverlaps() throws {
        func image(secret: CGColor) throws -> Data {
            let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8,
                bytesPerRow: 400, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
            context.setFillColor(secret)
            context.fill(CGRect(x: 23, y: 46, width: 14, height: 14))
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return data as Data
        }

        let darkSecret = try image(secret: CGColor(gray: 0.05, alpha: 1))
        let lightSecret = try image(secret: CGColor(gray: 0.8, alpha: 1))
        XCTAssertNotEqual(darkSecret, lightSecret)
        let blur = GalleryRedaction(rect: CGRect(x: 0.05, y: 0.05, width: 0.65, height: 0.6))
        var configuration = ImageSanitizer.Configuration()
        configuration.outputFormat = .png
        let sanitizer = ImageSanitizer()
        let outline: [GalleryNormalizedPoint] = [.init(x: 0, y: 0), .init(x: 1, y: 0), .init(x: 1, y: 0.75),
                                                .init(x: 0.75, y: 1), .init(x: 0, y: 1)]
        let bounds = CGRect(x: 0.18, y: 0.15, width: 0.24, height: 0.35)
        let rectangle = GalleryRedaction(rect: bounds, style: .solid)
        let polygon = GalleryRedaction(rect: bounds, style: .solid, outline: outline)
        var oval = rectangle
        oval.isOval = true
        for cover in [rectangle, polygon, oval] {
            let edits = GalleryShareEdits(redactions: [cover, blur])
            let a = try sanitizer.sanitize(darkSecret, configuration: configuration, edits: edits)
            let b = try sanitizer.sanitize(lightSecret, configuration: configuration, edits: edits)
            XCTAssertEqual(a.data, b.data, "Original values under the cover must not contribute even to the overlapping blur")
            let source = try XCTUnwrap(CGImageSourceCreateWithData(a.data as CFData, nil))
            let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(try pixel(exported, x: 29, y: 27), 0)
            XCTAssertGreaterThan(try pixel(exported, x: 81, y: 28), 245)
        }
    }

    func testInvalidAndNonfiniteMasksAreRejectedBeforePixelAccess() throws {
        for rect in [CGRect(x: -1, y: 0, width: 1, height: 1), CGRect(x: 0, y: 0, width: 2, height: 1),
                     CGRect(x: CGFloat.infinity, y: 0, width: 1, height: 1), CGRect(x: 0, y: 0, width: 0, height: 1)] {
            XCTAssertThrowsError(try GalleryShareEdits(redactions: [.init(rect: rect)]).validated())
        }
        XCTAssertThrowsError(try GalleryShareEdits(trimStart: 5, trimEnd: 2).validated(duration: 10))
        XCTAssertThrowsError(try GalleryShareEdits(trimStart: 2, trimEnd: 10).validated(duration: 5))
        XCTAssertThrowsError(try GalleryShareEdits(trimStart: .nan).validated(duration: 5))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 100, 80, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        XCTAssertThrowsError(try GalleryShareEdits(redactions: [.init(rect: CGRect(x: 2, y: 0, width: 1, height: 1))])
            .redact(try XCTUnwrap(buffer)))
        let moving = GalleryRedaction(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), keyframes: [
            .init(time: 0, rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)),
            .init(time: 1, rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))])
        XCTAssertThrowsError(try GalleryShareEdits(redactions: [moving]).redact(try XCTUnwrap(buffer), at: .nan))
    }

    func testBlurReplacesPartlyTransparentPixelsWithoutBlendingBackOriginalDetail() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 60, bitsPerComponent: 8, bytesPerRow: 240,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 0.5)); context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        context.setFillColor(CGColor(gray: 1, alpha: 0.5))
        for y in 0..<60 { for x in 0..<60 where (x + y).isMultiple(of: 2) {
            context.fill(CGRect(x: x, y: y, width: 1, height: 1))
        } }
        let source = try XCTUnwrap(context.makeImage())
        let blurred = try GalleryShareEdits(redactions: [.init(rect: CGRect(x: 0, y: 0, width: 1, height: 1))]).redact(source)
        XCTAssertLessThan(abs(Int(try pixel(blurred, x: 25, y: 25)) - Int(try pixel(blurred, x: 26, y: 25))), 10)
        XCTAssertGreaterThan(abs(Int(try pixel(source, x: 25, y: 25)) - Int(try pixel(source, x: 26, y: 25))), 100,
                             "The original translucent detail must stay untouched")
    }

    func testVideoPixelMasksUseTopLeftCoordinatesAndNeverOverwritePadding() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 100, 80, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixel, [])
        let pointer = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        memset(pointer, 255, stride * 80)
        let source = pointer.assumingMemoryBound(to: UInt8.self)
        for y in 0..<20 { for x in 0..<50 {
            let value: UInt8 = (x + y).isMultiple(of: 2) ? 0 : 255
            for channel in 0..<3 { source[y * stride + x * 4 + channel] = value }
        } }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        try GalleryShareEdits(redactions: [.init(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.25))]).redact(pixel)
        var oval = GalleryRedaction(rect: CGRect(x: 0.5, y: 0.0625, width: 0.4, height: 0.25), style: .solid)
        oval.isOval = true
        try GalleryShareEdits(redactions: [oval]).redact(pixel)
        CVPixelBufferLockBaseAddress(pixel, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let values = pointer.assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(values[5 * stride + 10 * 4], 60)
        XCTAssertLessThan(values[5 * stride + 10 * 4], 220)
        XCTAssertLessThan(abs(Int(values[5 * stride + 10 * 4]) - Int(values[5 * stride + 11 * 4])), 15)
        XCTAssertEqual(values[5 * stride + 10 * 4 + 3], 255)
        XCTAssertEqual(values[15 * stride + 70 * 4], 0)
        XCTAssertEqual(values[15 * stride + 70 * 4 + 3], 255)
        XCTAssertEqual(values[6 * stride + 51 * 4], 255, "Oval must keep its bounding-box corner clear")
        XCTAssertEqual(values[70 * stride + 10 * 4], 255)
        if stride > 400 { XCTAssertEqual(values[400], 255) }
    }

    func testBatchLifecycleReleasesEveryExportExactlyOnce() {
        let urls = (0..<4).map { URL(fileURLWithPath: "/tmp/test-\($0).jpg") }
        var lifecycle = ShareExportLifecycle()
        lifecycle.present(urls)
        XCTAssertEqual(lifecycle.dismissAll(), urls)
        XCTAssertTrue(lifecycle.dismissAll().isEmpty)
    }

    private func whiteImage() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for y in 0..<20 { for x in 0..<50 where (x + y).isMultiple(of: 2) {
            context.fill(CGRect(x: x, y: 79 - y, width: 1, height: 1))
        } }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "source-secret"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 13.2, kCGImagePropertyGPSLatitudeRef: "N"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> UInt8 {
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)[0]
    }
}
