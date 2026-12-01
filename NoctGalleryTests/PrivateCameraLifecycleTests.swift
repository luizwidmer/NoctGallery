@preconcurrency import AVFoundation
import Combine
import Photos
import XCTest
@testable import NoctGallery

final class PrivateCameraLifecycleTests: XCTestCase {
    @MainActor
    func testCancelledPhotoSaveClearsBusyStateAndAllowsRetry() async throws {
        let suite = "GalleryCaptureTest-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try MediaFileProtection.prepareDirectory(root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = GallerySettingsStore(service: suite, defaults: defaults)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? settings.purge()
            defaults.removePersistentDomain(forName: suite)
        }
        let store = PrivateMediaStore(root: root.appendingPathComponent("vault"), keys: MemoryPrivateMediaKeys())
        let credentials = GalleryLockStore(persistence: MemoryGalleryLockPersistence())
        _ = try await credentials.configure(mode: .off, pin: "", keys: [])
        let model = GalleryViewModel(library: PhotoLibraryService(authorizationStatus: { .denied }),
            exportStore: TemporaryExportStore(rootURL: root.appendingPathComponent("exports")),
            privateStore: store, workStore: MediaWorkStore(root: root.appendingPathComponent("work")),
            defaults: defaults, lock: GalleryLockController(store: credentials), preferencesDomain: suite, settingsStore: settings)
        await model.start()
        let unlocked = await model.unlockPrivate()
        XCTAssertTrue(unlocked)
        let photo = try GalleryDuressPractice.sampleImage(index: 0)

        // Both tasks use the main actor. Install the observer before yielding to the save.
        let save = Task { try await model.saveCapture(photo: photo, video: nil, profile: nil) }
        let observation = model.$exportingAssetID.first(where: { $0 == "camera" }).sink { _ in
            save.cancel()
        }
        do { try await save.value; XCTFail("Cancelled capture was saved") } catch is CancellationError {}
        observation.cancel()
        XCTAssertFalse(model.isProcessing)
        XCTAssertNil(model.processingMessage)
        XCTAssertTrue(model.privateAssets.isEmpty)
        let afterCancellation = try await store.list()
        XCTAssertTrue(afterCancellation.isEmpty)

        try await model.saveCapture(photo: photo, video: nil, profile: nil)
        let afterRetry = try await store.list()
        XCTAssertEqual(afterRetry.count, 1)
        XCTAssertEqual(model.privateAssets.map(\.id), afterRetry.map(\.id))
        XCTAssertFalse(model.isProcessing)
    }

    @MainActor
    func testMicrophoneAndPendingStopThroughRecordingOutcomes() async throws {
        enum Outcome { case finish, error, close, silent }
        let session = CameraSessionFixture()
        let output = MovieOutputFixture()
        let engine = PrivateCameraEngine(session: session, movieOutput: output, makeMicrophone: metadataInput)
        for outcome in [Outcome.finish, .error, .close, .silent] {
            let url = URL(fileURLWithPath: "/tmp/\(UUID()).mov")
            let requested = XCTestExpectation(description: "Movie requested")
            output.requested = requested
            let capture = Task { try await engine.record(to: url, rotation: 90, audio: outcome != .silent) }
            let startResult = await XCTWaiter.fulfillment(of: [requested], timeout: 3)
            guard startResult == .completed else { XCTFail("Movie request missing"); return }
            XCTAssertEqual(session.hasInput, outcome != .silent)

            if outcome == .finish || outcome == .close {
                let stopped = XCTestExpectation(description: "Pending stop honored at startup")
                output.stopped = stopped
                if outcome == .finish { engine.finishRecording() } else { engine.stop() }
                // The fixture first reports a pending file, then a writing file.
                engine.fileOutput(output, didStartRecordingTo: url, from: [])
                let stopResult = await XCTWaiter.fulfillment(of: [stopped], timeout: 3)
                XCTAssertEqual(stopResult, .completed)
                if outcome == .close { XCTAssertFalse(session.hasInput) }
            }
            let error: Error? = outcome == .error ? PrivateCameraEngine.CameraError.captureFailed : nil
            engine.fileOutput(output, didFinishRecordingTo: url, from: [], error: error)
            do {
                let savedURL = try await capture.value
                XCTAssertTrue(outcome == .finish || outcome == .silent)
                XCTAssertEqual(savedURL, url)
            } catch is CancellationError {
                XCTAssertEqual(outcome, .close)
            } catch PrivateCameraEngine.CameraError.captureFailed {
                XCTAssertEqual(outcome, .error)
            }
            XCTAssertFalse(session.hasInput)
        }
    }
}

// A timed metadata input exercises the capture graph without requesting a device.
private func metadataInput() throws -> AVCaptureInput {
    let specification: [String: String] = [
        kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.example.fixture",
        kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_UTF8 as String
    ]
    var description: CMMetadataFormatDescription?
    let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: kCFAllocatorDefault,
        metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [specification] as CFArray,
        formatDescriptionOut: &description)
    guard status == noErr, let description else { throw PrivateCameraEngine.CameraError.unavailable }
    return AVCaptureMetadataInput(formatDescription: description, clock: CMClockGetHostTimeClock())
}

private final class CameraSessionFixture: AVCaptureSession, @unchecked Sendable {
    private let lock = NSLock()
    private var attached = false
    var hasInput: Bool { lock.withLock { attached } }
    override var isRunning: Bool { true }
    override func stopRunning() {}
    override func canAddInput(_ input: AVCaptureInput) -> Bool { true }
    override func addInput(_ input: AVCaptureInput) { lock.withLock { attached = true } }
    override func removeInput(_ input: AVCaptureInput) { lock.withLock { attached = false } }
}

private final class MovieOutputFixture: AVCaptureMovieFileOutput, @unchecked Sendable {
    var requested: XCTestExpectation?
    var stopped: XCTestExpectation?
    private var checkedStartup = false
    override var isRecording: Bool {
        defer { checkedStartup = true }
        return checkedStartup
    }

    override func startRecording(to outputFileURL: URL, recordingDelegate delegate: any AVCaptureFileOutputRecordingDelegate) {
        checkedStartup = false
        requested?.fulfill()
    }

    override func stopRecording() { stopped?.fulfill() }
}
