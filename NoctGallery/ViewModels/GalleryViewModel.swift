@preconcurrency import Photos
@preconcurrency import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import SwiftUI

struct PreparedGalleryMedia: Sendable {
    let url: URL
    let fileExtension: String
    let kind: GalleryMediaKind
    let width: Int
    let height: Int
    let duration: Double
    let thumbnail: Data
    var resources: [GalleryOriginalResource] = []
    var originalKind: GalleryOriginalKind?
    var originalCreationDate: Date?
    var sourceMetadata: [GalleryMetadataField] = []
    var frameTimeline: GalleryVideoFrameTimeline?
    var allURLs: [URL] { resources.isEmpty ? [url] : resources.map(\.url) }
}

@MainActor
final class GalleryViewModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var assets: [PhotoAssetRecord] = []
    @Published private(set) var privateAssets: [PhotoAssetRecord] = [] {
        didSet { privateAssetIDs = Set(privateAssets.map(\.id)); searchIndex.update(assets: privateAssets, organization: organization, previous: organization); scheduleVisualIndex() }
    }
    @Published private(set) var organization = GalleryOrganization() {
        didSet {
            privateThumbnailCache.removeAllObjects()
            queryVocabulary = queryInterpreterAvailability.isAvailable ? organization.visualSearchVocabulary : []
            searchIndex.update(assets: privateAssets, organization: organization, previous: oldValue)
        }
    }
    private(set) var searchIndex = GallerySearchIndex()
    @Published var selectedTab = 1
    @Published var fullscreenPresented = false
    @Published private(set) var recentlyDeletedItems: [GalleryDeletedItem] = []
    @Published var importReport: GalleryImportReport?
    private var importCancelled = false
    private(set) var queryVocabulary: [String] = []
    @Published private(set) var storageItems: [String: GalleryStorageItem] = [:]
    @Published private(set) var scratchBytes: Int64 = 0
    @Published private(set) var exportBytes: Int64 = 0
    @Published private(set) var deletedBytes: Int64 = 0
    @Published private(set) var isAnalyzing = false { didSet { if !isAnalyzing { scheduleVisualIndex() } } }
    @Published private(set) var isTagging = false
    @Published private(set) var visualTaggingPaused = false
    @Published private(set) var isUpdatingVisualSearch = false
    @Published private(set) var interpretedSearch: GalleryInterpretedSearch?
    @Published private(set) var interpretingSearchQuery: String?
    @Published private(set) var searchInterpretationMessage: String?
    @Published private(set) var queryInterpreterAvailability: GalleryQueryInterpreterAvailability
    @Published private(set) var analysisProgress: String?
    @Published private(set) var duplicateGroups: [GalleryDuplicateGroup] = []
    @Published private(set) var sharingPresets: [GallerySharingPreset] = []
    @Published private(set) var incomingCount = 0
    @Published private(set) var inboxUnavailable: String?
    private var analysisTask: Task<Void, Never>?
    private var recognitionTask: Task<String, Error>?
    private var visualTagTask: Task<[GalleryVisualTag], Error>?
    private var searchInterpretationTask: Task<GallerySearchQueryPlan, Error>?
    private var searchInterpretationOperation = UUID()
    private var similarityTask: Task<[GalleryDuplicateGroup], Error>?
    private var trackingTask: Task<[UUID: [GalleryCoverKeyframe]], Error>?
    private var trackingOperation = UUID()
    private var timelineTask: Task<GalleryTimelineData, Error>?
    private var timelineOperation = UUID()
    private var detectionTask: Task<[GalleryRedaction], Error>?
    private var detectionOperation = UUID()
    private var inboxPreparation: Task<Int, Error>?
    @Published private(set) var privateUnlocked = false
    @Published private(set) var isUnlocking = false
    @Published private(set) var privateGeneration = UUID()
    @Published private(set) var authorizationStatus: PHAuthorizationStatus
    @Published private(set) var isLoading = false
    @Published private(set) var exportingAssetID: String? { didSet { if exportingAssetID == nil { scheduleVisualIndex() } } }
    @Published private(set) var processingMessage: String?
    @Published private(set) var hasTemporaryShareFiles = false
    @Published var sharePayload: SharePayload?
    @Published var shareRequest: GalleryShareRequest?
    @Published private(set) var isOrganizing = false { didSet { if !isOrganizing { scheduleVisualIndex() } } }
    @Published var errorMessage: String?
    @Published private(set) var isResetting = false
    @Published private(set) var resetNeedsRetry = false
    @Published private(set) var resetGeneration = UUID()
    @Published var cameraMetadataMode: CameraMetadataMode { didSet { persistSettings() } }
    @Published var selectedPresetID: String { didSet { persistSettings() } }
    @Published var randomIncludesEquipment: Bool { didSet { persistSettings() } }
    @Published var randomIncludesLocation: Bool { didSet { persistSettings() } }
    @Published var randomLocationRadius: Double { didSet { persistSettings() } }
    @Published var randomLocationCenter: DecoyLocation? { didSet { persistSettings() } }
    @Published private(set) var presets: [DecoyPreset] = [] { didSet { persistSettings() } }
    @Published var shareOutputFormat: String { didSet { persistSettings() } }
    @Published var shareMaximumDimension: Int { didSet { persistSettings() } }
    @Published var shareLossyQuality: Double { didSet { persistSettings() } }
    @Published var gridDensity: Int { didSet { persistSettings() } }
    @Published var groupByDate: Bool { didSet { persistSettings() } }
    @Published var onboardingCompleted: Bool { didSet { persistSettings() } }
    @Published private(set) var photosConnected: Bool { didSet { persistSettings() } }
    @Published private(set) var settingsLoadError: String?
    private var operationGeneration = UUID()
    let lock: GalleryLockController
    private var lockCleanup: Task<Void, Never>?
    private var conversion: Task<PreparedGalleryMedia, Error>?
    private let library: PhotoLibraryService
    private let exportStore: TemporaryExportStore
    let workStore: MediaWorkStore
    private let privateStore: PrivateMediaStore
    private let sanitizer: ImageSanitizer
    private let settingsStore: GallerySettingsStore
    private var settingsRecord: GallerySettingsRecord
    private var suppressSettingsWrites = false
    private let defaults: UserDefaults
    private let preferencesDomain: String?
    private let incomingInbox: GalleryImportInbox?
    private let incomingKeys: any GalleryInboxKeys
    private let queryInterpreter: any GallerySearchQueryInterpreting
    private var started = false
    private var observesLibraryChanges = false
    private var shareExportLifecycle = ShareExportLifecycle()
    private var activeShareOperation: UUID?
    private var lastReviewCleanup = UUID()
    private var needsWorkCleanup = false
    @Published private var clearingTemporaryExports = false
    private let privateThumbnailCache = NSCache<NSString, UIImage>()
    private var privateAssetIDs: Set<String> = []

    init(library: PhotoLibraryService = PhotoLibraryService(),
         exportStore: TemporaryExportStore = TemporaryExportStore(),
         sanitizer: ImageSanitizer = ImageSanitizer(),
         privateStore: PrivateMediaStore = PrivateMediaStore(),
         workStore: MediaWorkStore = MediaWorkStore(), defaults: UserDefaults = .standard,
         lock: GalleryLockController = GalleryLockController(), preferencesDomain: String? = Bundle.main.bundleIdentifier,
         settingsStore providedSettingsStore: GallerySettingsStore? = nil,
         inbox: GalleryImportInbox? = nil, inboxKeys: any GalleryInboxKeys = GalleryInboxKeyStore(),
         queryInterpreter: any GallerySearchQueryInterpreting = GalleryAIQueryInterpreter()) {
        let store = providedSettingsStore ?? GallerySettingsStore(defaults: defaults)
        let loaded: GallerySettingsRecord
        let loadError: String?
        do { loaded = try store.loadOrMigrate(); loadError = nil }
        catch { loaded = .init(); loadError = error.localizedDescription }
        self.preferencesDomain = preferencesDomain
        self.incomingInbox = inbox
        self.incomingKeys = inboxKeys
        self.queryInterpreter = queryInterpreter
        self.queryInterpreterAvailability = queryInterpreter.availability
        self.lock = lock
        self.library = library
        self.exportStore = exportStore
        self.sanitizer = sanitizer
        self.privateStore = privateStore
        self.workStore = workStore
        self.defaults = defaults
        self.settingsStore = store
        self.settingsRecord = loaded
        self.settingsLoadError = loadError
        self.authorizationStatus = library.authorizationStatus
        self.cameraMetadataMode = loaded.cameraMetadataMode
        self.selectedPresetID = loaded.selectedPresetID
        self.randomIncludesEquipment = loaded.randomIncludesEquipment
        self.randomIncludesLocation = loaded.randomIncludesLocation
        self.randomLocationRadius = loaded.randomLocationRadius
        self.randomLocationCenter = loaded.randomLocationCenter
        self.presets = loaded.presets
        self.sharingPresets = loaded.sharingPresets ?? []
        self.shareOutputFormat = loaded.shareOutputFormat
        self.shareMaximumDimension = loaded.shareMaximumDimension
        self.shareLossyQuality = loaded.shareLossyQuality
        self.gridDensity = loaded.gridDensity ?? 3
        self.groupByDate = loaded.groupByDate ?? true
        self.onboardingCompleted = loaded.onboardingCompleted
        self.photosConnected = loaded.photosConnected
        super.init()
        privateThumbnailCache.totalCostLimit = 24 * 1_024 * 1_024
        privateThumbnailCache.countLimit = 128
        NotificationCenter.default.addObserver(self, selector: #selector(clearPrivateThumbnails), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    deinit {
        if observesLibraryChanges { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func clearPrivateThumbnails() { privateThumbnailCache.removeAllObjects() }

    private func persistSettings() {
        guard !suppressSettingsWrites, settingsLoadError == nil else { return }
        var next = settingsRecord
        next.cameraMetadataMode = cameraMetadataMode
        next.selectedPresetID = selectedPresetID
        next.randomIncludesEquipment = randomIncludesEquipment
        next.randomIncludesLocation = randomIncludesLocation
        next.randomLocationRadius = randomLocationRadius
        next.randomLocationCenter = randomLocationCenter
        next.presets = presets
        next.sharingPresets = sharingPresets
        next.shareOutputFormat = shareOutputFormat
        next.shareMaximumDimension = shareMaximumDimension
        next.shareLossyQuality = shareLossyQuality
        next.gridDensity = gridDensity
        next.groupByDate = groupByDate
        next.onboardingCompleted = onboardingCompleted
        next.photosConnected = photosConnected
        do { try settingsStore.save(next); settingsRecord = next }
        catch {
            settingsLoadError = error.localizedDescription
            errorMessage = error.localizedDescription
        }
    }

    func retrySettingsLoad() {
        do {
            let loaded = try settingsStore.loadOrMigrate()
            suppressSettingsWrites = true
            settingsRecord = loaded
            cameraMetadataMode = loaded.cameraMetadataMode
            selectedPresetID = loaded.selectedPresetID
            randomIncludesEquipment = loaded.randomIncludesEquipment
            randomIncludesLocation = loaded.randomIncludesLocation
            randomLocationRadius = loaded.randomLocationRadius
            randomLocationCenter = loaded.randomLocationCenter
            presets = loaded.presets
            sharingPresets = loaded.sharingPresets ?? []
            shareOutputFormat = loaded.shareOutputFormat
            shareMaximumDimension = loaded.shareMaximumDimension
            shareLossyQuality = loaded.shareLossyQuality
            gridDensity = loaded.gridDensity ?? 3
            groupByDate = loaded.groupByDate ?? true
            onboardingCompleted = loaded.onboardingCompleted
            photosConnected = loaded.photosConnected
            suppressSettingsWrites = false
            settingsLoadError = nil
            errorMessage = nil
            resetGeneration = UUID()
        } catch {
            suppressSettingsWrites = false
            settingsLoadError = error.localizedDescription
        }
    }

    var canReadLibrary: Bool { photosConnected && (authorizationStatus == .authorized || authorizationStatus == .limited) }
    var isProcessing: Bool { exportingAssetID != nil || clearingTemporaryExports }
    var selectedPreset: DecoyPreset? { presets.first { $0.id.uuidString == selectedPresetID } }

    func savePreset(name: String, profile: SyntheticMetadataProfile) {
        guard (try? profile.validated()) != nil else { errorMessage = MetadataForge.ProfileError.invalidProfile.localizedDescription; return }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        let preset = DecoyPreset(name: trimmed.isEmpty ? profile.displayName : trimmed, profile: profile)
        presets.append(preset)
        presets = Array(presets.suffix(30))
        selectedPresetID = preset.id.uuidString
    }

    func deletePreset(_ preset: DecoyPreset) {
        presets.removeAll { $0.id == preset.id }
        if selectedPresetID == preset.id.uuidString { selectedPresetID = ""; cameraMetadataMode = .clean }
    }

    func captureProfile() throws -> SyntheticMetadataProfile? {
        switch cameraMetadataMode {
        case .clean: return nil
        case .random: return MetadataForge.randomProfile(includeLocation: randomIncludesLocation, includeEquipment: randomIncludesEquipment,
            around: randomLocationCenter, radiusKilometers: randomLocationRadius)
        case .preset:
            guard let selectedPreset else { throw MetadataForge.ProfileError.invalidProfile }
            return try selectedPreset.captureProfile()
        }
    }

    func start() async {
        guard !started, !isResetting else { return }
        await refreshSmartFeatureAvailability()
        await lock.load()
        if let plan = lock.pendingDuress { await applyDuress(plan); return }
        guard settingsLoadError == nil else { return }
        if settingsRecord.resetPending { await purgeAndReset(); return }
        started = true
        let generation = operationGeneration
        let practiceCleared = (try? GalleryDuressPractice.removeAbandonedSamples()) != nil
        let vaultReady = (try? await privateStore.resumeResetIfNeeded()) != nil
        guard generation == operationGeneration else { return }
        let temporaryFilesCleared = await cleanTemporaryMedia(endWorkSession: true)
        guard generation == operationGeneration else { return }
        if !practiceCleared || !vaultReady {
            errorMessage = "Local cleanup could not finish. Reopen Gallery to retry."
        } else if !temporaryFilesCleared {
            errorMessage = Self.temporaryCleanupError
        }
        await refreshInbox()
        reload()
    }

    func requestAccess() async {
        guard !isResetting else { return }
        let generation = operationGeneration
        let status = await library.requestAuthorization()
        guard generation == operationGeneration else { return }
        photosConnected = status == .authorized || status == .limited
        reload()
    }

    func refreshPhotosAuthorization() {
        if authorizationStatus != library.authorizationStatus { reload() }
    }

    func reload() {
        guard started, !isResetting, !resetNeedsRetry, settingsLoadError == nil, lock.pendingDuress == nil else { return }
        let status = library.authorizationStatus
        if authorizationStatus != status { authorizationStatus = status }
        guard canReadLibrary, lock.isUnlocked, lockCleanup == nil else {
            if !assets.isEmpty { assets = [] }
            return
        }
        beginObservingLibraryChangesIfNeeded()
        isLoading = true
        assets = library.fetchAssets()
        isLoading = false
    }

    @discardableResult
    func unlockPrivate() async -> Bool {
        await lockCleanup?.value
        await refreshSmartFeatureAvailability()
        guard lock.isUnlocked, !isResetting, !isUnlocking else { return false }
        if privateUnlocked { return true }
        isUnlocking = true
        defer { isUnlocking = false }
        let generation = operationGeneration
        do {
            let items = try await privateStore.unlock()
            let deleted = try await privateStore.recentlyDeleted()
            let organization = try await privateStore.organization()
            guard generation == operationGeneration, lock.isUnlocked else { await privateStore.lock(); return false }
            privateAssets = items
            self.organization = organization
            recentlyDeletedItems = deleted
            privateUnlocked = true
            privateGeneration = UUID()
            scheduleVisualIndex()
            await refreshStorage()
            guard generation == operationGeneration, privateUnlocked, lock.isUnlocked else { return false }
            reload()
            return true
        } catch {
            await privateStore.lock()
            if generation == operationGeneration { errorMessage = error.localizedDescription }
            return false
        }
    }

    func lockPrivate(lockApp: Bool = true) async {
        if lockApp { lock.lock() }
        if let lockCleanup { await lockCleanup.value; return }
        operationGeneration = UUID()
        privateGeneration = UUID()
        privateUnlocked = false
        privateAssets = []
        organization = .init()
        recentlyDeletedItems = []; importReport = nil; importCancelled = true
        fullscreenPresented = false
        errorMessage = nil
        privateThumbnailCache.removeAllObjects()
        storageItems = [:]; scratchBytes = 0; exportBytes = 0; deletedBytes = 0; duplicateGroups = []
        let activeAnalysis = analysisTask, activeRecognition = recognitionTask, activeSimilarity = similarityTask
        let activeTracking = trackingTask
        let activeTimeline = timelineTask
        activeTimeline?.cancel()
        let activeVisualTags = visualTagTask
        let activeDetection = detectionTask
        let activeQuery = searchInterpretationTask
        clearSearchInterpretation()
        activeAnalysis?.cancel(); activeRecognition?.cancel(); activeSimilarity?.cancel(); activeTracking?.cancel()
        activeVisualTags?.cancel()
        activeDetection?.cancel()
        isAnalyzing = false; isTagging = false; analysisProgress = nil
        isUpdatingVisualSearch = false
        isOrganizing = false
        assets = []
        let activeConversion = conversion
        activeConversion?.cancel()
        conversion = nil
        exportingAssetID = nil
        processingMessage = nil
        finishShare()
        library.clearCachedImages()
        let cleanup = Task { [privateStore] in
            await privateStore.lock()
            // Wait for workers to release their media before removing scratch data.
            _ = try? await activeConversion?.value
            _ = await activeAnalysis?.value
            _ = try? await activeRecognition?.value
            _ = try? await activeSimilarity?.value
            _ = try? await activeTracking?.value
            _ = try? await activeTimeline?.value
            timelineTask = nil
            _ = try? await activeVisualTags?.value
            _ = try? await activeDetection?.value
            _ = try? await activeQuery?.value
            analysisTask = nil; recognitionTask = nil; similarityTask = nil; trackingTask = nil
            visualTagTask = nil
            detectionTask = nil
            searchInterpretationTask = nil
            if !(await cleanTemporaryMedia(endWorkSession: true)) { errorMessage = Self.temporaryCleanupError }
        }
        lockCleanup = cleanup
        await cleanup.value
        lockCleanup = nil
    }

    func applyDuress(_ plan: GalleryDuressPlan) async {
        guard !isResetting else { return }
        isResetting = true
        let background = UIApplication.shared.beginBackgroundTask(withName: "Finish local storage update")
        defer {
            isResetting = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        await lockPrivate(lockApp: false)
        assets = []
        suppressSettingsWrites = true
        presets = []
        sharingPresets = []
        if observesLibraryChanges { PHPhotoLibrary.shared().unregisterChangeObserver(self); observesLibraryChanges = false }
        do {
            try await privateStore.applyDuress(plan)
            try await resetImportInbox()
            try await exportStore.reset()
            try await workStore.reset()
            cameraMetadataMode = .clean
            randomIncludesEquipment = true; randomIncludesLocation = false; randomLocationCenter = nil; randomLocationRadius = 5
            selectedPresetID = ""
            shareOutputFormat = GalleryOutputFormat.heic.rawValue
            shareMaximumDimension = 8_192
            shareLossyQuality = 0.90
            gridDensity = 3; groupByDate = true; selectedTab = 1
            photosConnected = false
            onboardingCompleted = plan.action == .retainDecoys
            var replacementSettings = GallerySettingsRecord()
            replacementSettings.onboardingCompleted = onboardingCompleted
            try settingsStore.save(replacementSettings)
            settingsRecord = replacementSettings
            settingsLoadError = nil
            if let domain = preferencesDomain { defaults.removePersistentDomain(forName: domain) }
            try await lock.finishDuress(plan, unlock: UIApplication.shared.applicationState == .active)
            needsWorkCleanup = false
            hasTemporaryShareFiles = false
            errorMessage = nil
            started = false
            resetGeneration = UUID()
        } catch {
            errorMessage = "Unable to finish setup. Close and reopen Gallery to retry."
        }
        suppressSettingsWrites = false
    }

    func thumbnail(for asset: PhotoAssetRecord, targetSize: CGSize) async -> UIImage? {
        guard lock.isUnlocked, !Task.isCancelled else { return nil }
        if asset.source == .photos {
            guard canReadLibrary else { return nil }
            let session = operationGeneration
            let image = try? await library.thumbnail(for: asset, targetSize: targetSize)
            guard session == operationGeneration, lock.isUnlocked, canReadLibrary, !Task.isCancelled else { return nil }
            return image
        }
        guard privateUnlocked, privateAssetIDs.contains(asset.id) else { return nil }
        let generation = privateGeneration
        let recipe = organization.items[asset.id]?.photoEdits
        let recipeKey = (try? JSONEncoder().encode(recipe).base64EncodedString()) ?? ""
        let cacheKey = (asset.id + (max(targetSize.width, targetSize.height) > 600 ? ":large:" : ":grid:") + recipeKey) as NSString
        if let image = privateThumbnailCache.object(forKey: cacheKey) { return image }
        func cache(_ image: UIImage) -> UIImage? {
            guard generation == privateGeneration, lock.isUnlocked, privateUnlocked, !Task.isCancelled, privateAssetIDs.contains(asset.id),
                  organization.items[asset.id]?.photoEdits == recipe else { return nil }
            privateThumbnailCache.setObject(image, forKey: cacheKey, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
            return image
        }
        if asset.kind == .photo, max(targetSize.width, targetSize.height) > 600 {
            do {
                let url = try await privateSourceURL(asset)
                let source = CGImageSourceCreateWithURL(url as CFURL, nil)
                let image = source.flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2_000
                ] as CFDictionary) }
                await releaseWorkFile(url)
                guard generation == privateGeneration, let image else { return nil }
                let rendered = try await Task.detached { try recipe?.apply(to: image) ?? image }.value
                guard generation == privateGeneration else { return nil }
                return cache(UIImage(cgImage: rendered))
            } catch { return nil }
        }
        guard let data = try? await privateStore.thumbnail(id: asset.id), generation == privateGeneration else { return nil }
        guard let image = UIImage(data: data)?.cgImage else { return nil }
        let rendered = try? await Task.detached { try recipe?.apply(to: image) ?? image }.value
        guard generation == privateGeneration, let rendered else { return nil }
        return cache(UIImage(cgImage: rendered))
    }

    func player(for asset: PhotoAssetRecord, motion: Bool = false) async throws -> (AVPlayer, URL?) {
        guard lock.isUnlocked else { throw PrivateMediaStore.StoreError.locked }
        try Task.checkCancellation()
        let session = operationGeneration
        if asset.source == .photos {
            guard canReadLibrary else { throw PrivateMediaStore.StoreError.locked }
            let video = try await library.videoAsset(for: asset)
            guard session == operationGeneration, lock.isUnlocked, canReadLibrary, !Task.isCancelled else { throw CancellationError() }
            return (AVPlayer(playerItem: AVPlayerItem(asset: video)), nil)
        }
        let url = try await privateSourceURL(asset, role: motion ? .pairedVideo : nil)
        do {
            guard session == operationGeneration, lock.isUnlocked, privateUnlocked, privateAssetIDs.contains(asset.id),
                  !Task.isCancelled else { throw CancellationError() }
            return (AVPlayer(playerItem: AVPlayerItem(asset: try GalleryLocalMovie.asset(at: url))), url)
        } catch {
            await releaseWorkFile(url)
            throw error
        }
    }

    func timeline(for asset: PhotoAssetRecord) async throws -> GalleryTimelineData {
        guard privateUnlocked, lock.isUnlocked else { throw PrivateMediaStore.StoreError.locked }
        let generation = operationGeneration
        let operation = UUID()
        timelineTask?.cancel()
        timelineOperation = operation
        defer { if timelineOperation == operation { timelineTask = nil } }
        var source: URL?
        do {
            let video: AVAsset
            if asset.source == .privateLibrary { source = try await privateSourceURL(asset); video = try GalleryLocalMovie.asset(at: source!) }
            else { video = try await library.videoAsset(for: asset) }
            try Task.checkCancellation()
            guard timelineOperation == operation, generation == operationGeneration, privateUnlocked else { throw CancellationError() }
            let worker = Task.detached(priority: .utility) { try await GalleryTimelineAnalysis.load(video) }
            timelineTask = worker
            let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            if let source { await releaseWorkFile(source) }
            guard timelineOperation == operation, generation == operationGeneration, privateUnlocked, !Task.isCancelled else { throw CancellationError() }
            return result
        } catch { if let source { await releaseWorkFile(source) }; throw error }
    }

    private func privateSourceURL(_ asset: PhotoAssetRecord, role: GalleryResourceRole? = nil) async throws -> URL {
        guard privateUnlocked, lock.isUnlocked else { throw PrivateMediaStore.StoreError.locked }
        try Task.checkCancellation()
        let privateSession = try await privateStore.currentSession()
        let workSession = await workStore.currentSession()
        let resources = try await privateStore.resources(id: asset.id)
        guard let resource = role == nil ? resources.first : resources.first(where: { $0.role == role }) else { throw PrivateMediaStore.StoreError.invalidRecord }
        let suffix = resource.fileExtension
        let url = try await workStore.allocate(extension: suffix, session: workSession)
        try await privateStore.materialize(id: asset.id, resourceID: resource.id, to: url, session: privateSession)
        return url
    }

    private func process(asset: PhotoAssetRecord, configuration: ImageSanitizer.Configuration,
                         profile: SyntheticMetadataProfile?, edits: GalleryShareEdits = .init()) async throws -> PreparedGalleryMedia {
        var source: URL?
        do {
            if asset.source == .privateLibrary { source = try await privateSourceURL(asset) }
            let session = await workStore.currentSession()
            let result: PreparedGalleryMedia
            if asset.kind == .photo {
                let data: Data
                if let source { data = try boundedPhotoData(source) }
                else { data = try await library.originalData(for: asset) }
                result = try await processPhoto(data, configuration: configuration, profile: profile, session: session, edits: edits)
            } else {
                let video: AVAsset
                if let source { video = try GalleryLocalMovie.asset(at: source) }
                else { video = try await library.videoAsset(for: asset) }
                result = try await processVideo(video, profile: profile, session: session, edits: edits)
            }
            if let source { await releaseWorkFile(source) }
            return result
        } catch { if let source { await releaseWorkFile(source) }; throw error }
    }

    private func processPhoto(_ data: Data, configuration: ImageSanitizer.Configuration,
                              profile: SyntheticMetadataProfile?, session: UUID, edits: GalleryShareEdits = .init()) async throws -> PreparedGalleryMedia {
        let store = workStore
        let sanitizer = sanitizer
        let task = Task.detached(priority: .userInitiated) {
            let sourceMetadata = try GalleryExportInspection.photoFields(data)
            let image = try sanitizer.sanitize(data, configuration: configuration, syntheticMetadata: profile, edits: edits)
            try Task.checkCancellation()
            let url = try await store.write(image.data, extension: image.fileExtension, session: session)
            do {
                var thumbnailConfiguration = ImageSanitizer.Configuration()
                thumbnailConfiguration.maximumOutputDimension = 600
                thumbnailConfiguration.outputFormat = .jpeg
                let thumbnail = try sanitizer.sanitize(image.data, configuration: thumbnailConfiguration).data
                return PreparedGalleryMedia(url: url, fileExtension: image.fileExtension, kind: .photo,
                    width: image.pixelWidth, height: image.pixelHeight, duration: 0, thumbnail: thumbnail, sourceMetadata: sourceMetadata)
            } catch { try? await store.remove(url); throw error }
        }
        conversion = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func processVideo(_ asset: AVAsset, profile: SyntheticMetadataProfile?, session: UUID, edits: GalleryShareEdits = .init()) async throws -> PreparedGalleryMedia {
        let store = workStore
        let task = Task.detached(priority: .userInitiated) {
            let url = try await store.allocate(extension: "mov", session: session)
            do {
                let sourceMetadata = try await GalleryExportInspection.videoFields(asset)
                let video = try await VideoSanitizer.sanitize(asset: asset, to: url, profile: profile, edits: edits)
                let thumbnail = try await VideoSanitizer.thumbnail(url: url)
                return PreparedGalleryMedia(url: url, fileExtension: "mov", kind: .video,
                    width: video.pixelWidth, height: video.pixelHeight, duration: video.duration, thumbnail: thumbnail,
                    sourceMetadata: sourceMetadata, frameTimeline: video.frameTimeline)
            } catch { try? await store.remove(url); throw error }
        }
        conversion = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func prepareShare(asset: PhotoAssetRecord, configuration: ImageSanitizer.Configuration,
                      syntheticMetadata: SyntheticMetadataProfile?) async {
        await prepareShares(assets: [asset], configuration: configuration, profile: syntheticMetadata)
    }

    func beginShare(_ assets: [PhotoAssetRecord], profile: SyntheticMetadataProfile? = nil) {
        guard lock.isUnlocked, !isProcessing, !isResetting, !assets.isEmpty else { return }
        guard assets.count <= 20 else { errorMessage = "Choose up to 20 items per share."; return }
        errorMessage = nil
        shareRequest = GalleryShareRequest(assets: assets, profile: profile)
    }

    func prepareShares(assets: [PhotoAssetRecord], configuration: ImageSanitizer.Configuration,
                       profile: SyntheticMetadataProfile?, edits: GalleryShareEdits = .init(),
                       itemEdits: [String: GalleryShareEdits] = [:], requestID: UUID? = nil) async {
        guard lock.isUnlocked, !isResetting, !isProcessing, sharePayload == nil,
              !assets.isEmpty, assets.count <= 20, requestID.map({ $0 == shareRequest?.id }) != false else { return }
        // Batch defaults can set output quality or mute audio. Spatial and timed edits belong to one source.
        guard itemEdits.count <= assets.count, (assets.count == 1 || !edits.hasSpatialOrTimedEdits),
              Set(itemEdits.keys).isSubset(of: Set(assets.map(\.id))) else {
            errorMessage = "The share edits do not match the selected items."
            return
        }
        let generation = operationGeneration
        let operation = UUID()
        activeShareOperation = operation
        exportingAssetID = assets[0].id
        defer {
            if activeShareOperation == operation { activeShareOperation = nil }
            if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil }
        }
        let exportSession = await exportStore.currentSession()
        let exportLimit = edits.videoMaximumEdge > 1_920 || edits.videoMaximumFrameRate > 30 ? PrivateMediaStore.maximumBytes : 512 * 1_024 * 1_024
        var prepared: PreparedGalleryMedia?
        var exports: [URL] = []
        var itemNumber = 1
        do {
            var reviewed: [GalleryReviewedExport] = []
            var total = 0
            for (index, asset) in assets.enumerated() {
                try Task.checkCancellation()
                guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
                itemNumber = index + 1
                processingMessage = assets.count == 1 ? "Preparing your preview…" : "Preparing \(itemNumber) of \(assets.count)…"
                var sourceEdits = itemEdits[asset.id] ?? edits
                sourceEdits.videoMaximumEdge = edits.videoMaximumEdge
                sourceEdits.videoMaximumFrameRate = edits.videoMaximumFrameRate
                sourceEdits.removeAudio = sourceEdits.removeAudio || edits.removeAudio
                if asset.source == .privateLibrary, asset.kind == .photo, sourceEdits.photoEdits == nil {
                    sourceEdits.photoEdits = organization.items[asset.id]?.photoEdits
                }
                let media = try await process(asset: asset, configuration: configuration, profile: profile, edits: sourceEdits)
                prepared = media
                guard generation == operationGeneration else { throw CancellationError() }
                let url: URL
                if media.kind == .video { url = try await exportStore.adoptVideo(media.url, session: exportSession) }
                else {
                    let image = SanitizedImage(data: try Data(contentsOf: media.url), sourceByteCount: 0,
                        pixelWidth: media.width, pixelHeight: media.height, outputUTType: "", fileExtension: media.fileExtension,
                        sha256: "", removedMetadataKeys: [])
                    url = try await exportStore.write(image, session: exportSession)
                }
                exports.append(url)
                await releaseWorkFile(media.url)
                prepared = nil
                let inspection = try await GalleryExportInspection.inspect(url: url, kind: media.kind)
                guard inspection.byteCount <= exportLimit - total else { throw PrivateMediaStore.StoreError.mediaTooLarge }
                total += inspection.byteCount
                reviewed.append(.init(sourceID: asset.id, url: url, kind: media.kind,
                                      inspection: inspection, originalMetadata: media.sourceMetadata, frameTimeline: media.frameTimeline))
            }
            try Task.checkCancellation()
            guard generation == operationGeneration, lock.isUnlocked, let first = reviewed.first else { throw CancellationError() }
            hasTemporaryShareFiles = true
            shareExportLifecycle.present(exports)
            sharePayload = SharePayload(url: first.url, syntheticProfile: profile, items: reviewed)
        } catch {
            if let prepared { await releaseWorkFile(prepared.url) }
            let removed = await discardReviewFiles(exports)
            if generation == operationGeneration, !(error is CancellationError) {
                let issue = assets.count == 1 ? error.localizedDescription : "Item \(itemNumber): \(error.localizedDescription)"
                errorMessage = removed ? issue : "\(issue) \(Self.reviewCleanupError)"
            }
        }
    }

    func shareEditorImage(for asset: PhotoAssetRecord, time: Double = 0, photoEdits: GalleryPhotoEdits? = nil,
                          maximumDimension: Int = 1_600, exactVideoTime: CMTime? = nil) async throws -> UIImage {
        guard lock.isUnlocked else { throw PrivateMediaStore.StoreError.locked }
        let generation = operationGeneration
        var source: URL?
        do {
            try Task.checkCancellation()
            if asset.source == .privateLibrary { source = try await privateSourceURL(asset) }
            try Task.checkCancellation()
            let image: UIImage
            if asset.kind == .photo {
                let data: Data
                if let source { data = try boundedPhotoData(source) } else { data = try await library.originalData(for: asset) }
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    var config = ImageSanitizer.Configuration()
                    config.maximumOutputDimension = min(4_096, max(512, maximumDimension)); config.outputFormat = .jpeg
                    return try ImageSanitizer().sanitize(data, configuration: config, edits: .init(photoEdits: photoEdits)).data
                }
                let preview = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let decoded = UIImage(data: preview) else { throw ImageSanitizer.SanitizationError.decodeFailed }
                image = decoded
            } else {
                let video: AVAsset
                if let source { video = try GalleryLocalMovie.asset(at: source) } else { video = try await library.videoAsset(for: asset) }
                if let exactVideoTime {
                    let frame = try await VideoSanitizer.sourceFrame(for: video, at: exactVideoTime, maximumDimension: maximumDimension)
                    image = UIImage(cgImage: frame)
                } else {
                    let generator = AVAssetImageGenerator(asset: video)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 1_600, height: 1_600)
                    generator.requestedTimeToleranceBefore = .zero
                    generator.requestedTimeToleranceAfter = .zero
                    guard time.isFinite, (0...600).contains(time) else { throw VideoSanitizer.VideoError.unsupported }
                    let requested = CMTime(value: Int64((time * 600_000).rounded(.up)), timescale: 600_000)
                    let result = try await generator.image(at: requested)
                    image = UIImage(cgImage: result.image)
                }
            }
            if let source { await releaseWorkFile(source) }
            try Task.checkCancellation()
            guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
            return image
        } catch { if let source { await releaseWorkFile(source) }; throw error }
    }

    @discardableResult
    func saveToPrivate(asset: PhotoAssetRecord, profile: SyntheticMetadataProfile?, replace: Bool = false) async -> Bool {
        guard !isResetting, !isProcessing else { return false }
        guard !replace || asset.originalKind == nil else {
            errorMessage = "Edit metadata on a shared copy to keep all original components intact."
            return false
        }
        guard await unlockPrivate() else { return false }
        let generation = operationGeneration
        exportingAssetID = asset.id
        processingMessage = "Preparing an encrypted private copy…"
        defer { if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil } }
        do {
            let session = try await privateStore.currentSession()
            let media = try await process(asset: asset, configuration: ImageSanitizer.Configuration(), profile: profile)
            do {
                guard generation == operationGeneration else { throw CancellationError() }
                let saved = try await keep(media, profile: profile, session: session)
                if replace && asset.source == .privateLibrary {
                    try await privateStore.copyOrganization(from: asset.id, to: saved.id, session: session)
                    try await lock.replaceDecoy(asset.id, with: saved.id)
                    try await privateStore.delete(id: asset.id, session: session)
                }
                let updated = try await privateStore.list()
                let updatedOrganization = try await privateStore.organization()
                if generation == operationGeneration { privateAssets = updated; organization = updatedOrganization }
            } catch { await releaseWorkFile(media.url); throw error }
            await releaseWorkFile(media.url)
            return true
        } catch {
            if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription }
            return false
        }
    }

    func moveToPrivate(asset: PhotoAssetRecord, savedCopyID: String? = nil) async -> PrivateGalleryMove.Result? {
        guard asset.source == .photos, !isResetting, !isProcessing, await unlockPrivate() else { return nil }
        let generation = operationGeneration
        exportingAssetID = asset.id
        processingMessage = "Saving the original privately…"
        defer { if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil } }
        var sources: [URL] = []
        do {
            let session = try await privateStore.currentSession()
            let workSession = await workStore.currentSession()
            let transfer = Task { try await library.originalFile(for: asset, workStore: workStore, session: workSession) }
            conversion = transfer
            let media = try await transfer.value
            sources = media.allURLs
            guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
            let result = try await PrivateGalleryMove.perform(save: {
                if let savedCopyID {
                    guard let existing = try await self.privateStore.list().first(where: { $0.id == savedCopyID }) else {
                        throw PrivateMediaStore.StoreError.invalidRecord
                    }
                    return existing
                }
                return try await self.keep(media, profile: nil, session: session)
            }, verify: { saved in
                self.processingMessage = "Checking the saved original…"
                try await self.privateStore.verifyOriginal(id: saved.id, originals: media.resources, session: session)
            }, mayDelete: {
                generation == self.operationGeneration && self.privateUnlocked && self.lock.isUnlocked && !self.isResetting
            }, deleteOriginal: {
                self.processingMessage = "Confirm removal in Photos…"
                try await self.library.deleteOriginal(asset)
            })
            for url in media.allURLs { await releaseWorkFile(url) }
            let updated = try await privateStore.list()
            if generation == operationGeneration {
                privateAssets = updated
                if result.originalRemoved {
                    assets.removeAll { $0.id == asset.id }
                } else if let error = result.error {
                    let nsError = error as NSError
                    if error is CancellationError || (nsError.domain == PHPhotosErrorDomain && nsError.code == PHPhotosError.Code.userCancelled.rawValue) {
                        errorMessage = "The private copy is saved. The Photos original was kept."
                    } else {
                        errorMessage = "The Photos original was kept. \(error.localizedDescription)"
                    }
                }
            }
            return result
        } catch {
            for url in sources { await releaseWorkFile(url) }
            if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription }
            return nil
        }
    }

    func saveCapture(photo: Data?, video: URL?, profile: SyntheticMetadataProfile?) async throws {
        guard privateUnlocked, lock.isUnlocked, !isProcessing, !isResetting else { throw PrivateMediaStore.StoreError.locked }
        try Task.checkCancellation()
        let generation = operationGeneration
        exportingAssetID = "camera"
        processingMessage = "Saving to your private gallery…"
        defer { if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil } }
        let session = try await privateStore.currentSession()
        let workSession = await workStore.currentSession()
        try Task.checkCancellation()
        guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
        let media: PreparedGalleryMedia
        if let photo { media = try await processPhoto(photo, configuration: ImageSanitizer.Configuration(), profile: profile, session: workSession) }
        else if let video { media = try await processVideo(GalleryLocalMovie.asset(at: video), profile: profile, session: workSession) }
        else { throw PrivateCameraEngine.CameraError.captureFailed }
        do {
            try Task.checkCancellation()
            guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
            let saved = try await keep(media, profile: profile, session: session)
            if generation == operationGeneration, lock.isUnlocked, !privateAssetIDs.contains(saved.id) {
                let date = saved.creationDate ?? .distantPast
                let position = privateAssets.firstIndex { ($0.creationDate ?? .distantPast) < date } ?? privateAssets.endIndex
                privateAssets.insert(saved, at: position)
            }
        } catch {
            await releaseWorkFile(media.url)
            throw error
        }
        await releaseWorkFile(media.url)
    }

    private func keep(_ media: PreparedGalleryMedia, profile: SyntheticMetadataProfile?, session: UUID) async throws -> PhotoAssetRecord {
        if !media.resources.isEmpty {
            return try await privateStore.saveOriginal(resources: media.resources, originalKind: media.originalKind,
                creationDate: media.originalCreationDate, kind: media.kind, width: media.width, height: media.height,
                duration: media.duration, thumbnail: media.thumbnail, session: session)
        }
        return try await privateStore.save(file: media.url, fileExtension: media.fileExtension, kind: media.kind,
            width: media.width, height: media.height, duration: media.duration, thumbnail: media.thumbnail,
            profile: profile, session: session)
    }

    func deletePrivate(_ asset: PhotoAssetRecord) async {
        guard asset.source == .privateLibrary else { return }
        await deletePrivateItems([asset.id])
    }

    @discardableResult
    func organize(_ ids: Set<String>, edit: GalleryOrganizationEdit) async -> Bool {
        guard privateUnlocked, lock.isUnlocked, !isResetting, !isProcessing, !isOrganizing else { return false }
        let generation = privateGeneration
        isOrganizing = true
        defer { if generation == privateGeneration { isOrganizing = false } }
        do {
            let session = try await privateStore.currentSession()
            guard generation == privateGeneration, lock.isUnlocked else { return false }
            let value = try await privateStore.organize(ids: ids, edit: edit, session: session)
            guard generation == privateGeneration, lock.isUnlocked else { return false }
            organization = value
            return true
        } catch {
            if generation == privateGeneration, lock.isUnlocked { errorMessage = error.localizedDescription }
            return false
        }
    }

    func saveAlbum(id: UUID? = nil, name: String) async {
        guard privateUnlocked, !isResetting, !isProcessing, !isOrganizing else { return }
        let generation = operationGeneration
        isOrganizing = true
        defer { isOrganizing = false }
        do {
            let session = try await privateStore.currentSession()
            let value = try await privateStore.saveAlbum(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), session: session)
            if generation == operationGeneration { organization = value }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func deleteAlbum(_ id: UUID) async {
        guard privateUnlocked, !isResetting, !isProcessing, !isOrganizing else { return }
        let generation = operationGeneration
        isOrganizing = true
        defer { isOrganizing = false }
        do {
            let session = try await privateStore.currentSession()
            let value = try await privateStore.deleteAlbum(id: id, session: session)
            if generation == operationGeneration { organization = value }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func editSmartAlbums(_ change: GallerySmartAlbumChange) async throws {
        guard privateUnlocked, !isResetting, !isProcessing, !isOrganizing else { throw CancellationError() }
        let generation = operationGeneration
        isOrganizing = true
        defer { if generation == operationGeneration { isOrganizing = false } }
        let session = try await privateStore.currentSession()
        guard generation == operationGeneration, privateUnlocked else { throw CancellationError() }
        let value = try await privateStore.editSmartAlbums(change, session: session)
        guard generation == operationGeneration, privateUnlocked else { throw CancellationError() }
        organization = value
    }

    func deletePrivateItems(_ ids: Set<String>) async {
        guard !ids.isEmpty, ids.count <= 500 else { errorMessage = "Choose between 1 and 500 items at a time."; return }
        guard privateUnlocked, !isResetting, !isProcessing, !isOrganizing else { return }
        let generation = operationGeneration
        errorMessage = nil; isOrganizing = true
        defer { if generation == operationGeneration { isOrganizing = false } }
        do {
            let session = try await privateStore.currentSession()
            for id in ids {
                try await lock.replaceDecoy(id, with: nil)
                guard generation == operationGeneration, privateUnlocked else { throw CancellationError() }
            }
            try await privateStore.remove(ids: ids, session: session)
            let items = try await privateStore.list()
            let index = try await privateStore.organization()
            let deleted = try await privateStore.recentlyDeleted()
            if generation == operationGeneration, privateUnlocked { privateAssets = items; organization = index; recentlyDeletedItems = deleted }
        } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
    }

    func copyPhotosToPrivate(_ assets: [PhotoAssetRecord]) async {
        guard assets.count <= 20 else { errorMessage = "Choose up to 20 items per copy."; return }
        let generation = operationGeneration
        for asset in assets {
            guard generation == operationGeneration, lock.isUnlocked, await saveToPrivate(asset: asset, profile: nil) else { return }
        }
    }

    func refreshRecentlyDeleted() async {
        guard privateUnlocked, !isProcessing, !isOrganizing, !isResetting else { return }
        let generation = operationGeneration
        do {
            try await privateStore.purgeExpiredDeleted()
            let index = try await privateStore.organization(), deleted = try await privateStore.recentlyDeleted()
            if generation == operationGeneration, privateUnlocked { organization = index; recentlyDeletedItems = deleted }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func deletedThumbnail(for item: GalleryDeletedItem) async -> UIImage? {
        guard privateUnlocked, lock.isUnlocked, !Task.isCancelled else { return nil }
        let generation = privateGeneration
        do {
            let data = try await privateStore.deletedThumbnail(id: item.id, session: privateStore.currentSession())
            guard generation == privateGeneration, privateUnlocked, lock.isUnlocked, !Task.isCancelled,
                  recentlyDeletedItems.contains(where: { $0.id == item.id }) else { return nil }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        } catch { return nil }
    }

    func setRecentlyDeleted(enabled: Bool, emptyFirst: Bool = false) async {
        await editRecentlyDeleted { store, session in
            if emptyFirst { try await store.emptyRecentlyDeleted(session: session) }
            _ = try await store.setRecentlyDeleted(enabled: enabled, session: session)
        }
    }

    func restoreRecentlyDeleted(_ ids: Set<String>) async {
        await editRecentlyDeleted { store, session in try await store.restoreDeleted(ids: ids, session: session) }
    }

    func permanentlyDeleteRecentlyDeleted(_ ids: Set<String>? = nil) async {
        await editRecentlyDeleted { store, session in try await store.emptyRecentlyDeleted(ids: ids, session: session) }
    }

    private func editRecentlyDeleted(_ operation: (PrivateMediaStore, UUID) async throws -> Void) async {
        guard privateUnlocked, !isProcessing, !isOrganizing, !isResetting else { return }
        let generation = operationGeneration
        isOrganizing = true
        defer { isOrganizing = false }
        do {
            let session = try await privateStore.currentSession()
            try await operation(privateStore, session)
            let items = try await privateStore.list(), index = try await privateStore.organization()
            let deleted = try await privateStore.recentlyDeleted()
            if generation == operationGeneration, privateUnlocked { privateAssets = items; organization = index; recentlyDeletedItems = deleted }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func purgeAndReset(defaults override: UserDefaults? = nil, domain: String? = Bundle.main.bundleIdentifier) async {
        guard !isResetting else { return }
        let preferences = override ?? defaults
        do {
            var pending = settingsRecord
            pending.resetPending = true
            try settingsStore.save(pending)
            settingsRecord = pending
        } catch {
            errorMessage = "Protected reset state is unavailable. Unlock the device and retry."
            return
        }
        resetNeedsRetry = true
        isResetting = true
        suppressSettingsWrites = true
        await lockPrivate()
        defer { suppressSettingsWrites = false; isResetting = false }
        started = false
        if observesLibraryChanges { PHPhotoLibrary.shared().unregisterChangeObserver(self); observesLibraryChanges = false }
        sharePayload = nil
        _ = shareExportLifecycle.dismiss()
        assets = []
        library.clearCachedImages()
        do {
            try await privateStore.reset()
            try await resetImportInbox()
            try await lock.reset()
            try await exportStore.reset()
            try await workStore.reset()
            needsWorkCleanup = false
            hasTemporaryShareFiles = false
            presets = []
            sharingPresets = []
            cameraMetadataMode = .clean
            randomIncludesEquipment = true; randomIncludesLocation = false; randomLocationCenter = nil; randomLocationRadius = 5
            selectedPresetID = ""
            shareOutputFormat = GalleryOutputFormat.heic.rawValue
            shareMaximumDimension = 8_192
            shareLossyQuality = 0.90
            gridDensity = 3; groupByDate = true; selectedTab = 1
            onboardingCompleted = false
            photosConnected = false
            try settingsStore.purge()
            settingsRecord = .init()
            if let domain { preferences.removePersistentDomain(forName: domain) }
            resetNeedsRetry = false
            errorMessage = nil
            resetGeneration = UUID()
        } catch {
            hasTemporaryShareFiles = true
            errorMessage = "Reset could not finish. Retry Purge and Reset App in Settings."
        }
    }

    func refreshInbox() async {
        guard !isResetting, !resetNeedsRetry, settingsLoadError == nil, lock.pendingDuress == nil, inboxPreparation == nil else { return }
        let generation = operationGeneration
        defer { inboxPreparation = nil }
        do {
            guard let inbox = incomingInbox else { throw GalleryImportInbox.InboxError.unavailable }
            let key = try incomingKeys.loadOrCreate()
            let task = Task.detached {
                try Task.checkCancellation()
                try inbox.publish(key.publicKey.rawRepresentation)
                try Task.checkCancellation()
                return try inbox.pending().count
            }
            inboxPreparation = task
            let count = try await task.value
            if generation == operationGeneration { incomingCount = count; inboxUnavailable = nil }
        } catch { if generation == operationGeneration { inboxUnavailable = error.localizedDescription } }
    }

    func discardIncoming() async {
        guard privateUnlocked, !isProcessing else { return }
        do {
            guard let inbox = incomingInbox else { throw GalleryImportInbox.InboxError.unavailable }
            for url in try await Task.detached(operation: { try inbox.pending() }).value { try await Task.detached { try inbox.remove(url) }.value }
            await refreshInbox()
        } catch { errorMessage = error.localizedDescription }
    }

    private func resetImportInbox() async throws {
        inboxPreparation?.cancel()
        _ = try? await inboxPreparation?.value
        inboxPreparation = nil
        if let inbox = incomingInbox {
            try await Task.detached { try inbox.clear() }.value
            try incomingKeys.delete()
        }
        incomingCount = 0
    }

    func cancelImport() {
        guard exportingAssetID == "files" || exportingAssetID == "incoming" else { return }
        importCancelled = true; conversion?.cancel()
    }

    func importFiles(_ urls: [URL]) async {
        guard privateUnlocked, !isProcessing, !isResetting else { return }
        guard !urls.isEmpty, urls.count <= 20 else { errorMessage = "Choose up to 20 files per import."; return }
        let generation = operationGeneration
        importCancelled = false; importReport = nil
        exportingAssetID = "files"; errorMessage = nil
        defer { if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil } }
        var outcomes: [GalleryImportOutcome] = []
        do {
            let session = try await privateStore.currentSession(), workSession = await workStore.currentSession()
            for (index, source) in urls.enumerated() {
                guard generation == operationGeneration, privateUnlocked else { return }
                let name = String(source.lastPathComponent.prefix(160))
                if importCancelled || Task.isCancelled {
                    outcomes.append(.init(name: name, status: .cancelled, message: "Not imported. You can retry this file.", source: source)); continue
                }
                processingMessage = "Importing file \(index + 1) of \(urls.count)…"
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                do {
                    let type = try? source.resourceValues(forKeys: [.contentTypeKey]).contentType?.identifier
                    try await importOne(source: source, type: type, incoming: false, session: session, workSession: workSession, generation: generation)
                    outcomes.append(.init(name: name, status: .imported))
                } catch {
                    if error is CancellationError { importCancelled = true }
                    outcomes.append(.init(name: name, status: error is CancellationError ? .cancelled : .failed,
                        message: error is CancellationError ? "Import cancelled." : error.localizedDescription, source: source))
                }
            }
            await refreshStorage()
            if generation == operationGeneration, privateUnlocked { importReport = .init(outcomes: outcomes) }
        } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
    }

    func importIncoming() async {
        guard privateUnlocked, !isProcessing, !isResetting else { return }
        let generation = operationGeneration
        importCancelled = false; importReport = nil
        exportingAssetID = "incoming"; errorMessage = nil
        defer { if generation == operationGeneration { exportingAssetID = nil; processingMessage = nil; conversion = nil } }
        var outcomes: [GalleryImportOutcome] = []
        do {
            guard let inbox = incomingInbox else { throw GalleryImportInbox.InboxError.unavailable }
            let pending = try await Task.detached { try inbox.pending() }.value
            let session = try await privateStore.currentSession(), workSession = await workStore.currentSession()
            for (index, source) in pending.prefix(20).enumerated() {
                guard generation == operationGeneration, privateUnlocked else { return }
                let name = "Incoming item \(index + 1)"
                if importCancelled || Task.isCancelled {
                    outcomes.append(.init(name: name, status: .cancelled, message: "Kept in Incoming Shares.")); continue
                }
                processingMessage = "Importing incoming file \(index + 1) of \(min(20, pending.count))…"
                do {
                    try await importOne(source: source, type: nil, incoming: true, session: session, workSession: workSession, generation: generation)
                    outcomes.append(.init(name: name, status: .imported))
                } catch {
                    if error is CancellationError { importCancelled = true }
                    outcomes.append(.init(name: name, status: error is CancellationError ? .cancelled : .failed,
                        message: error.localizedDescription + " Kept in Incoming Shares."))
                }
            }
            await refreshInbox(); await refreshStorage()
            if generation == operationGeneration, privateUnlocked { importReport = .init(outcomes: outcomes, incoming: true) }
        } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
    }

    private func importOne(source: URL, type: String?, incoming: Bool, session: UUID, workSession: UUID, generation: UUID) async throws {
        let scratch = try await workStore.allocate(extension: type.flatMap { GalleryOriginalFormats.suffix(for: $0) } ?? "mov", session: workSession)
        var saved: PhotoAssetRecord?
        do {
            let inbox = incomingInbox
            let key = incoming ? try incomingKeys.loadOrCreate() : nil
            let task = Task.detached(priority: .userInitiated) {
                if let key, let inbox {
                    let metadata = try inbox.decrypt(source, using: key, to: scratch)
                    return try await GalleryFileImport.inspect(scratch, declaredType: metadata.typeIdentifier)
                }
                try GalleryFileImport.copy(source, to: scratch)
                return try await GalleryFileImport.inspect(scratch, declaredType: type)
            }
            conversion = task
            let media = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard generation == operationGeneration, !importCancelled else { throw CancellationError() }
            saved = try await keep(media, profile: nil, session: session)
            try await privateStore.verifyOriginal(id: saved!.id, originals: media.resources, session: session)
            guard generation == operationGeneration else { throw CancellationError() }
            if incoming, let inbox { try await Task.detached { try inbox.remove(source) }.value }
            // Verification completed. A cleanup failure must not cause a retry to
            // duplicate a successfully imported file.
            let verified = saved!
            saved = nil
            await releaseWorkFile(scratch)
            if generation == operationGeneration, privateUnlocked { privateAssets.append(verified) }
        } catch {
            if let saved { try? await privateStore.delete(id: saved.id, session: session) }
            await releaseWorkFile(scratch)
            throw error
        }
    }

    func trackCover(for asset: PhotoAssetRecord, cover: GalleryRedaction, start: Double, end: Double) async throws -> [GalleryCoverKeyframe] {
        let tracks = try await trackCovers(for: asset) { video in
            [cover.id: try await GalleryVideoTracking.track(asset: video, cover: cover, start: start, end: end)]
        }
        guard let frames = tracks[cover.id] else { throw GalleryVideoTracking.TrackingError.lost }
        return frames
    }

    func trackFaceOvals(for asset: PhotoAssetRecord, covers: [GalleryRedaction], start: Double, end: Double) async throws -> [UUID: [GalleryCoverKeyframe]] {
        try await trackCovers(for: asset) { video in
            try await GalleryVideoTracking.trackFaces(asset: video, covers: covers, start: start, end: end)
        }
    }

    func followCorrectedFace(for asset: PhotoAssetRecord, cover: GalleryRedaction, times: [CMTime]) async throws -> [GalleryCoverKeyframe] {
        let tracks = try await trackCovers(for: asset) { video in
            [cover.id: try await GalleryVideoTracking.followCorrectedFace(asset: video, cover: cover, times: times)]
        }
        guard let poses = tracks[cover.id] else { throw GalleryVideoTracking.TrackingError.lost }
        return poses
    }

    private func trackCovers(for asset: PhotoAssetRecord,
                             perform: @escaping @Sendable (AVAsset) async throws -> [UUID: [GalleryCoverKeyframe]]) async throws -> [UUID: [GalleryCoverKeyframe]] {
        guard lock.isUnlocked else { throw PrivateMediaStore.StoreError.locked }
        let generation = operationGeneration
        let operation = UUID()
        let previous = trackingTask
        previous?.cancel()
        trackingOperation = operation
        defer { if trackingOperation == operation { trackingTask = nil } }
        _ = try? await previous?.value
        try Task.checkCancellation()
        guard trackingOperation == operation, generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
        var source: URL?
        do {
            let video: AVAsset
            if asset.source == .privateLibrary {
                let materialized = try await privateSourceURL(asset)
                source = materialized
                video = try GalleryLocalMovie.asset(at: materialized)
            } else {
                video = try await library.videoAsset(for: asset)
            }
            try Task.checkCancellation()
            guard trackingOperation == operation, generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
            let task = Task.detached(priority: .userInitiated) { try await perform(video) }
            trackingTask = task
            let frames = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            if let source { await releaseWorkFile(source) }
            guard trackingOperation == operation, generation == operationGeneration, lock.isUnlocked, !Task.isCancelled else { throw CancellationError() }
            return frames
        } catch { if let source { await releaseWorkFile(source) }; throw error }
    }

    func saveSharingPreset(_ preset: GallerySharingPreset) {
        guard lock.isUnlocked, !isResetting else { return }
        do {
            let checked = try preset.validated()
            guard sharingPresets.count < 30 else { throw GallerySettingsError.invalidRecord }
            sharingPresets.append(checked)
            persistSettings()
        } catch { errorMessage = error.localizedDescription }
    }

    func deleteSharingPreset(_ id: UUID) {
        guard lock.isUnlocked, !isResetting else { return }
        sharingPresets.removeAll { $0.id == id }
        persistSettings()
    }

    func refreshStorage() async {
        guard privateUnlocked else { return }
        let generation = operationGeneration
        do {
            let items = try await privateStore.storageItems()
            let scratch = try await workStore.byteCount()
            let exports = try await exportStore.byteCount()
            let retained = try await privateStore.recentlyDeletedBytes()
            guard generation == operationGeneration, privateUnlocked else { return }
            storageItems = items; scratchBytes = scratch; exportBytes = exports; deletedBytes = retained
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func setTextSearch(_ enabled: Bool) async {
        guard privateUnlocked, !isAnalyzing, !isOrganizing, !isResetting else { return }
        let generation = operationGeneration
        do {
            let session = try await privateStore.currentSession()
            let value = try await privateStore.setTextSearch(enabled: enabled, session: session)
            if generation == operationGeneration { organization = value }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func indexText(ids: Set<String>? = nil) {
        guard privateUnlocked, organization.textSearchEnabled == true, !isAnalyzing else { return }
        let generation = operationGeneration
        let candidates = Array(privateAssets.filter { $0.kind == .photo && (ids?.contains($0.id) ?? true) }.prefix(500))
        errorMessage = nil
        isAnalyzing = true
        analysisTask = Task {
            defer { if generation == operationGeneration { isAnalyzing = false; analysisProgress = nil; recognitionTask = nil } }
            do {
                let session = try await privateStore.currentSession()
                for (index, item) in candidates.enumerated() {
                    try Task.checkCancellation()
                    guard generation == operationGeneration else { throw CancellationError() }
                    analysisProgress = "Reading text \(index + 1) of \(candidates.count)…"
                    let image = try await shareEditorImage(for: item)
                    guard let cgImage = image.cgImage else { throw ImageSanitizer.SanitizationError.decodeFailed }
                    let task = Task.detached(priority: .utility) { try GalleryLocalAnalysis.text(in: cgImage) }
                    recognitionTask = task
                    let text = try await task.value
                    try Task.checkCancellation()
                    guard generation == operationGeneration else { throw CancellationError() }
                    let value = try await privateStore.setRecognizedText(id: item.id, text: text, session: session)
                    if generation == operationGeneration { organization = value }
                }
            } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
        }
    }

    func suggestSensitiveAreas(in image: CGImage, options: GalleryDetectionOptions, refineEdges: Bool = false) async throws -> [GalleryRedaction] {
        guard lock.isUnlocked, !isResetting else { throw CancellationError() }
        let generation = operationGeneration
        let previous = detectionTask
        previous?.cancel(); _ = try? await previous?.value
        try Task.checkCancellation()
        guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
        let id = UUID(); detectionOperation = id
        let worker = Task.detached(priority: .userInitiated) {
            try GalleryRedactionSuggestions.detect(in: image, options: options, refineEdges: refineEdges)
        }
        detectionTask = worker
        defer { if detectionOperation == id { detectionTask = nil } }
        let areas = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard generation == operationGeneration, lock.isUnlocked else { throw CancellationError() }
        return areas
    }

    var untaggedPhotoCount: Int {
        privateAssets.filter { $0.kind == .photo && organization.items[$0.id]?.visualTags == nil }.count
    }

    func setVisualSearch(_ enabled: Bool) async {
        guard privateUnlocked, lock.isUnlocked, !isOrganizing, !isResetting, !isUpdatingVisualSearch else { return }
        guard !enabled || smartFeaturesAvailable else { return }
        let generation = operationGeneration
        isUpdatingVisualSearch = true
        errorMessage = nil
        defer { if generation == operationGeneration { isUpdatingVisualSearch = false } }
        if !enabled {
            clearSearchInterpretation()
            _ = try? await searchInterpretationTask?.value
            visualTaggingPaused = true
            if isTagging { analysisTask?.cancel(); visualTagTask?.cancel(); _ = await analysisTask?.value }
        }
        do {
            guard generation == operationGeneration, privateUnlocked, !enabled || smartFeaturesAvailable else { return }
            let session = try await privateStore.currentSession()
            let value = try await privateStore.setVisualSearch(enabled: enabled, session: session)
            guard generation == operationGeneration else { return }
            organization = value
            visualTaggingPaused = !enabled
            if enabled { scheduleVisualIndex() }
        } catch { if generation == operationGeneration { errorMessage = error.localizedDescription } }
    }

    func editSearchAliases(_ edit: GallerySearchAliasEdit) async -> Bool {
        guard privateUnlocked, lock.isUnlocked, !isOrganizing, !isResetting, !isUpdatingVisualSearch else { return false }
        let generation = operationGeneration
        isOrganizing = true; errorMessage = nil
        defer { if generation == operationGeneration { isOrganizing = false } }
        do {
            let session = try await privateStore.currentSession()
            guard generation == operationGeneration, privateUnlocked else { return false }
            let value = try await privateStore.editSearchAliases(edit, session: session)
            guard generation == operationGeneration, privateUnlocked else { return false }
            organization = value
            return true
        } catch {
            if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription }
            return false
        }
    }

    func setAIQueryInterpretation(_ enabled: Bool) async {
        guard privateUnlocked, lock.isUnlocked, !isOrganizing, !isResetting, !isUpdatingVisualSearch else { return }
        guard !enabled || (smartFeaturesAvailable && organization.visualSearchEnabled == true) else { return }
        let generation = operationGeneration
        isOrganizing = true; errorMessage = nil
        defer { if generation == operationGeneration { isOrganizing = false } }
        if !enabled { clearSearchInterpretation(); _ = try? await searchInterpretationTask?.value }
        do {
            let session = try await privateStore.currentSession()
            guard generation == operationGeneration, privateUnlocked,
                  !enabled || (smartFeaturesAvailable && organization.visualSearchEnabled == true) else { return }
            let value = try await privateStore.setAIQueryInterpretation(enabled: enabled, session: session)
            if generation == operationGeneration, privateUnlocked { organization = value }
        } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
    }

    var showsSmartSearch: Bool { queryInterpreterAvailability.isSupported }
    var smartFeaturesAvailable: Bool { queryInterpreterAvailability.isAvailable && queryInterpreter.availability.isAvailable }

    /// Recheck after returning from system Settings. Saved opt-ins never bypass
    /// current device eligibility or Apple Intelligence activation.
    func refreshSmartFeatureAvailability() async {
        queryInterpreterAvailability = queryInterpreter.availability
        queryVocabulary = smartFeaturesAvailable ? organization.visualSearchVocabulary : []
        guard !smartFeaturesAvailable else { scheduleVisualIndex(); return }
        let query = searchInterpretationTask
        clearSearchInterpretation()
        let tagging = isTagging ? analysisTask : nil
        if isTagging { cancelAnalysis() }
        _ = try? await query?.value
        _ = await tagging?.value
    }

    func clearSearchInterpretation() {
        searchInterpretationOperation = UUID()
        searchInterpretationTask?.cancel()
        interpretedSearch = nil; interpretingSearchQuery = nil; searchInterpretationMessage = nil
    }

    func interpretSearchQuery(_ text: String) async {
        let generation = operationGeneration, operation = UUID()
        searchInterpretationOperation = operation
        let previous = searchInterpretationTask
        previous?.cancel()
        interpretedSearch = nil; interpretingSearchQuery = nil; searchInterpretationMessage = nil
        _ = try? await previous?.value
        let query = String(text.prefix(512))
        guard operation == searchInterpretationOperation, generation == operationGeneration, privateUnlocked, lock.isUnlocked,
              !isResetting, organization.visualSearchEnabled == true, organization.aiQueryInterpretationEnabled == true,
              !GalleryVisualSearch.queryWords(query).isEmpty else { return }
        searchInterpretationTask = nil
        if let phrases = try? GalleryQueryPhrases(query), phrases.required.count == 1, phrases.required[0].count == 1,
           phrases.excluded.isEmpty {
            let matcher = organization.searchMatcher
            // A successful ordinary search already honors user wording and
            // metadata context. Do not broaden it or override custom synonyms.
            if privateAssets.contains(where: { organization.matches(query, id: $0.id, using: matcher) }) { return }
            if let first = GalleryVisualSearch.queryWords(query).first,
               matcher.matches(first, text: "", tags: organization.visualSearchVocabulary.map { .init(label: $0, confidence: 1) }) {
                // An explicit tag followed by context keeps keyword AND semantics
                // even when that context has no match (e.g. headphones vacation).
                return
            }
        }
        let availability = queryInterpreter.availability
        guard availability.isAvailable else { searchInterpretationMessage = availability.message; return }
        defer {
            if operation == searchInterpretationOperation { searchInterpretationTask = nil; interpretingSearchQuery = nil }
        }
        do {
            // Keep literal results immediate; avoid inference for every keystroke.
            try await Task.sleep(for: .milliseconds(650))
            guard operation == searchInterpretationOperation, generation == operationGeneration, privateUnlocked,
                  organization.visualSearchEnabled == true, organization.aiQueryInterpretationEnabled == true,
                  smartFeaturesAvailable else { return }
            try Task.checkCancellation()
            interpretingSearchQuery = query
            let interpreter = queryInterpreter, labels = queryVocabulary
            let worker = Task.detached(priority: .userInitiated) { try await interpreter.interpret(query, labels: labels) }
            searchInterpretationTask = worker
            let plan = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard operation == searchInterpretationOperation, generation == operationGeneration, privateUnlocked, lock.isUnlocked,
                  organization.visualSearchEnabled == true, organization.aiQueryInterpretationEnabled == true,
                  smartFeaturesAvailable else { return }
            interpretedSearch = .init(query: query, plan: try plan.validated())
        } catch {
            guard operation == searchInterpretationOperation, generation == operationGeneration, !(error is CancellationError) else { return }
            searchInterpretationMessage = (error as? GalleryQueryInterpretationError) == .unsupportedLanguage
                ? "AI doesn't support this search language. Using your words and synonyms."
                : "AI couldn't interpret this query. Using your words and synonyms."
        }
    }

    private func scheduleVisualIndex() {
        guard privateUnlocked, lock.isUnlocked, organization.visualSearchEnabled == true, smartFeaturesAvailable, !visualTaggingPaused else { return }
        let generation = operationGeneration
        Task {
            await Task.yield()
            guard generation == operationGeneration, !isAnalyzing, !isProcessing, !isOrganizing, !isResetting,
                  untaggedPhotoCount > 0, !visualTaggingPaused else { return }
            indexVisualTags()
        }
    }

    func indexVisualTags(ids: Set<String>? = nil, refresh: Bool = false) {
        guard privateUnlocked, lock.isUnlocked, organization.visualSearchEnabled == true, smartFeaturesAvailable, !isAnalyzing, !isResetting,
              !isOrganizing, !isProcessing, !isUpdatingVisualSearch else { return }
        let generation = operationGeneration
        let candidates = Array(privateAssets.filter {
            $0.kind == .photo && (ids?.contains($0.id) ?? true) && (refresh || organization.items[$0.id]?.visualTags == nil)
        }.prefix(500))
        guard !candidates.isEmpty else { return }
        visualTaggingPaused = false; isTagging = true; isAnalyzing = true; errorMessage = nil
        analysisTask = Task {
            defer {
                if generation == operationGeneration {
                    isTagging = false; isAnalyzing = false; analysisProgress = nil; visualTagTask = nil
                }
            }
            do {
                let session = try await privateStore.currentSession()
                for (index, item) in candidates.enumerated() {
                    try Task.checkCancellation()
                    guard generation == operationGeneration, lock.isUnlocked, smartFeaturesAvailable, organization.visualSearchEnabled == true else { throw CancellationError() }
                    analysisProgress = "Tagging photo \(index + 1) of \(candidates.count)…"
                    let recipe = organization.items[item.id]?.photoEdits
                    let previousTags = organization.items[item.id]?.visualTags
                    let image = try await shareEditorImage(for: item, photoEdits: recipe)
                    guard let cgImage = image.cgImage else { throw ImageSanitizer.SanitizationError.decodeFailed }
                    let worker = Task.detached(priority: .utility) { try GalleryLocalAnalysis.visualTags(in: cgImage) }
                    visualTagTask = worker
                    let tags = try await worker.value
                    try Task.checkCancellation()
                    guard generation == operationGeneration, lock.isUnlocked, smartFeaturesAvailable, organization.visualSearchEnabled == true else { throw CancellationError() }
                    guard privateAssets.contains(where: { $0.id == item.id }), organization.items[item.id]?.photoEdits == recipe,
                          organization.items[item.id]?.visualTags == previousTags else { continue }
                    let value = try await privateStore.setVisualTags(id: item.id, tags: tags, photoEdits: recipe, replacing: previousTags, session: session)
                    if generation == operationGeneration { organization = value }
                }
            } catch {
                if generation == operationGeneration {
                    visualTaggingPaused = true
                    if !(error is CancellationError) { errorMessage = error.localizedDescription }
                }
            }
        }
    }

    func findDuplicates(ids: Set<String>? = nil) {
        guard privateUnlocked, !isAnalyzing else { return }
        let generation = operationGeneration
        let candidates = Array(privateAssets.filter { ids?.contains($0.id) ?? true }.prefix(500))
        duplicateGroups = []; isAnalyzing = true; errorMessage = nil
        analysisTask = Task {
            defer { if generation == operationGeneration { isAnalyzing = false; analysisProgress = nil; similarityTask = nil } }
            do {
                let session = try await privateStore.currentSession()
                var hashes: [Data: [String]] = [:]
                var images: [(String, CGImage)] = []
                for (index, item) in candidates.enumerated() {
                    try Task.checkCancellation()
                    guard generation == operationGeneration else { throw CancellationError() }
                    analysisProgress = "Comparing \(index + 1) of \(candidates.count)…"
                    let hash = try await privateStore.contentDigest(id: item.id, session: session)
                    hashes[hash, default: []].append(item.id)
                    if item.kind == .photo, images.count < 300, let image = await thumbnail(for: item, targetSize: CGSize(width: 512, height: 512))?.cgImage {
                        images.append((item.id, image))
                    }
                }
                let exact = hashes.values.filter { $0.count > 1 }.map { GalleryDuplicateGroup(itemIDs: $0.sorted(), exact: true) }
                var pairs: Set<String> = []
                for group in exact { for a in group.itemIDs { for b in group.itemIDs where a < b { pairs.insert(GalleryLocalAnalysis.pairKey(a, b)) } } }
                analysisProgress = "Checking visual similarity…"
                let task = Task.detached(priority: .utility) { try GalleryLocalAnalysis.similarGroups(images, exactPairs: pairs) }
                similarityTask = task
                let similar = try await task.value
                try Task.checkCancellation()
                guard generation == operationGeneration else { throw CancellationError() }
                duplicateGroups = exact.sorted { $0.itemIDs[0] < $1.itemIDs[0] } + similar
            } catch { if generation == operationGeneration, !(error is CancellationError) { errorMessage = error.localizedDescription } }
        }
    }

    func cancelAnalysis() {
        if isTagging { visualTaggingPaused = true }
        analysisTask?.cancel(); recognitionTask?.cancel(); similarityTask?.cancel(); visualTagTask?.cancel()
    }

    private func boundedPhotoData(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= ImageSanitizer.Configuration().maximumEncodedBytes else {
            throw ImageSanitizer.SanitizationError.encodedInputTooLarge(limit: ImageSanitizer.Configuration().maximumEncodedBytes)
        }
        return try Data(contentsOf: url)
    }

    func editShareAgain() async {
        guard !isProcessing else { return }
        let urls = shareExportLifecycle.dismissAll()
        sharePayload = nil
        await discardReviewFiles(urls)
    }

    func finishShare() {
        let exportURLs = shareExportLifecycle.dismissAll()
        sharePayload = nil
        shareRequest = nil
        if activeShareOperation != nil {
            activeShareOperation = nil
            operationGeneration = UUID()
            conversion?.cancel()
            exportingAssetID = nil
            processingMessage = nil
        }
        guard !exportURLs.isEmpty else { return }
        Task { await discardReviewFiles(exportURLs) }
    }

    private static let reviewCleanupError = "A temporary share could not be removed. Retry cleanup in Settings."
    private static let temporaryCleanupError = "Temporary media could not be removed. Retry cleanup in Settings."

    func releaseWorkFile(_ url: URL) async {
        let generation = operationGeneration
        do { try await workStore.remove(url) }
        catch {
            guard generation == operationGeneration else { return }
            needsWorkCleanup = true
            hasTemporaryShareFiles = true
            errorMessage = Self.temporaryCleanupError
        }
    }

    @discardableResult
    private func discardReviewFiles(_ urls: [URL]) async -> Bool {
        let generation = operationGeneration
        let cleanup = UUID()
        if !clearingTemporaryExports, lockCleanup == nil { lastReviewCleanup = cleanup }
        do {
            let remaining = try await exportStore.discard(urls)
            if generation == operationGeneration, cleanup == lastReviewCleanup, sharePayload == nil {
                hasTemporaryShareFiles = remaining || needsWorkCleanup
            }
            return true
        } catch {
            if generation == operationGeneration, cleanup == lastReviewCleanup {
                hasTemporaryShareFiles = true
                errorMessage = Self.reviewCleanupError
            }
            return false
        }
    }

    func purgeTemporaryExports() async {
        guard !isResetting, !isProcessing else { return }
        guard sharePayload == nil else {
            errorMessage = "Close the share preview before clearing temporary shares."
            return
        }
        let generation = operationGeneration
        clearingTemporaryExports = true
        defer { clearingTemporaryExports = false }
        let cleared = await cleanTemporaryMedia(endWorkSession: false)
        guard generation == operationGeneration else { return }
        if !cleared { errorMessage = Self.temporaryCleanupError }
        else if errorMessage == Self.reviewCleanupError || errorMessage == Self.temporaryCleanupError { errorMessage = nil }
    }

    private func cleanTemporaryMedia(endWorkSession: Bool) async -> Bool {
        let generation = operationGeneration
        let cleanup = UUID()
        lastReviewCleanup = cleanup
        async let clearExports: Void? = try? exportStore.reset()
        let workCleared: Bool
        if endWorkSession { workCleared = (try? await workStore.reset()) != nil }
        else { workCleared = (try? await workStore.removeAbandoned()) != nil }
        let cleared = await clearExports != nil && workCleared
        if generation == operationGeneration {
            needsWorkCleanup = !workCleared
            if cleanup == lastReviewCleanup {
                hasTemporaryShareFiles = !cleared || sharePayload != nil
            } else if !workCleared {
                hasTemporaryShareFiles = true
            }
        }
        return cleared
    }

    private func beginObservingLibraryChangesIfNeeded() {
        guard !observesLibraryChanges else { return }
        PHPhotoLibrary.shared().register(self)
        observesLibraryChanges = true
    }
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.reload() }
    }
}

struct ShareExportLifecycle {
    private var presentedURLs: [URL] = []
    mutating func present(_ url: URL) { presentedURLs = [url] }
    mutating func present(_ urls: [URL]) { presentedURLs = urls }
    mutating func dismiss() -> URL? { dismissAll().first }
    mutating func dismissAll() -> [URL] { defer { presentedURLs = [] }; return presentedURLs }
}

enum GalleryPreferences {
    static func configuration(format: String, maximumDimension: Int, quality: Double) -> ImageSanitizer.Configuration {
        var configuration = ImageSanitizer.Configuration()
        configuration.outputFormat = GalleryOutputFormat(rawValue: format) ?? .heic
        configuration.maximumOutputDimension = maximumDimension
        configuration.lossyQuality = quality
        return configuration
    }
}
