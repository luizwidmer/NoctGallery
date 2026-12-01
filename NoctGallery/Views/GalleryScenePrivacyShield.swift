import UIKit

/// UIKit hosts sheets and fullscreen presentations above the SwiftUI root.
/// Cover each deactivating scene before iOS takes its switcher snapshot.
@MainActor
final class GalleryScenePrivacyShield: NSObject, UIApplicationDelegate {
    private var covers: [ObjectIdentifier: UIWindow] = [:]

    override convenience init() { self.init(center: .default) }

    init(center: NotificationCenter) {
        super.init()
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(coverScene), name: name, object: nil)
        }
        for name in [UIScene.didActivateNotification, UIScene.didDisconnectNotification] {
            center.addObserver(self, selector: #selector(uncoverScene), name: name, object: nil)
        }
    }

    @objc private func coverScene(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene, covers[ObjectIdentifier(scene)] == nil else { return }
        let cover = CoverWindow(windowScene: scene)
        cover.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
        cover.backgroundColor = .black
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        cover.rootViewController = controller
        covers[ObjectIdentifier(scene)] = cover
        cover.isHidden = false
    }

    @objc private func uncoverScene(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              let cover = covers.removeValue(forKey: ObjectIdentifier(scene)) else { return }
        cover.isHidden = true
        cover.windowScene = nil
    }

    final class CoverWindow: UIWindow {
        override var canBecomeKey: Bool { false }
    }
}
