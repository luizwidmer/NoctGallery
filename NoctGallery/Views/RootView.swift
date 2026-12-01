@preconcurrency import Photos
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @EnvironmentObject private var lock: GalleryLockController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsProtectedSettingsResetConfirmation = false
    @State private var startupCompletedFor: UUID?
    @State private var entryAction: GalleryPrivateEntryAction?

    private var startupCompleted: Bool { startupCompletedFor == model.resetGeneration }

    var body: some View {
        ZStack {
            NoctGalleryTheme.background(for: colorScheme)
                .ignoresSafeArea()

            if let settingsError = model.settingsLoadError {
                VStack(spacing: 18) {
                    NoctGalleryMark()
                    Text("Protected settings unavailable").font(.title2.bold())
                    Text(settingsError).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button("Retry") { model.retrySettingsLoad() }.buttonStyle(.borderedProminent)
                    Button("Purge and Reset App", role: .destructive) {
                        showsProtectedSettingsResetConfirmation = true
                    }
                }
                .padding(28)
            } else if !lock.isLoaded || lock.loadFailed || lock.pendingDuress != nil || model.isResetting || model.resetNeedsRetry {
                GalleryLockView()
            } else if !startupCompleted {
                ProgressView("Opening Gallery…")
            } else if lock.configuration == nil {
                NavigationStack { GalleryProtectionView(onboarding: true) }
            } else if !lock.isUnlocked {
                GalleryLockView()
            } else if !model.onboardingCompleted {
                GalleryStartView(isReady: model.privateUnlocked, isOpening: model.isUnlocking, open: completeOnboarding) {
                    Task { await model.unlockPrivate() }
                }
            } else {
                MainTabView(entryAction: $entryAction)
            }
            if scenePhase != .active {
                NoctGalleryTheme.background(for: colorScheme).ignoresSafeArea()
                NoctGalleryMark()
            }
        }
        .id(model.resetGeneration)
        .task(id: model.resetGeneration) {
            let generation = model.resetGeneration
            await model.start()
            guard !Task.isCancelled, generation == model.resetGeneration else { return }
            startupCompletedFor = generation
            if lock.isUnlocked, model.settingsLoadError == nil, !model.resetNeedsRetry {
                _ = await model.unlockPrivate()
            }
        }
        .task(id: lock.pendingDuress?.id) {
            if let plan = lock.pendingDuress { await model.applyDuress(plan) }
        }
        .onChange(of: lock.isUnlocked) { _, unlocked in
            if unlocked {
                guard startupCompleted, model.settingsLoadError == nil, !model.resetNeedsRetry else { return }
                Task { await model.unlockPrivate() }
            } else {
                entryAction = nil
                Task { await model.lockPrivate(lockApp: false) }
            }
        }
        .onChange(of: model.resetGeneration) { _, _ in entryAction = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                entryAction = nil
                lock.lock()
                Task { await model.lockPrivate(lockApp: false) }
            }
            if phase == .active {
                model.refreshPhotosAuthorization()
                lock.activate()
                Task { await model.refreshSmartFeatureAvailability(); await model.refreshInbox(); await model.refreshRecentlyDeleted() }
            }
        }
        .sheet(isPresented: $lock.showsProtectionSettings) {
            NavigationStack { GalleryProtectionView() }
        }
        .sheet(item: rootShareBinding, onDismiss: model.finishShare) { request in
            GalleryShareFlowView(request: request)
        }
        .alert("Noct Gallery", isPresented: errorBinding) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "An unknown error occurred.")
        }
        .confirmationDialog("Permanently remove all Gallery data?",
                            isPresented: $showsProtectedSettingsResetConfirmation) {
            Button("Purge and Reset App", role: .destructive) {
                Task { await model.purgeAndReset() }
            }
        } message: {
            Text("Private media, protection settings, and Gallery preferences will be removed from this device.")
        }
    }

    private func completeOnboarding(_ destination: GalleryStartDestination) {
        guard scenePhase == .active, startupCompleted, lock.isUnlocked, model.privateUnlocked,
              !model.onboardingCompleted, model.settingsLoadError == nil, !model.isResetting else { return }
        model.onboardingCompleted = true
        guard model.settingsLoadError == nil else { return }
        model.selectedTab = destination == .photos ? 0 : 1
        entryAction = destination.privateAction
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil && model.shareRequest == nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }
    private var rootShareBinding: Binding<GalleryShareRequest?> {
        Binding(get: { model.fullscreenPresented ? nil : model.shareRequest }, set: { model.shareRequest = $0 })
    }
}

enum GalleryPrivateEntryAction: Equatable {
    case importFiles, camera
}

private struct MainTabView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Binding var entryAction: GalleryPrivateEntryAction?

    var body: some View {
        TabView(selection: $model.selectedTab) {
            Group {
                if model.canReadLibrary {
                    GalleryView()
                } else {
                    NavigationStack {
                        PhotoPermissionView(status: model.authorizationStatus) {
                            Task { await model.requestAccess() }
                        } openPrivate: {
                            model.selectedTab = 1
                        }
                        .navigationTitle("Photos")
                    }
                }
            }
                .tabItem { Label("Photos", systemImage: "photo.stack") }.tag(0)
            PrivateGalleryView(entryAction: $entryAction)
                .tabItem { Label("Private", systemImage: "lock.rectangle.stack") }.tag(1)
            GallerySettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }.tag(2)
        }
        .tint(NoctGalleryTheme.accent)
    }
}

enum GalleryStartDestination: String {
    case library, files, camera, photos

    var privateAction: GalleryPrivateEntryAction? {
        switch self {
        case .files: .importFiles
        case .camera: .camera
        case .library, .photos: nil
        }
    }
}

struct GalleryStartView: View {
    let isReady: Bool
    let isOpening: Bool
    let open: (GalleryStartDestination) -> Void
    let retry: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    NoctGalleryMark()
                        .padding(.bottom, 4)
                    Text("Your private library")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Gallery encrypts the photos and videos you add on this device.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 10) {
                    Button { open(.library) } label: {
                        Label("Open Private Library", systemImage: "lock.rectangle.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(NoctGalleryTheme.deepWine)
                    .accessibilityIdentifier("start.library")

                    option(.files, "Import from Files", icon: "folder",
                           detail: "Keep an encrypted copy of your originals.")
                    option(.camera, "Open Private Camera", icon: "camera",
                           detail: "Save new captures directly to Gallery.")
                    option(.photos, "Browse Photos", icon: "photo.stack",
                           detail: "Connect your Photos library when you’re ready.")
                }
                .disabled(!isReady)
                if !isReady {
                    Group {
                        if isOpening { ProgressView("Opening Private Library…") }
                        else {
                            Button("Retry Opening Private Library", action: retry)
                                .accessibilityIdentifier("start.retry")
                        }
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 36)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func option(_ destination: GalleryStartDestination, _ title: LocalizedStringKey,
                        icon: String, detail: LocalizedStringKey) -> some View {
        Button { open(destination) } label: {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(colorScheme == .dark ? NoctGalleryTheme.mutedCoral : NoctGalleryTheme.deepWine)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .background(NoctGalleryTheme.surface(for: colorScheme), in: .rect(cornerRadius: 16))
            .contentShape(.rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("start.\(destination.rawValue)")
    }
}

struct PhotoPermissionView: View {
    let status: PHAuthorizationStatus
    let request: () -> Void
    let openPrivate: () -> Void
    @Environment(\.openURL) private var openURL

    private var description: LocalizedStringKey {
        switch status {
        case .authorized, .limited: "Connect Photos to browse the items you’ve allowed Gallery to access."
        case .notDetermined: "Choose which photos and videos Gallery can browse."
        case .denied: "Allow Photos access in Settings to browse your library here."
        case .restricted: "Photos access is restricted on this device."
        @unknown default: "Photos access is unavailable."
        }
    }

    var body: some View {
        ContentUnavailableView {
            Label("Photos Access", systemImage: "photo.stack")
        } description: {
            Text(description)
        } actions: {
            switch status {
            case .authorized, .limited:
                Button("Connect Photos", action: request)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("photos.connect")
            case .notDetermined:
                Button("Allow Photos Access", action: request)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("photos.connect")
            case .denied:
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("photos.settings")
            case .restricted:
                EmptyView()
            @unknown default:
                EmptyView()
            }
            Button("Open Private Library", action: openPrivate)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("photos.openPrivate")
        }
    }
}
