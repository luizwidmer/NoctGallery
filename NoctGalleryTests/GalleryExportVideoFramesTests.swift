@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import XCTest
@testable import NoctGallery

final class GalleryExportVideoFramesTests: XCTestCase {
    private static let sampleTicks: [Int64] = [0, 6, 15, 18, 24]
    private static let scale: CMTimeScale = 30

    func testVariableFrameTimesAndPixelsMatchWhenSteppingInBothDirections() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeClip(to: url, rotated: true)
        let frames = try await GalleryExportVideoFrames.open(url: url)
        let expectedTimes = Self.sampleTicks.map { CMTime(value: $0, timescale: Self.scale) }
        XCTAssertEqual(frames.times.count, expectedTimes.count)
        for (index, pair) in zip(frames.times, expectedTimes).enumerated() {
            XCTAssertEqual(CMTimeCompare(pair.0, pair.1), 0)
            XCTAssertEqual(frames.index(atOrBefore: pair.1), index)
        }
        XCTAssertEqual(frames.index(atOrBefore: CMTime(value: 14, timescale: Self.scale)), 1)
        XCTAssertEqual(frames.index(atOrBefore: CMTime(value: -1, timescale: Self.scale)), 0)
        XCTAssertEqual(frames.index(atOrBefore: CMTime(value: 60, timescale: Self.scale)), 4)
        XCTAssertEqual(frames.index(atOrBefore: .invalid), 0)

        var means: [Int: Double] = [:]
        for index in [4, 3, 2, 1, 0, 1, 2, 3, 4] {
            let image = try await frames.image(at: index)
            XCTAssertEqual(image.width, 64)
            XCTAssertEqual(image.height, 96)
            let values = try grayscale(image)
            let mean = Double(values.reduce(0) { $0 + Int($1) }) / Double(values.count)
            if let previous = means[index] { XCTAssertEqual(mean, previous, accuracy: 1) }
            means[index] = mean
        }
        for index in 1..<expectedTimes.count {
            let previous = try XCTUnwrap(means[index - 1])
            let current = try XCTUnwrap(means[index])
            XCTAssertGreaterThan(current - previous, 12, "Each frame has a distinct, increasing brightness.")
        }
        for index in [-1, expectedTimes.count] {
            do {
                _ = try await frames.image(at: index)
                XCTFail("An index beyond the clip should be rejected.")
            } catch {}
        }
    }

    func testInspectionShowsBothMovingFaceBlursInEveryEncodedFrame() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try MediaFileProtection.prepareDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mov")
        let exported = directory.appendingPathComponent("review.mov")
        try await Self.writeClip(to: source, rotated: false)
        let left = CGRect(x: 0.12, y: 0.1, width: 0.34, height: 0.4)
        let right = CGRect(x: 0.54, y: 0.5, width: 0.34, height: 0.4)
        let covers = [(left, 0.42), (right, -0.42)].map { rect, travel in
            GalleryRedaction(rect: rect, keyframes: [
                .init(time: 0, rect: rect), .init(time: 0.8, rect: rect.offsetBy(dx: travel, dy: 0))
            ], detectionKind: .face, style: .blur, isOval: true)
        }
        _ = try await VideoSanitizer.sanitize(asset: AVURLAsset(url: source), to: exported, profile: nil,
                                               edits: .init(redactions: covers))
        let frames = try await GalleryExportVideoFrames.open(url: exported)
        XCTAssertGreaterThanOrEqual(frames.times.count, 3)
        for (index, time) in frames.times.enumerated() {
            let image = try await frames.image(at: index)
            let pixels = try grayscale(image)
            for cover in covers {
                let expected = cover.rect(at: time.seconds)
                XCTAssertLessThan(contrast(pixels, in: image, around: CGPoint(x: expected.midX, y: expected.midY)), 28,
                                  "The checker pattern should be blurred at the center of each moving oval on frame \(index + 1).")
            }
            XCTAssertGreaterThan(contrast(pixels, in: image, around: CGPoint(x: 0.05, y: 0.5)), 45,
                                 "The same encoded frame should retain sharp detail outside both ovals.")
        }
    }

    @MainActor
    func testEditInspectedFrameInTrimmedBatchAndReviewTheCorrectedExport() async throws {
        let suite = "GalleryFrameEdit-" + UUID().uuidString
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
        let model = GalleryViewModel(exportStore: TemporaryExportStore(rootURL: root.appendingPathComponent("exports")),
            privateStore: store, workStore: MediaWorkStore(root: root.appendingPathComponent("work")), defaults: defaults,
            lock: GalleryLockController(store: credentials), preferencesDomain: suite, settingsStore: settings)
        await model.start()
        let unlocked = await model.unlockPrivate()
        XCTAssertTrue(unlocked)
        let session = try await store.currentSession()
        let photoURL = root.appendingPathComponent("photo.png")
        let png = try GalleryDuressPractice.sampleImage(index: 0)
        try png.write(to: photoURL)
        let photo = try await store.save(file: photoURL, fileExtension: "png", kind: .photo, width: 480, height: 320,
                                         duration: 0, thumbnail: png, profile: nil, session: session)
        let clipURL = root.appendingPathComponent("clip.mov")
        try await Self.writeClip(to: clipURL, rotated: false)
        let clip = try await store.save(file: clipURL, fileExtension: "mov", kind: .video, width: 96, height: 64,
            duration: 1, thumbnail: try await VideoSanitizer.thumbnail(url: clipURL), profile: nil, session: session)
        let misplaced = CGRect(x: 0.05, y: 0.1, width: 0.30, height: 0.36)
        let corrected = misplaced.offsetBy(dx: 0.48, dy: 0)
        let otherFace = GalleryRedaction(rect: misplaced.offsetBy(dx: 0.10, dy: 0.48), detectionKind: .face,
                                         style: .blur, isOval: true)
        var edits = GalleryShareEdits(redactions: [.init(rect: misplaced, detectionKind: .face, isOval: true), otherFace],
                                      trimStart: 0.1, trimEnd: 0.97)
        model.beginShare([photo, clip])
        let request = try XCTUnwrap(model.shareRequest)
        await model.prepareShares(assets: request.assets, configuration: .init(), profile: nil,
                                  itemEdits: [clip.id: edits], requestID: request.id)
        let original = try XCTUnwrap(model.sharePayload, model.errorMessage ?? "")
        let item = try XCTUnwrap(original.items.first { $0.sourceID == clip.id })
        XCTAssertNil(original.items.first { $0.sourceID == photo.id }?.frameToEdit(at: .zero))
        XCTAssertNil(item.frameToEdit(at: .invalid))
        XCTAssertNil(item.frameToEdit(at: CMTime(value: 8, timescale: 1)))
        let frames = try await GalleryExportVideoFrames.open(url: item.url)
        guard frames.times.count >= 3 else { return XCTFail("Expected first, middle, and last exported frames.") }
        let targets = try frames.times.map { try XCTUnwrap(item.frameToEdit(at: $0)) }
        XCTAssertNil(targets.first?.previousSourceTime)
        XCTAssertNil(targets.last?.nextSourceTime)
        for index in 1..<targets.count {
            XCTAssertEqual(targets[index].previousSourceTime, targets[index - 1].sourceTime)
            XCTAssertEqual(targets[index - 1].nextSourceTime, targets[index].sourceTime)
        }
        let between = CMTimeMultiplyByRatio(CMTimeAdd(frames.times[0], frames.times[1]), multiplier: 1, divisor: 2)
        XCTAssertNil(item.frameToEdit(at: between))
        let sourceFrames = try await GalleryExportVideoFrames.open(url: clipURL)
        let selected = try XCTUnwrap((1..<(targets.count - 1)).first {
            sourceFrames.index(atOrBefore: targets[$0].sourceTime) != sourceFrames.index(atOrBefore: frames.times[$0])
        }, "Choose a frame where an unadjusted export timestamp would show a different source picture.")
        let exportTime = frames.times[selected]
        let target = targets[selected]
        XCTAssertEqual(target.sourceTime.seconds - exportTime.seconds, edits.trimStart, accuracy: 0.00001)
        let before = try await frames.image(at: selected)
        let correctCenter = CGPoint(x: corrected.midX, y: corrected.midY)
        XCTAssertGreaterThan(contrast(try grayscale(before), in: before, around: correctCenter), 45)

        await model.editShareAgain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
        let source = try XCTUnwrap(request.assets.first { $0.id == item.sourceID })
        let preview = try await model.shareEditorImage(for: source, exactVideoTime: target.sourceTime)
        let sourcePixels = try grayscale(XCTUnwrap(preview.cgImage))
        func mean(_ values: [UInt8]) -> Double { Double(values.reduce(0) { $0 + Int($1) }) / Double(values.count) }
        // Every input picture has a unique brightness. Check the picture encoded into the export
        // and distinguish it from the picture that the unadjusted export time would have selected.
        let displayedMean = mean(try grayscale(before))
        XCTAssertEqual(mean(sourcePixels), displayedMean, accuracy: 12)
        let wrongPicture = try await sourceFrames.image(at: sourceFrames.index(atOrBefore: exportTime))
        XCTAssertGreaterThan(abs(mean(try grayscale(wrongPicture)) - displayedMean), 20)
        let heldTime = CMTime(value: 12, timescale: Self.scale)
        let heldSource = try await model.shareEditorImage(for: source, exactVideoTime: heldTime)
        let expectedHeld = try await sourceFrames.image(at: sourceFrames.index(atOrBefore: heldTime))
        XCTAssertEqual(mean(try grayscale(XCTUnwrap(heldSource.cgImage))), mean(try grayscale(expectedHeld)), accuracy: 12)
        XCTAssertTrue(edits.redactions[0].setRect(corrected, for: target))
        XCTAssertEqual(edits.redactions[1], otherFace)

        await model.prepareShares(assets: request.assets, configuration: .init(), profile: nil,
                                  itemEdits: [clip.id: edits], requestID: request.id)
        let updated = try XCTUnwrap(model.sharePayload, model.errorMessage ?? "")
        XCTAssertNotEqual(original.id, updated.id)
        XCTAssertEqual(updated.items.map(\.sourceID), [photo.id, clip.id])
        let correctedFrames = try await GalleryExportVideoFrames.open(url: updated.items[1].url)
        XCTAssertEqual(correctedFrames.times, frames.times)
        for index in correctedFrames.times.indices {
            let image = try await correctedFrames.image(at: index)
            let pixels = try grayscale(image)
            let correctedContrast = contrast(pixels, in: image, around: correctCenter)
            let previousContrast = contrast(pixels, in: image, around: CGPoint(x: misplaced.midX, y: misplaced.midY))
            if index == selected {
                XCTAssertLessThan(correctedContrast, 28)
                XCTAssertGreaterThan(previousContrast, 45)
            } else {
                XCTAssertGreaterThan(correctedContrast, 45)
                XCTAssertLessThan(previousContrast, 28)
            }
            XCTAssertLessThan(contrast(pixels, in: image, around: CGPoint(x: otherFace.rect.midX, y: otherFace.rect.midY)), 28)
        }
        await model.lockPrivate()
    }

    func testFrameCorrectionPreservesNeighboringSixtyFPSKeyframesAndOvalTilt() throws {
        let times = (0...4).map { CMTime(value: Int64($0), timescale: 60) }
        let first = CGRect(x: 0.1, y: 0.15, width: 0.32, height: 0.40)
        let axes = GalleryOvalAxes(horizontal: .init(x: 0.43, y: 0.10), vertical: .init(x: -0.13, y: 0.45))
        let track = times.enumerated().map { index, time in
            GalleryCoverKeyframe(time: time.seconds, rect: first.offsetBy(dx: Double(index) * 0.03, dy: 0), ovalAxes: axes)
        }
        var oval = GalleryRedaction(rect: first, keyframes: track, detectionKind: .face, isOval: true, ovalAxes: axes)
        let target = GalleryVideoFrameEdit(sourceTime: times[2], previousSourceTime: times[1], nextSourceTime: times[3])
        let corrected = first.offsetBy(dx: 0.25, dy: 0.10)
        XCTAssertTrue(oval.setRect(corrected, for: target))
        XCTAssertEqual(oval.keyframes.count, track.count)
        for index in [0, 1, 3, 4] {
            XCTAssertEqual(oval.keyframes[index], track[index])
        }
        XCTAssertEqual(oval.rect(at: times[2].seconds), corrected)
        XCTAssertEqual(oval.ovalAxes(at: times[2].seconds), axes)
        XCTAssertTrue(oval.isValid)
    }

    private func contrast(_ pixels: [UInt8], in image: CGImage, around point: CGPoint) -> Int {
        let centerX = Int(point.x * CGFloat(image.width))
        let centerY = Int(point.y * CGFloat(image.height))
        var low: UInt8 = 255, high: UInt8 = 0
        for y in (centerY - 3)...(centerY + 3) {
            for x in (centerX - 3)...(centerX + 3) {
                let value = pixels[y * image.width + x]
                low = min(low, value)
                high = max(high, value)
            }
        }
        return Int(high) - Int(low)
    }

    private func grayscale(_ image: CGImage) throws -> [UInt8] {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: pixels, count: image.width * image.height))
    }

    private static func writeClip(to url: URL, rotated: Bool) async throws {
        let width = 96, height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieTimeScale = scale
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.mediaTimeScale = scale
        if rotated { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for (index, tick) in sampleTicks.enumerated() {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw VideoSanitizer.VideoError.conversionFailed }
                try await Task.sleep(for: .milliseconds(2))
            }
            var allocation: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &allocation), kCVReturnSuccess)
            let buffer = try XCTUnwrap(allocation)
            CVPixelBufferLockBaseAddress(buffer, [])
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<UInt32>.stride
            for y in 0..<height {
                for x in 0..<width {
                    let brightness = 55 + index * 35 + ((x / 3 + y / 3).isMultiple(of: 2) ? 50 : -50)
                    pixels[y * stride + x] = 0xff00_0000 | UInt32(brightness) * 0x0001_0101
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: tick, timescale: scale)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 30, timescale: scale))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
    }
}
