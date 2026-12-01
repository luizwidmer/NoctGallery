import SwiftUI
import UIKit
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryViewerNavigationTests: XCTestCase {
    func testRemovalSelectsNearestSurvivingItemInPreviousViewingOrder() {
        let original = ["a", "b", "c", "d", "e"]
        let selection = GalleryFullscreenViewer.selection(afterUpdating:to:selected:)
        XCTAssertEqual(selection(original, ["e", "d", "b", "a"], "c"), "d")
        XCTAssertEqual(selection(original, ["e", "b"], "c"), "b")
        XCTAssertEqual(selection(original, ["a", "b", "c", "d"], "e"), "d")
        XCTAssertEqual(selection(original, ["d", "c"], "c"), "c")
        XCTAssertNil(selection(original, [], "c"))
    }

    func testPhotoZoomSurvivesChangingViewportAndControlsAreAccessible() throws {
        let view = GalleryZoomImage.ZoomView(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        let coordinator = GalleryZoomImage.Coordinator(zoomed: .constant(false))
        view.delegate = coordinator
        let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        }
        view.updateImage(image)
        view.layoutIfNeeded()
        view.setZoomScale(3, animated: false)
        view.contentOffset = CGPoint(x: 90, y: 50)
        let focus = CGPoint(x: (view.contentOffset.x + 60) / view.contentSize.width,
                            y: (view.contentOffset.y + 60) / view.contentSize.height)
        view.frame.size = CGSize(width: 150, height: 140)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(view.zoomScale, 3, accuracy: 0.001)
        XCTAssertEqual((view.contentOffset.x + 75) / view.contentSize.width, focus.x, accuracy: 0.02)
        XCTAssertEqual((view.contentOffset.y + 70) / view.contentSize.height, focus.y, accuracy: 0.02)

        let nextFrame = UIGraphicsImageRenderer(size: image.size).image { _ in }
        let previousOffset = view.contentOffset
        view.updateImage(nextFrame, preservingZoom: true)
        view.layoutIfNeeded()
        XCTAssertTrue(view.imageView.image === nextFrame)
        XCTAssertEqual(view.zoomScale, 3)
        XCTAssertEqual(view.contentOffset, previousOffset)

        var restored = false
        view.controlActionTitle = "Show Viewer Controls"
        view.onToggleControls = { restored = true }
        XCTAssertTrue(try XCTUnwrap(view.accessibilityCustomActions).contains { $0.name == "Show Viewer Controls" })
        XCTAssertTrue(view.accessibilityActivate())
        XCTAssertTrue(restored)
        XCTAssertEqual(view.zoomScale, 3)
    }
}
