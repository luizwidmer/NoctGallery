import UIKit
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryScenePrivacyTests: XCTestCase {
    func testDeactivationCoversPresentedContentWithoutTakingTheKeyWindow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let center = NotificationCenter()
        let observer = GalleryScenePrivacyShield(center: center)
        defer { withExtendedLifetime(observer) {} }
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.windowScene = nil }
        let modal = UIViewController()
        modal.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in
            host.present(modal, animated: false) { continuation.resume() }
        }
        let presentedWindow = try XCTUnwrap(modal.viewIfLoaded?.window)
        let keyWindow = scene.keyWindow
        func visibleCovers() -> [UIWindow] {
            scene.windows.filter { $0 is GalleryScenePrivacyShield.CoverWindow && !$0.isHidden }
        }
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertEqual(visibleCovers().count, 1)
        let cover = try XCTUnwrap(visibleCovers().first)
        XCTAssertGreaterThan(cover.windowLevel, presentedWindow.windowLevel)
        XCTAssertEqual(cover.rootViewController?.view.backgroundColor, .black)
        XCTAssertEqual(cover.bounds.size, presentedWindow.bounds.size)
        XCTAssertFalse(cover.canBecomeKey)
        XCTAssertTrue(scene.keyWindow === keyWindow)
        center.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertTrue(visibleCovers().isEmpty)
        XCTAssertTrue(modal.presentingViewController === host)
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        center.post(name: UIScene.didDisconnectNotification, object: scene)
        XCTAssertTrue(visibleCovers().isEmpty)
    }
}
