import CoreGraphics
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryRedactionEdgesTests: XCTestCase {
    func testClosedConcaveFaceContourCoversForegroundAndOmitsSurroundings() throws {
        let seed = GalleryRedaction(rect: CGRect(x: 0.12, y: 0.17, width: 0.76, height: 0.76),
                                    referenceTime: 1.75, detectionKind: .face, style: .solid)
        func inside(_ x: Int, _ y: Int) -> Bool {
            let dx = Double(x - 49) / 34
            let dy = Double(y - 55) / 34
            return dx * dx + dy * dy <= 1 && !(x >= 68 && (43...67).contains(y))
        }
        let result = try XCTUnwrap(GalleryRedactionEdges.refined([seed], using: raster(boundaryOf: inside)).first)
        let path = try polygon(result)
        XCTAssertEqual(result.id, seed.id)
        XCTAssertEqual(result.style, .solid)
        XCTAssertEqual(result.referenceTime, seed.referenceTime)
        XCTAssertEqual(result.detectionKind, seed.detectionKind)
        XCTAssertFalse(path.contains(CGPoint(x: 0.17, y: 0.23)))
        XCTAssertFalse(path.contains(CGPoint(x: 0.78, y: 0.55)))
        XCTAssertTrue(path.contains(CGPoint(x: 0.77, y: 0.38)))
        for y in 0..<100 {
            for x in 0..<100 where inside(x, y) {
                XCTAssertTrue(path.contains(CGPoint(x: (Double(x) + 0.5) / 100, y: (Double(y) + 0.5) / 100)),
                              "The mask must cover the detected face at \(x), \(y)")
            }
        }
    }

    func testOpenEdgesAndClosedInteriorFeaturesPreserveTheDetectorRectangle() throws {
        let seed = GalleryRedaction(rect: CGRect(x: 0.12, y: 0.17, width: 0.76, height: 0.76), detectionKind: .face)
        let open = try raster(boundaryOf: { x, y in
            let dx = Double(x - 49) / 34
            let dy = Double(y - 55) / 34
            return dx * dx + dy * dy <= 1
        }, edgeAllowed: { _, y in !(40...55).contains(y) })
        let innerFeature = try raster(boundaryOf: { x, y in (38...62).contains(x) && (44...67).contains(y) })
        XCTAssertEqual(try GalleryRedactionEdges.refined([seed], using: open), [seed])
        XCTAssertEqual(try GalleryRedactionEdges.refined([seed], using: innerFeature), [seed])
        XCTAssertTrue(try GalleryRedactionEdges.refined([], using: innerFeature).isEmpty)
    }

    func testEdgesNeverOverrideRecognizedOutlinesOrInferTextAndCodeShapes() throws {
        let box = CGRect(x: 0.12, y: 0.17, width: 0.76, height: 0.76)
        var recognized = GalleryRedaction(rect: box, detectionKind: .face)
        recognized.outline = [.init(x: 0, y: 0.15), .init(x: 0.85, y: 0),
                              .init(x: 1, y: 0.85), .init(x: 0.15, y: 1)]
        let seeds = [recognized, GalleryRedaction(rect: box, detectionKind: .code),
                     GalleryRedaction(rect: box, detectionKind: .text), GalleryRedaction(rect: box)]
        let edges = try raster(boundaryOf: { x, y in
            let dx = Double(x - 49) / 34
            let dy = Double(y - 55) / 34
            return dx * dx + dy * dy <= 1
        })
        XCTAssertEqual(try GalleryRedactionEdges.refined(seeds, using: edges), seeds)
    }

    func testCannyProducesAnUprightOutlineAndKeepsBlankImageFallback() throws {
        let seed = GalleryRedaction(rect: CGRect(x: 27.0 / 128, y: 14.0 / 160, width: 74.0 / 128, height: 77.0 / 160),
                                    detectionKind: .face)
        let result = try XCTUnwrap(GalleryRedactionEdges.refined([seed], in: image(drawsShape: true)).first)
        let path = try polygon(result)
        XCTAssertTrue(path.contains(CGPoint(x: 64.0 / 128, y: 21.0 / 160)))
        XCTAssertTrue(path.contains(CGPoint(x: 90.0 / 128, y: 53.0 / 160)))
        XCTAssertFalse(path.contains(CGPoint(x: 36.0 / 128, y: 22.0 / 160)))
        XCTAssertFalse(path.contains(CGPoint(x: 64.0 / 128, y: 108.0 / 160)))
        XCTAssertEqual(try GalleryRedactionEdges.refined([seed], in: image(drawsShape: false)), [seed])
    }

    func testNearbyOpenHairlineOnlyExtendsTheEstimatedForeheadOutward() throws {
        let estimated = (0...12).map { index in
            let x = 0.14 + Double(index) * 0.06
            return CGPoint(x: x, y: foreheadHeight(at: x))
        }
        let refined = try GalleryRedactionEdges.foreheadArc(estimated: estimated, in: foreheadRaster(offset: 0.04))
        XCTAssertEqual(refined.count, estimated.count)
        XCTAssertEqual(refined.map(\.x), estimated.map(\.x))
        XCTAssertEqual(refined.first, estimated.first)
        XCTAssertEqual(refined.last, estimated.last)
        XCTAssertTrue(zip(refined, estimated).allSatisfy { $0.y <= $1.y })
        XCTAssertLessThan(refined[6].y, estimated[6].y - 0.035)
        XCTAssertGreaterThan(refined[6].y, estimated[6].y - 0.07)
    }

    func testDistantInternalOrUnconnectedEdgesKeepTheEstimatedForehead() throws {
        let estimated = (0...12).map { index in
            let x = 0.14 + Double(index) * 0.06
            return CGPoint(x: x, y: foreheadHeight(at: x))
        }
        let weak = try foreheadRaster(offset: 0.04) { column in !(40...59).contains(column) }
        for raster in [weak, try foreheadRaster(offset: 0.12), try foreheadRaster(offset: -0.04)] {
            XCTAssertEqual(try GalleryRedactionEdges.foreheadArc(estimated: estimated, in: raster), estimated)
        }
    }

    func testCancellationDoesNotReturnIncompleteRefinement() async throws {
        let seed = GalleryRedaction(rect: CGRect(x: 0.30, y: 0.20, width: 0.50, height: 0.60), detectionKind: .face)
        let source = try image(drawsShape: true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try GalleryRedactionEdges.refined([seed], in: source)
        }
        switch await task.result {
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        case .success: XCTFail("A cancelled request should throw CancellationError")
        }
    }

    private func polygon(_ mask: GalleryRedaction) throws -> CGPath {
        let outline = try XCTUnwrap(mask.outline)
        let path = CGMutablePath()
        path.addLines(between: outline.map { point in
            CGPoint(x: mask.rect.minX + point.x * mask.rect.width, y: mask.rect.minY + point.y * mask.rect.height)
        })
        path.closeSubpath()
        return path
    }

    private func foreheadHeight(at x: Double) -> Double {
        let centerDistance = x - 0.5
        return 0.24 + 0.7 * centerDistance * centerDistance
    }

    private func foreheadRaster(offset: Double, allowsColumn: (Int) -> Bool = { _ in true }) throws
        -> GalleryRedactionEdges.EdgeRaster {
        var pixels = [UInt8](repeating: 0, count: 10_000)
        for column in 0..<100 where allowsColumn(column) {
            let x = (Double(column) + 0.5) / 100
            let row = Int(floor(100 * (foreheadHeight(at: x) - offset)))
            pixels[row * 100 + column] = 255
        }
        return try XCTUnwrap(GalleryRedactionEdges.EdgeRaster(width: 100, height: 100, pixels: pixels))
    }

    private func raster(boundaryOf inside: (Int, Int) -> Bool,
                        edgeAllowed: (Int, Int) -> Bool = { _, _ in true }) throws -> GalleryRedactionEdges.EdgeRaster {
        var pixels = [UInt8](repeating: 0, count: 10_000)
        for y in 0..<100 {
            for x in 0..<100 where inside(x, y) && edgeAllowed(x, y) {
                if !inside(x - 1, y) || !inside(x + 1, y) || !inside(x, y - 1) || !inside(x, y + 1) {
                    pixels[y * 100 + x] = 255
                }
            }
        }
        return try XCTUnwrap(GalleryRedactionEdges.EdgeRaster(width: 100, height: 100, pixels: pixels))
    }

    private func image(drawsShape: Bool) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 160))
        if drawsShape {
            context.translateBy(x: 0, y: 160)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: 31, y: 19, width: 65, height: 66))
        }
        return try XCTUnwrap(context.makeImage())
    }
}
