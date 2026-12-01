import SwiftUI

@main
struct NoctGalleryApp: App {
    @UIApplicationDelegateAdaptor(GalleryScenePrivacyShield.self) private var privacyShield
    @StateObject private var model = GalleryViewModel(inbox: try? GalleryImportInbox.appInbox())

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.lock)
        }
    }
}
