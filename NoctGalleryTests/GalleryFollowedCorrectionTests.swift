import CoreGraphics
import CoreMedia
import XCTest
@testable import NoctGallery

final class GalleryFollowedCorrectionTests: XCTestCase {
    private func time(_ tick: Int) -> CMTime { CMTime(value: Int64(tick), timescale: 600) }

    private func timeline(_ ticks: [Int], start: Int = 0, end: Int) -> GalleryVideoFrameTimeline {
        GalleryVideoFrameTimeline(range: CMTimeRange(start: time(start), end: time(end)),
                                  sourceTimes: ticks.map(time))
    }

    func testFollowWindowCountsPresentedSamplesAndReservesTheFirstUnaffectedSample() throws {
        let ticks = [3, 11, 17, 26, 37, 41, 50, 55, 66, 75, 82, 91, 100, 107, 119, 130]
        let clip = timeline(ticks, start: 5, end: 139)
        let first = try XCTUnwrap(clip.frameToEdit(at: .zero))
        XCTAssertEqual(first.sourceTime, time(3))
        XCTAssertEqual(first.followingSourceTimes, ticks[1...12].map(time))
        XCTAssertEqual(first.restorationTime(afterFollowing: 12), time(107))
        XCTAssertEqual(first.restorationTime(afterFollowing: 2), time(26))

        let penultimate = try XCTUnwrap(clip.frameToEdit(at: time(119 - 5)))
        XCTAssertEqual(penultimate.followingSourceTimes, [time(130)])
        XCTAssertEqual(penultimate.restorationTime(afterFollowing: 1), time(139))
        let last = try XCTUnwrap(clip.frameToEdit(at: time(130 - 5)))
        XCTAssertTrue(last.followingSourceTimes.isEmpty)
        XCTAssertNil(last.nextSourceTime)
    }

    func testPartialFollowPreservesSeedTiltAndRestoresTheExistingTrackAtTheFirstUnmatchedFrame() throws {
        let ticks = [0, 5, 10, 15, 20, 28, 34]
        let clip = timeline(ticks, end: 40)
        let frame = try XCTUnwrap(clip.frameToEdit(at: time(10)))
        let rect = CGRect(x: 0.12, y: 0.18, width: 0.23, height: 0.36)
        let tilt = GalleryOvalAxes(horizontal: CGPoint(x: 0.43, y: 0.12), vertical: CGPoint(x: -0.12, y: 0.43))
        var oval = GalleryRedaction(rect: rect, keyframes: [
            .init(time: 0, rect: rect),
            .init(time: time(17).seconds, rect: rect.offsetBy(dx: 0.02, dy: 0.01)),
            .init(time: time(34).seconds, rect: rect.offsetBy(dx: 0.14, dy: 0.03))
        ], detectionKind: .face, isOval: true, ovalAxes: tilt)
        let corrected = rect.offsetBy(dx: 0.3, dy: 0.05)
        XCTAssertTrue(oval.setRect(corrected, for: frame))
        let beforeFollow = oval
        let seed = GalleryCoverKeyframe(time: time(10).seconds, rect: corrected, ovalAxes: tilt)
        let followTilt = GalleryOvalAxes(horizontal: .init(x: 0.42, y: 0.16), vertical: .init(x: -0.16, y: 0.42))
        let first = GalleryCoverKeyframe(time: time(15).seconds, rect: corrected.offsetBy(dx: 0.01, dy: -0.01), ovalAxes: tilt)
        let second = GalleryCoverKeyframe(time: time(20).seconds, rect: corrected.offsetBy(dx: 0.02, dy: -0.02), ovalAxes: followTilt)
        XCTAssertTrue(oval.applyFollowedFace([seed, first, second], for: frame))
        for match in [seed, first, second] {
            XCTAssertEqual(oval.rect(at: match.time), match.rect)
            XCTAssertEqual(oval.ovalAxes(at: match.time), match.ovalAxes)
        }
        XCTAssertFalse(oval.keyframes.contains { $0.time == time(17).seconds })
        for tick in [0, 5, 7, 28, 30, 34, 39] {
            let old = beforeFollow.rect(at: time(tick).seconds)
            let updated = oval.rect(at: time(tick).seconds)
            XCTAssertEqual(updated.midX, old.midX, accuracy: 0.000001)
            XCTAssertEqual(updated.midY, old.midY, accuracy: 0.000001)
            XCTAssertEqual(updated.size, old.size)
            XCTAssertEqual(oval.ovalAxes(at: time(tick).seconds), beforeFollow.ovalAxes(at: time(tick).seconds))
        }
        XCTAssertTrue(oval.isValid)
    }

    func testFollowingToLastFrameRestoresStaticOvalAfterTrimAndRejectsSkippedOrStaleSamples() throws {
        let clip = timeline([0, 9, 15, 24], end: 30)
        let frame = try XCTUnwrap(clip.frameToEdit(at: time(9)))
        let original = CGRect(x: 0.15, y: 0.13, width: 0.3, height: 0.42)
        var oval = GalleryRedaction(rect: original, detectionKind: .face, isOval: true)
        let corrected = original.offsetBy(dx: 0.15, dy: 0.1)
        XCTAssertTrue(oval.setRect(corrected, for: frame))
        let seed = GalleryCoverKeyframe(time: time(9).seconds, rect: corrected)
        let first = GalleryCoverKeyframe(time: time(15).seconds, rect: corrected.offsetBy(dx: 0.05, dy: 0))
        let last = GalleryCoverKeyframe(time: time(24).seconds, rect: corrected.offsetBy(dx: 0.10, dy: 0))
        let before = oval
        XCTAssertTrue(oval.applyFollowedFace([seed], for: frame))
        XCTAssertFalse(oval.applyFollowedFace([seed, last], for: frame))
        var stale = seed
        stale.rect = original
        XCTAssertFalse(oval.applyFollowedFace([stale, first], for: frame))
        XCTAssertEqual(oval, before)
        XCTAssertTrue(oval.applyFollowedFace([seed, first, last], for: frame))
        XCTAssertEqual(oval.rect(at: time(24).seconds), last.rect)
        XCTAssertEqual(oval.rect(at: time(30).seconds), original)
        XCTAssertEqual(oval.rect(at: time(45).seconds), original)
    }

    func testFullTrackRejectsAWindowWithoutChangingAnyPoses() throws {
        let frame = try XCTUnwrap(timeline([0, 1, 2, 3], end: 6).frameToEdit(at: time(1)))
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.4)
        let keys = (0...6_000).map { GalleryCoverKeyframe(time: Double($0) / 100, rect: rect) }
        var oval = GalleryRedaction(rect: rect, keyframes: keys, detectionKind: .face, isOval: true)
        let before = oval
        let seed = GalleryCoverKeyframe(time: time(1).seconds, rect: rect)
        let next = GalleryCoverKeyframe(time: time(2).seconds, rect: rect.offsetBy(dx: 0.1, dy: 0))
        XCTAssertFalse(oval.applyFollowedFace([seed, next], for: frame))
        XCTAssertEqual(oval, before)
    }
}
