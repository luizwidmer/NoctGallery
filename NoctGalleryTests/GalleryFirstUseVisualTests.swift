@preconcurrency import Photos
import SwiftUI
import UIKit
import XCTest
@testable import NoctGallery

@MainActor
final class GalleryFirstUseVisualTests: XCTestCase {
    func testRenderFirstUseAndPhotosEntryStates() async throws {
        #if targetEnvironment(simulator)
        let isReviewHost = true
        #else
        let isReviewHost = ProcessInfo.processInfo.isiOSAppOnMac
        #endif
        try XCTSkipUnless(isReviewHost && Bundle.main.bundleIdentifier?.hasSuffix(".gallery-features.visual-review") == true,
                          "Render only inside the isolated Gallery review app.")

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        var screens: [(String, AnyView)] = [
            ("welcome", AnyView(GalleryStartView(isReady: true, isOpening: false, open: { _ in }, retry: {}))),
            ("welcome-retry", AnyView(GalleryStartView(isReady: false, isOpening: false, open: { _ in }, retry: {})))
        ]
        let authorizationStates: [(PHAuthorizationStatus, String)] = [
            (.notDetermined, "photos-entry"), (.limited, "photos-available"), (.denied, "photos-denied"),
            (.restricted, "photos-restricted")
        ]
        for (state, name) in authorizationStates {
            screens.append((name, AnyView(NavigationStack {
                PhotoPermissionView(status: state, request: {}, openPrivate: {})
                    .navigationTitle("Photos")
            })))
        }

        for (name, screen) in screens {
            let host = UIHostingController(rootView: FirstUseFixtureSurface(content: screen))
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(300))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            XCTAssertGreaterThan(host.view.bounds.width, 300)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            let platform = ProcessInfo.processInfo.isiOSAppOnMac ? "mac" : (UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
            attachment.name = "gallery-1.0-\(platform)-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

private struct FirstUseFixtureSurface: View {
    @Environment(\.colorScheme) private var colorScheme
    let content: AnyView

    var body: some View {
        ZStack {
            NoctGalleryTheme.background(for: colorScheme).ignoresSafeArea()
            content
        }
    }
}
