import CoreImage
import ImageIO
import UIKit
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryDetectionTests: XCTestCase {
    func testSensitiveTextIncludesContactDetailsDocumentsNumbersAndPlates() {
        for value in ["hello@example.test", "+1 415 555 0134", "https://example.test", "Passport", "Booking reference",
                      "CPF 123.456.789-00", "Senha", "AB1C234", "1234 5678 9012 3456",
                      "Date of birth", "Data de nascimento", "CNH", "Social security", "315 Montgomery St, San Francisco, CA",
                      "ABC1D23", "AB12 CDE", "AA-12-BB", "KLM 123", "12 ABC 3"] {
            XCTAssertTrue(GalleryRedactionSuggestions.isSensitiveText(value), value)
        }
        for value in ["A slow morning", "Coffee by the sea", "Summer landscape"] {
            XCTAssertFalse(GalleryRedactionSuggestions.isSensitiveText(value), value)
        }
    }

    func testDocumentDetectionIsOptInAndUsesUprightClippedBounds() throws {
        var options = GalleryDetectionOptions(faces: false, text: .off, codes: false)
        XCTAssertFalse(options.documents)
        XCTAssertFalse(options.hasDetectors)
        options.documents = true
        XCTAssertTrue(options.hasDetectors)

        let visionBounds = CGRect(x: 0.72, y: 0.47, width: 0.33, height: 0.42)
        let document = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: visionBounds, kind: .document))
        XCTAssertEqual(document.detectionKind, .document)
        XCTAssertTrue(document.isValid)
        XCTAssertEqual(document.rect.minX, 0.71175, accuracy: 0.0001)
        XCTAssertEqual(document.rect.maxX, 1, accuracy: 0.0001)
        XCTAssertEqual(document.rect.minY, 0.0995, accuracy: 0.0001)
        XCTAssertEqual(document.rect.maxY, 0.5405, accuracy: 0.0001)
        XCTAssertNil(GalleryRedactionSuggestions.suggestion(for: .zero, kind: .document))
    }

    func testObservedCornersPreserveTheSkewAndFillTheDetectedShapeAfterClipping() throws {
        let visionCorners: [CGPoint] = [.init(x: 0.08, y: 0.82), .init(x: 0.57, y: 0.90),
                                       .init(x: 0.71, y: 0.38), .init(x: -0.02, y: 0.29)]
        let bounds = CGRect(x: -0.02, y: 0.29, width: 0.73, height: 0.61)
        let result = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: bounds, kind: .document, corners: visionCorners))
        let points = try XCTUnwrap(result.polygon(in: result.rect))
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.rect.minX, 0)
        for corner in visionCorners where corner.x >= 0 {
            XCTAssertTrue(path.contains(CGPoint(x: corner.x, y: 1 - corner.y)), "Pad past the original corner")
        }
        XCTAssertTrue(path.contains(.init(x: 0.001, y: 0.68)), "Clip a crossing edge at the frame boundary")
        XCTAssertFalse(path.contains(.init(x: 0.016, y: 0.12)), "Preserve pixels just outside the skewed document")
        let unreliable = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: bounds, kind: .document,
            corners: Array(repeating: visionCorners[0], count: 4)))
        XCTAssertNil(unreliable.outline)
    }

    func testAccurateSmallTextDetectionAndSensitiveModeSelectDifferentAreas() async throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1_000, height: 700), format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1_000, height: 700))
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.black]
            "Coffee by the sea".draw(at: CGPoint(x: 80, y: 80), withAttributes: attributes)
            "hello@example.test".draw(at: CGPoint(x: 80, y: 420), withAttributes: attributes)
        }
        let source = try XCTUnwrap(image.cgImage)
        let all = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: source, options: .init(faces: false, text: .all, codes: false, sensitivity: .thorough))
        }.value
        let sensitive = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: source, options: .init(faces: false, text: .sensitive, codes: false, sensitivity: .thorough))
        }.value
        XCTAssertGreaterThanOrEqual(all.count, 2)
        XCTAssertEqual(sensitive.count, 1)
        XCTAssertTrue(all.allSatisfy { $0.isValid && $0.detectionKind == .text })
        XCTAssertGreaterThan(try XCTUnwrap(sensitive.first).rect.minY, 0.5, "Suggestions must use upright top-left coordinates")
    }

    func testRotatedQRCodeIsDetectedAsAShapeWithoutText() async throws {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data("https://example.test/private-fixture".utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let ci = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let qr = try XCTUnwrap(CIContext().createCGImage(ci, from: ci.extent))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480), format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            context.cgContext.interpolationQuality = .none
            context.cgContext.translateBy(x: 450, y: 170)
            context.cgContext.rotate(by: .pi / 8)
            UIImage(cgImage: qr).draw(in: CGRect(x: -110, y: -110, width: 220, height: 220))
        }
        let source = try XCTUnwrap(image.cgImage)
        let attachment = XCTAttachment(image: image); attachment.name = "generated-qr-fixture"; attachment.lifetime = .keepAlways; add(attachment)
        let detected = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: source, options: .init(faces: false, text: .off, codes: true))
        }.value
        let code = try XCTUnwrap(detected.first)
        XCTAssertEqual(code.detectionKind, .code); XCTAssertTrue(code.isValid)
        XCTAssertGreaterThan(code.rect.midX, 0.5); XCTAssertLessThan(code.rect.midY, 0.5)
        XCTAssertEqual(try XCTUnwrap(code.outline).count, 4)
        let disabled = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: source, options: .init(faces: false, text: .off, codes: false))
        }.value
        XCTAssertTrue(disabled.isEmpty)
    }

    func testRealFaceDetectionPadsFaceBoundsAndRespectsFaceSwitch() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "portrait", withExtension: "jpg"))
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let found = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: image, options: .init(faces: true, text: .off, codes: false))
        }.value
        XCTAssertEqual(found.count, 1)
        let face = try XCTUnwrap(found.first)
        XCTAssertEqual(face.detectionKind, .face); XCTAssertTrue(face.isValid)
        XCTAssertGreaterThan(face.rect.width, 0.2); XCTAssertGreaterThan(face.rect.height, 0.2)
        let automatic = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: image,
                options: .init(faces: true, text: .off, codes: false), refineEdges: true)
        }.value
        let oval = try XCTUnwrap(automatic.first)
        XCTAssertTrue(oval.isOval, "This portrait can fit a clean oval even when landmarks are weak.")
        let path = try XCTUnwrap(oval.shapePath(in: oval.rect))
        XCTAssertTrue(path.contains(.init(x: face.rect.midX, y: face.rect.midY)))
        XCTAssertTrue(path.contains(.init(x: 0.54, y: 0.20)), "Cover the visible forehead up to the hairline")
        XCTAssertTrue(path.contains(.init(x: 0.53, y: 0.59)), "Cover the chin")
        XCTAssertFalse(path.contains(.init(x: oval.rect.minX + 0.015, y: oval.rect.minY + 0.015)),
                       "Leave the upper corner outside the oval visible.")
        XCTAssertFalse(path.contains(.init(x: oval.rect.minX + 0.015, y: oval.rect.maxY - 0.015)),
                       "Leave the lower corner outside the oval visible.")
        let off = try await Task.detached {
            try GalleryRedactionSuggestions.detect(in: image, options: .init(faces: false, text: .off, codes: false))
        }.value
        XCTAssertTrue(off.isEmpty)
    }

    func testFaceLandmarkMaskFollowsForeheadAndJaw() throws {
        let box = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let seed = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: box, kind: .face))
        let jaw: [CGPoint] = [.init(x: 0.12, y: 0.72), .init(x: 0.10, y: 0.56), .init(x: 0.13, y: 0.38),
                              .init(x: 0.22, y: 0.21), .init(x: 0.35, y: 0.10), .init(x: 0.5, y: 0.035),
                              .init(x: 0.65, y: 0.08), .init(x: 0.79, y: 0.21), .init(x: 0.88, y: 0.4),
                              .init(x: 0.90, y: 0.56), .init(x: 0.88, y: 0.72)]
        let features = jaw + (0..<15).map { CGPoint(x: 0.3 + Double($0 % 5) * 0.1, y: 0.35 + Double($0 / 5) * 0.14) }
        let cover = try XCTUnwrap(try GalleryRedactionSuggestions.faceOutline(seed, box: box, jaw: jaw, features: features))
        let path = CGMutablePath()
        path.addLines(between: try XCTUnwrap(cover.polygon(in: cover.rect)))
        path.closeSubpath()
        for point in features {
            XCTAssertTrue(path.contains(.init(x: box.minX + point.x * box.width, y: 1 - box.minY - point.y * box.height)))
        }
        XCTAssertTrue(path.contains(.init(x: 0.50, y: 0.155)), "Cover the center above the original detection")
        XCTAssertTrue(path.contains(.init(x: 0.21, y: 0.46)), "Keep the temple inside the mask")
        XCTAssertFalse(path.contains(.init(x: 0.21, y: 0.21)), "Leave hair outside the forehead arc visible")
        XCTAssertFalse(path.contains(.init(x: 0.21, y: 0.77)), "Leave the background below the cheek visible")
        let oval = GalleryRedactionSuggestions.fittedFaceOval(cover, faceBox: box)
        let ovalPath = try XCTUnwrap(oval.shapePath(in: oval.rect))
        XCTAssertTrue(oval.isOval)
        for point in try XCTUnwrap(cover.polygon(in: cover.rect)) {
            XCTAssertTrue(ovalPath.contains(point), "An oval should enclose the padded outline.")
        }
        let compressed = jaw.map { CGPoint(x: 0.35 + 0.3 * $0.x, y: 0.4 + 0.25 * $0.y) }
        XCTAssertNil(try GalleryRedactionSuggestions.faceOutline(seed, box: box, jaw: compressed, features: features))

        let clippedBox = box.offsetBy(dx: 0, dy: 0.24)
        let clippedSeed = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: clippedBox, kind: .face))
        let clipped = try XCTUnwrap(try GalleryRedactionSuggestions.faceOutline(clippedSeed, box: clippedBox,
                                                                                jaw: jaw, features: features))
        let clippedPath = CGMutablePath()
        clippedPath.addLines(between: try XCTUnwrap(clipped.polygon(in: clipped.rect)))
        clippedPath.closeSubpath()
        XCTAssertTrue(clippedPath.contains(.init(x: 0.21, y: 0.004)),
                      "Keep coverage at the frame edge when the forehead may continue offscreen")
        XCTAssertEqual(GalleryRedactionSuggestions.fittedFaceOval(clipped, faceBox: clippedBox), clipped)
    }

    func testTiltedFaceOvalPreservesCoverageOnALandscapeImage() throws {
        let visionBox = CGRect(x: 0.38, y: 0.33, width: 0.24, height: 0.35)
        let seed = try XCTUnwrap(GalleryRedactionSuggestions.suggestion(for: visionBox, kind: .face))
        let rotation: CGFloat = .pi / 6
        let aspect: CGFloat = 1.5
        let tilted = GalleryRedactionSuggestions.fittedFaceOval(seed, faceBox: visionBox, rotation: rotation, imageAspect: aspect)
        XCTAssertTrue(tilted.isValid)
        let axes = try XCTUnwrap(tilted.ovalAxes)
        let down = CGPoint(x: axes.vertical.x * tilted.rect.width * aspect, y: axes.vertical.y * tilted.rect.height)
        XCTAssertEqual(atan2(-down.x, down.y), rotation, accuracy: 0.0001)
        let path = try XCTUnwrap(tilted.shapePath(in: tilted.rect))
        for x in [visionBox.minX, visionBox.maxX] {
            for y in [1 - visionBox.minY, 1 - visionBox.maxY] {
                XCTAssertTrue(path.contains(CGPoint(x: x, y: y)), "Fit the oval around the detected face.")
            }
        }
        let repeated = GalleryRedactionSuggestions.fittedFaceOval(seed, faceBox: visionBox, rotation: rotation, imageAspect: aspect)
        XCTAssertTrue(tilted.covers(repeated))
        let opposite = GalleryRedactionSuggestions.fittedFaceOval(seed, faceBox: visionBox, rotation: -rotation, imageAspect: aspect)
        XCTAssertFalse(tilted.covers(opposite))
    }

    func testDuplicateNestedSuggestionsAreRemovedAndResultCountIsBounded() {
        let outer = GalleryRedaction(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), detectionKind: .face)
        let inner = GalleryRedaction(rect: CGRect(x: 0.15, y: 0.15, width: 0.1, height: 0.1), detectionKind: .text)
        let overlapping = GalleryRedaction(rect: CGRect(x: 0.15, y: 0.15, width: 0.26, height: 0.1), detectionKind: .text)
        let unique = GalleryRedactionSuggestions.deduplicated([inner, overlapping, outer, outer])
        XCTAssertEqual(unique, [outer, overlapping], "Keep the detection that extends past the larger area")
        XCTAssertEqual(GalleryRedactionSuggestions.deduplicated([inner, outer], beforeRefinement: true), [outer, inner],
                       "A face's rectangle might be replaced with a contour that exposes another detection")
        let many = (0..<200).map { index in GalleryRedaction(rect: CGRect(x: Double(index % 20) * 0.05,
            y: Double(index / 20) * 0.05, width: 0.025, height: 0.025), detectionKind: .text) }
        let bounded = GalleryRedactionSuggestions.deduplicated(many)
        XCTAssertEqual(bounded.count, 100); XCTAssertTrue(bounded.allSatisfy(\.isValid))
    }
}
