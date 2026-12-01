import XCTest
@testable import NoctGallery

@MainActor
final class GalleryShareLifecycleTests: XCTestCase {
    func testBatchPreviewUsesInspectedOutputsAndBackToEditsRemovesAllFiles() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        model.beginShare(fixture.items)
        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil)
        XCTAssertNil(model.errorMessage)
        let payload = try XCTUnwrap(model.sharePayload)
        XCTAssertEqual(payload.items.count, 2)
        for item in payload.items {
            XCTAssertEqual(item.inspection.width, 480)
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
        }
        XCTAssertTrue(model.hasTemporaryShareFiles)
        await model.editShareAgain()
        XCTAssertNil(model.sharePayload)
        XCTAssertNotNil(model.shareRequest)
        XCTAssertFalse(model.hasTemporaryShareFiles)
        for item in payload.items { XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path)) }
        await model.lockPrivate()
        XCTAssertTrue(model.organization.items.isEmpty)
    }

    func testPartialReviewCleanupKeepsRetryAvailableAcrossLaterShares() async throws {
        let fixture = try await fixture(failFirstReviewRemoval: true)
        defer { fixture.cleanup() }
        let model = fixture.model
        model.beginShare(fixture.items)
        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil)
        let initial = try XCTUnwrap(model.sharePayload)
        let directory = fixture.root.appendingPathComponent("exports")

        await model.purgeTemporaryExports()
        XCTAssertEqual(model.sharePayload?.id, initial.id)
        XCTAssertEqual(Set(try files(directory)), Set(initial.items.map { $0.url.lastPathComponent }))
        await model.editShareAgain()
        XCTAssertEqual(try files(directory), [initial.items[0].url.lastPathComponent])
        XCTAssertTrue(model.hasTemporaryShareFiles)
        XCTAssertNotNil(model.errorMessage)

        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil)
        XCTAssertNotNil(model.sharePayload)
        await model.editShareAgain()
        XCTAssertEqual(try files(directory), [initial.items[0].url.lastPathComponent])
        XCTAssertTrue(model.hasTemporaryShareFiles)

        await model.purgeTemporaryExports()
        XCTAssertTrue(try files(directory).isEmpty)
        XCTAssertFalse(model.hasTemporaryShareFiles)
    }

    func testRetryRemovesReleasedCurrentSessionFileAndPreservesLiveFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MediaWorkStore(root: directory, fileManager: FailFirstRemoval(filenamePrefix: ""))
        let session = await store.currentSession()
        let finished = try await store.write(Data([1]), extension: "mov", session: session)
        let playing = try await store.write(Data([2]), extension: "mov", session: session)
        do {
            try await store.remove(finished)
            XCTFail("The first removal should report the cleanup failure")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteNoPermission) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.path))
        try await store.removeAbandoned()
        XCTAssertEqual(try files(directory), [playing.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: playing), Data([2]))
    }

    func testCaptureRemainsSavedWhenTemporaryFileRemovalNeedsRetry() async throws {
        let fixture = try await fixture(failFirstWorkFileRemoval: true)
        defer { fixture.cleanup() }
        let model = fixture.model
        let photo = try GalleryDuressPractice.sampleImage(index: 0)
        try await model.saveCapture(photo: photo, video: nil, profile: nil)
        let captured = try XCTUnwrap(model.privateAssets.first)
        let persisted = try await fixture.store.list()
        XCTAssertTrue(persisted.contains { $0.id == captured.id })
        XCTAssertTrue(model.hasTemporaryShareFiles)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try files(fixture.root.appendingPathComponent("work")).count, 1)
        await model.purgeTemporaryExports()
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("work")).isEmpty)
        XCTAssertFalse(model.hasTemporaryShareFiles)
        XCTAssertNil(model.errorMessage)
    }

    func testFailedScratchCleanupStillPurgesSharesAndRetryPreservesActiveFiles() async throws {
        let fixture = try await fixture(failWorkRootRemoval: true)
        defer { fixture.cleanup() }
        let model = fixture.model
        let exports = fixture.root.appendingPathComponent("exports")
        let work = fixture.root.appendingPathComponent("work")
        XCTAssertTrue(try files(exports).isEmpty)
        XCTAssertEqual(try files(work), ["legacy.mov"])
        XCTAssertTrue(model.hasTemporaryShareFiles)

        let oldSession = await fixture.workStore.currentSession()
        let abandoned = try await fixture.workStore.write(Data([1]), extension: "mov", session: oldSession)
        model.beginShare(fixture.items)
        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil)
        XCTAssertNotNil(model.sharePayload)
        await model.editShareAgain()
        XCTAssertTrue(model.hasTemporaryShareFiles)

        try Data([1]).write(to: exports.appendingPathComponent("shared-abandoned.mov"))
        await model.lockPrivate(lockApp: false)
        XCTAssertTrue(try files(exports).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(model.hasTemporaryShareFiles)

        let unlocked = await model.unlockPrivate()
        XCTAssertTrue(unlocked)
        let currentSession = await fixture.workStore.currentSession()
        let playing = try await fixture.workStore.write(Data([2]), extension: "mov", session: currentSession)
        await model.purgeTemporaryExports()
        XCTAssertFalse(model.hasTemporaryShareFiles)
        XCTAssertEqual(try files(work), [playing.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: playing), Data([2]))
    }

    func testBatchItemEditsAndReviewBelongToTheExactRenderedCopies() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        model.beginShare(fixture.items)
        let request = try XCTUnwrap(model.shareRequest)
        let itemEdits = [fixture.items[0].id: GalleryShareEdits(photoEdits: .init(quarterTurns: 1))]
        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil, itemEdits: itemEdits, requestID: UUID())
        XCTAssertNil(model.sharePayload, "A delayed call from an old editor should leave the current request untouched")

        await model.prepareShares(assets: fixture.items, configuration: .init(), profile: nil, itemEdits: itemEdits, requestID: request.id)
        XCTAssertNil(model.errorMessage)
        let initial = try XCTUnwrap(model.sharePayload)
        XCTAssertEqual(initial.items.map(\.sourceID), request.assets.map(\.id))
        XCTAssertEqual(initial.items.map(\.inspection.width), [320, 480])
        XCTAssertEqual(initial.items.map(\.inspection.height), [480, 320])
        var checklist = GalleryShareReviewChecklist()
        XCTAssertFalse(checklist.canShare(initial))
        checklist.setReviewed(true, item: initial.items[0], in: initial)
        XCTAssertFalse(checklist.canShare(initial))
        XCTAssertEqual(checklist.nextUnreviewed(in: initial, after: 0), 1)
        checklist.setReviewed(true, item: initial.items[1], in: initial)
        XCTAssertTrue(checklist.canShare(initial))
        checklist.setReviewed(false, item: initial.items[0], in: initial)
        XCTAssertFalse(checklist.canShare(initial))
        checklist.setReviewed(true, item: initial.items[0], in: initial)

        await model.editShareAgain()
        let reversedAssets = Array(fixture.items.reversed())
        await model.prepareShares(assets: reversedAssets, configuration: .init(), profile: nil, itemEdits: itemEdits, requestID: request.id)
        let regenerated = try XCTUnwrap(model.sharePayload)
        XCTAssertEqual(regenerated.items.map(\.sourceID), reversedAssets.map(\.id))
        XCTAssertNotEqual(initial.id, regenerated.id)
        XCTAssertFalse(checklist.canShare(regenerated))
        checklist.setReviewed(true, item: initial.items[0], in: regenerated)
        XCTAssertEqual(checklist.count(in: regenerated), 0)
        XCTAssertTrue(initial.items.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })

        await model.editShareAgain()
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("exports")).isEmpty)
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("work")).isEmpty)
    }

    func testAutoRedactUsesCurrentFrameCoverageAndKeepsSolidRequestsAndCapacity() {
        let candidate = GalleryRedaction(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), detectionKind: .text)
        let left = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.5)
        let right = CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.5)
        let moving = GalleryRedaction(rect: left, keyframes: [.init(time: 0, rect: left), .init(time: 2, rect: right)])
        let fixed = GalleryRedaction(rect: right, style: .solid)

        let covered = GalleryAutoRedactionApplication([candidate], existing: [moving, fixed], at: 0, style: .blur)
        XCTAssertEqual(covered.alreadyCovered, 1)
        XCTAssertTrue(covered.added.isEmpty)

        let uncoveredAtCurrentFrame = GalleryAutoRedactionApplication([candidate], existing: [moving, fixed], at: 2, style: .blur)
        XCTAssertEqual(uncoveredAtCurrentFrame.added.map(\.referenceTime), [2])
        XCTAssertEqual(uncoveredAtCurrentFrame.alreadyCovered, 0)

        let solidUpgrade = GalleryAutoRedactionApplication([candidate], existing: [moving, fixed], at: 0, style: .solid)
        XCTAssertEqual(solidUpgrade.added.map(\.style), [.solid])
        XCTAssertEqual(solidUpgrade.added.map(\.detectionKind), [.text])

        let filled = (0..<99).map { _ in GalleryRedaction(rect: right, style: .solid) }
        let remaining = GalleryRedaction(rect: CGRect(x: 0, y: 0, width: 0.125, height: 0.125))
        let limited = GalleryAutoRedactionApplication([candidate, remaining, fixed], existing: filled, at: 0, style: .solid)
        XCTAssertEqual(limited.added.map(\.id), [candidate.id])
        XCTAssertEqual(limited.alreadyCovered, 1)
        XCTAssertEqual(limited.exceedsCapacity, 1)
    }

    func testAutoRedactPreservesTheContourAndComparesActualCoverage() {
        let bounds = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let left = GalleryRedaction(rect: bounds, style: .solid, outline: [.init(x: 0, y: 0), .init(x: 1, y: 1), .init(x: 0, y: 1)])
        let right = GalleryRedaction(rect: bounds, detectionKind: .code,
                                     outline: [.init(x: 0, y: 0), .init(x: 1, y: 0), .init(x: 1, y: 1)])
        let first = GalleryAutoRedactionApplication([right], existing: [left], at: 2, style: .solid)
        XCTAssertEqual(first.added.map(\.outline), [right.outline])
        XCTAssertEqual(first.added.map(\.referenceTime), [2])
        let second = GalleryAutoRedactionApplication([right], existing: [left] + first.added, at: 2, style: .solid)
        XCTAssertTrue(second.added.isEmpty)
        XCTAssertEqual(second.alreadyCovered, 1)

        let oval = GalleryRedaction(rect: bounds, detectionKind: .face, isOval: true)
        let applied = GalleryAutoRedactionApplication([oval], existing: [], at: 2, style: .solid)
        XCTAssertEqual(applied.added.map(\.isOval), [true])
        let corner = GalleryRedaction(rect: CGRect(x: 0.25, y: 0.25, width: 0.04, height: 0.04))
        let repeated = GalleryAutoRedactionApplication([oval, corner], existing: applied.added, at: 2, style: .solid)
        XCTAssertEqual(repeated.added.map(\.id), [corner.id])
        XCTAssertEqual(repeated.alreadyCovered, 1)
    }

    func testReplacingPhotoMetadataPreservesNondestructiveEditsForSharing() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let original = fixture.items[0]
        let otherPhoto = fixture.items[1]
        let edits = GalleryPhotoEdits(quarterTurns: 1)
        let profile = SyntheticMetadataProfile(equipmentID: DecoyEquipment.catalog[0].id, scene: .daylight,
            capturedAt: SyntheticMetadataProfile.earliestDate, location: nil)
        await model.organize([original.id], edit: .photoEdits(edits))
        await model.organize([original.id], edit: .favorite(true))

        let replaced = await model.saveToPrivate(asset: original, profile: profile, replace: true)

        XCTAssertTrue(replaced)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.privateAssets.contains { $0.id == original.id })
        let replacement = try XCTUnwrap(model.privateAssets.first { $0.id != otherPhoto.id })
        XCTAssertEqual(replacement.decoyProfile, profile)
        XCTAssertEqual(replacement.pixelWidth, original.pixelWidth)
        XCTAssertEqual(replacement.pixelHeight, original.pixelHeight)
        XCTAssertEqual(model.organization.items[replacement.id]?.photoEdits, edits)
        XCTAssertEqual(model.organization.items[replacement.id]?.favorite, true)

        let assets = [replacement, otherPhoto]
        model.beginShare(assets)
        await model.prepareShares(assets: assets, configuration: .init(), profile: nil)

        XCTAssertNil(model.errorMessage)
        let payload = try XCTUnwrap(model.sharePayload)
        XCTAssertEqual(payload.items.map(\.inspection.width), [original.pixelHeight, otherPhoto.pixelWidth])
        XCTAssertEqual(payload.items.map(\.inspection.height), [original.pixelWidth, otherPhoto.pixelHeight])
        await model.editShareAgain()
    }

    func testDismissedBindingCancelsInflightBatchWithoutOrphanFiles() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let assets = Array(repeating: fixture.items[0], count: 20)
        model.beginShare(assets)
        let conversion = Task { await model.prepareShares(assets: assets, configuration: .init(), profile: nil) }
        for _ in 0..<100 where !model.isProcessing { await Task.yield() }
        XCTAssertTrue(model.isProcessing)
        // SwiftUI clears its sheet binding before invoking onDismiss.
        model.shareRequest = nil
        model.finishShare()
        await conversion.value
        XCTAssertNil(model.sharePayload)
        XCTAssertFalse(model.isProcessing)
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("exports")).isEmpty)
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("work")).isEmpty)
    }

    func testSecondItemFailureRemovesFirstExport() async throws {
        let fixture = try await fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let session = try await fixture.store.currentSession()
        let bad = fixture.root.appendingPathComponent("bad.jpg")
        try Data([0, 1, 2]).write(to: bad)
        let record = try await fixture.store.save(file: bad, fileExtension: "jpg", kind: .photo,
            width: 1, height: 1, duration: 0, thumbnail: Data(), profile: nil, session: session)
        model.beginShare([fixture.items[0], record])
        await model.prepareShares(assets: [fixture.items[0], record], configuration: .init(), profile: nil)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.sharePayload)
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("exports")).isEmpty)
        XCTAssertTrue(try files(fixture.root.appendingPathComponent("work")).isEmpty)
    }

    @MainActor private struct Fixture {
        let model: GalleryViewModel
        let store: PrivateMediaStore
        let workStore: MediaWorkStore
        let items: [PhotoAssetRecord]
        let root: URL
        let settings: GallerySettingsStore
        let defaults: UserDefaults
        let suite: String
        func cleanup() { try? FileManager.default.removeItem(at: root); try? settings.purge(); defaults.removePersistentDomain(forName: suite) }
    }

    private func fixture(failFirstReviewRemoval: Bool = false, failWorkRootRemoval: Bool = false,
                         failFirstWorkFileRemoval: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GalleryShareTests-" + UUID().uuidString)
        try MediaFileProtection.prepareDirectory(root)
        let store = PrivateMediaStore(root: root.appendingPathComponent("vault"), keys: MemoryPrivateMediaKeys())
        let credentials = GalleryLockStore(persistence: MemoryGalleryLockPersistence())
        _ = try await credentials.configure(mode: .off, pin: "", keys: [])
        let suite = "GalleryShareTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = GallerySettingsStore(service: suite, defaults: defaults)
        let exportDirectory = root.appendingPathComponent("exports")
        let exports = failFirstReviewRemoval ? TemporaryExportStore(rootURL: exportDirectory, fileManager: FailFirstRemoval(filenamePrefix: "shared-")) :
            TemporaryExportStore(rootURL: exportDirectory)
        let workDirectory = root.appendingPathComponent("work")
        let workStore: MediaWorkStore
        if failWorkRootRemoval {
            try MediaFileProtection.prepareDirectory(workDirectory)
            try Data([1]).write(to: workDirectory.appendingPathComponent("legacy.mov"))
            try MediaFileProtection.prepareDirectory(exportDirectory)
            try Data([1]).write(to: exportDirectory.appendingPathComponent("shared-abandoned.mov"))
            workStore = MediaWorkStore(root: workDirectory, fileManager: FailWorkRootRemoval())
        } else if failFirstWorkFileRemoval {
            workStore = MediaWorkStore(root: workDirectory, fileManager: FailFirstRemoval(filenamePrefix: ""))
        } else { workStore = MediaWorkStore(root: workDirectory) }
        let model = GalleryViewModel(exportStore: exports,
            privateStore: store, workStore: workStore, defaults: defaults,
            lock: GalleryLockController(store: credentials), preferencesDomain: suite, settingsStore: settings)
        await model.start()
        let unlocked = await model.unlockPrivate()
        XCTAssertTrue(unlocked)
        let session = try await store.currentSession()
        var items: [PhotoAssetRecord] = []
        for index in 0..<2 {
            let data = try GalleryDuressPractice.sampleImage(index: index)
            let source = root.appendingPathComponent("source-\(index).png")
            try data.write(to: source)
            items.append(try await store.save(file: source, fileExtension: "png", kind: .photo,
                width: 480, height: 320, duration: 0, thumbnail: data, profile: nil, session: session))
        }
        return Fixture(model: model, store: store, workStore: workStore, items: items, root: root, settings: settings, defaults: defaults, suite: suite)
    }

    private func files(_ directory: URL) throws -> [String] {
        FileManager.default.fileExists(atPath: directory.path) ? try FileManager.default.contentsOfDirectory(atPath: directory.path) : []
    }
}

private final class FailFirstRemoval: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private let filenamePrefix: String
    private var hasFailed = false
    init(filenamePrefix: String) { self.filenamePrefix = filenamePrefix; super.init() }

    override func removeItem(at url: URL) throws {
        if !url.pathExtension.isEmpty, url.lastPathComponent.hasPrefix(filenamePrefix) {
            try lock.withLock {
                if !hasFailed {
                    hasFailed = true
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
        }
        try super.removeItem(at: url)
    }
}

private final class FailWorkRootRemoval: FileManager, @unchecked Sendable {
    override func removeItem(at url: URL) throws {
        if url.lastPathComponent == "work" { throw CocoaError(.fileWriteNoPermission) }
        try super.removeItem(at: url)
    }
}
