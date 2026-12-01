@preconcurrency import AVFoundation
@preconcurrency import Vision
import UIKit
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryCorrectedFaceTrackingTests: XCTestCase {
    func testShortFollowKeepsManualFitAndStopsAtFirstMissingFrame() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let portrait = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "portrait", withExtension: "jpg"))
        let image = try XCTUnwrap(UIImage(contentsOfFile: portrait.path)?.cgImage)
        try await GalleryVisualFixtureTests.video(url, stillImage: image, occludedFrames: 5..<7)
        let asset = AVURLAsset(url: url)
        let times = (0..<10).map { CMTime(value: Int64($0), timescale: 30) }
        let firstFrame = try await VideoSanitizer.sourceFrame(for: asset, at: times[0], maximumDimension: 960)
        let request = VNDetectFaceRectanglesRequest()
        try GalleryVision.perform([request], in: firstFrame)
        let detected = try XCTUnwrap(request.results?.first?.boundingBox)
        let rect = CGRect(x: detected.minX, y: 1 - detected.maxY, width: detected.width, height: detected.height)
        let seed = GalleryRedaction(rect: rect, detectionKind: .face, isOval: true)
        var adjusted = seed
        adjusted.rect = rect.insetBy(dx: -0.1 * rect.width, dy: -0.1 * rect.height)
            .offsetBy(dx: 0.08 * rect.width, dy: 0)
        let baseline = try await GalleryVideoTracking.followCorrectedFace(asset: asset, cover: seed, times: times)
        let correction = try await GalleryVideoTracking.followCorrectedFace(asset: asset, cover: adjusted, times: times)
        XCTAssertEqual(baseline.map(\.time), times.prefix(5).map(\.seconds))
        XCTAssertEqual(correction.map(\.time), baseline.map(\.time))
        XCTAssertEqual(correction.first?.rect, adjusted.rect)
        for (followed, original) in zip(correction, baseline) {
            XCTAssertEqual(followed.rect.width / original.rect.width, 1.2, accuracy: 0.01)
            XCTAssertEqual(followed.rect.height / original.rect.height, 1.2, accuracy: 0.01)
            XCTAssertEqual((followed.rect.midX - original.rect.midX) / original.rect.width, 0.08, accuracy: 0.015)
        }
    }
}
