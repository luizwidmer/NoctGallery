@preconcurrency import AVFoundation
import Foundation

/// Session graph mutations and capture completion state belong to one queue.
/// The preview layer is the only external consumer of the capture session.
final class PrivateCameraEngine: NSObject, @unchecked Sendable, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session: AVCaptureSession
    private let queue = DispatchQueue(label: "NoctGallery.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput: AVCaptureMovieFileOutput
    private let makeMicrophone: @Sendable () throws -> AVCaptureInput
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureInput?
    private var pendingPhoto: (id: Int64, continuation: CheckedContinuation<Data, Error>)?
    private var movieContinuation: CheckedContinuation<URL, Error>?
    private enum RecordingStop { case save, discard }
    private var recordingStop: RecordingStop?
    private var configured = false

    init(session: AVCaptureSession = AVCaptureSession(), movieOutput: AVCaptureMovieFileOutput = AVCaptureMovieFileOutput(),
         makeMicrophone: @escaping @Sendable () throws -> AVCaptureInput = {
             guard let device = AVCaptureDevice.default(for: .audio) else { throw CameraError.unavailable }
             return try AVCaptureDeviceInput(device: device)
         }) {
        self.session = session
        self.movieOutput = movieOutput
        self.makeMicrophone = makeMicrophone
        super.init()
    }

    struct Controls: Sendable {
        var minimumZoom: Double = 1
        var maximumZoom: Double = 1
        var minimumExposure: Double = -2
        var maximumExposure: Double = 2
        var flashAvailable = false
    }

    func controls() async throws -> Controls {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let device = self.videoInput?.device else { continuation.resume(throwing: CameraError.unavailable); return }
                continuation.resume(returning: Controls(minimumZoom: Double(device.minAvailableVideoZoomFactor),
                    maximumZoom: Double(min(6, device.maxAvailableVideoZoomFactor)), minimumExposure: Double(max(-2, device.minExposureTargetBias)),
                    maximumExposure: Double(min(2, device.maxExposureTargetBias)), flashAvailable: device.hasFlash))
            }
        }
    }

    func adjust(zoom: Double, exposure: Double) async throws {
        guard zoom.isFinite, exposure.isFinite else { throw CameraError.unavailable }
        try await perform {
            guard let device = self.videoInput?.device else { throw CameraError.unavailable }
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.videoZoomFactor = min(device.maxAvailableVideoZoomFactor, max(device.minAvailableVideoZoomFactor, CGFloat(zoom)))
            device.setExposureTargetBias(min(device.maxExposureTargetBias, max(device.minExposureTargetBias, Float(exposure))), completionHandler: nil)
        }
    }

    func focus(at point: CGPoint) async throws {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else { throw CameraError.unavailable }
        try await perform {
            guard let device = self.videoInput?.device else { throw CameraError.unavailable }
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
                if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            }
        }
    }

    enum CameraError: LocalizedError {
        case unavailable, permission, busy, captureFailed
        var errorDescription: String? {
            switch self {
            case .unavailable: "A camera is unavailable on this device. The private gallery still works without one."
            case .permission: "Camera access is required. Enable it in iOS Settings."
            case .busy: "Wait for the current capture to finish."
            case .captureFailed: "The capture could not be saved."
            }
        }
    }

    @MainActor func start() async throws {
        try Task.checkCancellation()
        try await perform {
            if !self.configured {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { throw CameraError.unavailable }
                let input = try AVCaptureDeviceInput(device: device)
                self.session.beginConfiguration()
                defer { self.session.commitConfiguration() }
                self.session.sessionPreset = .hd1920x1080
                guard self.session.canAddInput(input), self.session.canAddOutput(self.photoOutput),
                      self.session.canAddOutput(self.movieOutput) else { throw CameraError.unavailable }
                self.session.addInput(input)
                self.session.addOutput(self.photoOutput)
                self.session.addOutput(self.movieOutput)
                self.videoInput = input
                self.photoOutput.maxPhotoQualityPrioritization = .quality
                self.movieOutput.maxRecordedDuration = CMTime(seconds: 600, preferredTimescale: 600)
                self.movieOutput.maxRecordedFileSize = Int64(PrivateMediaStore.maximumBytes)
                self.movieOutput.metadata = []
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop() {
        queue.async {
            self.requestRecordingStop(cancel: true)
            self.pendingPhoto?.continuation.resume(throwing: CancellationError())
            self.pendingPhoto = nil
            if self.session.isRunning { self.session.stopRunning() }
            self.detachMicrophone()
        }
    }

    private func detachMicrophone() {
        guard let input = audioInput else { return }
        session.beginConfiguration()
        session.removeInput(input)
        audioInput = nil
        session.commitConfiguration()
    }

    func flip() async throws {
        try await perform {
            guard self.pendingPhoto == nil, self.movieContinuation == nil else { throw CameraError.busy }
            let position: AVCaptureDevice.Position = self.videoInput?.device.position == .back ? .front : .back
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else { throw CameraError.unavailable }
            let new = try AVCaptureDeviceInput(device: device)
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            let old = self.videoInput
            if let old { self.session.removeInput(old) }
            guard self.session.canAddInput(new) else {
                if let old, self.session.canAddInput(old) { self.session.addInput(old) }
                throw CameraError.unavailable
            }
            self.session.addInput(new)
            self.videoInput = new
        }
    }

    @MainActor func photo(rotation: CGFloat, flash: AVCaptureDevice.FlashMode = .off) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning else { continuation.resume(throwing: CameraError.unavailable); return }
                guard self.pendingPhoto == nil, self.movieContinuation == nil else { continuation.resume(throwing: CameraError.busy); return }
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                self.pendingPhoto = (settings.uniqueID, continuation)
                settings.photoQualityPrioritization = .quality
                if self.photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
                if let connection = self.photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                    connection.videoRotationAngle = rotation
                }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    @MainActor func record(to url: URL, rotation: CGFloat, audio: Bool) async throws -> URL {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.session.isRunning else { throw CameraError.unavailable }
                    guard self.movieContinuation == nil, self.pendingPhoto == nil else { throw CameraError.busy }
                    if audio {
                        let input = try self.makeMicrophone()
                        self.session.beginConfiguration()
                        defer { self.session.commitConfiguration() }
                        guard self.session.canAddInput(input) else { throw CameraError.unavailable }
                        self.session.addInput(input)
                        self.audioInput = input
                    }
                    if let connection = self.movieOutput.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                        connection.videoRotationAngle = rotation
                    }
                    self.recordingStop = nil
                    self.movieContinuation = continuation
                    self.movieOutput.startRecording(to: url, recordingDelegate: self)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func finishRecording() { queue.async { self.requestRecordingStop(cancel: false) } }

    private func requestRecordingStop(cancel: Bool) {
        guard movieContinuation != nil else { return }
        if cancel { recordingStop = .discard }
        else if recordingStop == nil { recordingStop = .save }
        if movieOutput.isRecording { movieOutput.stopRecording() }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        queue.async {
            if self.recordingStop != nil, self.movieOutput.isRecording { self.movieOutput.stopRecording() }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let data = photo.fileDataRepresentation()
        queue.async {
            guard self.pendingPhoto?.id == id, let continuation = self.pendingPhoto?.continuation else { return }
            self.pendingPhoto = nil
            if let error { continuation.resume(throwing: error) }
            else if let data { continuation.resume(returning: data) }
            else { continuation.resume(throwing: CameraError.captureFailed) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard self.pendingPhoto?.id == id, let continuation = self.pendingPhoto?.continuation else { return }
            self.pendingPhoto = nil
            continuation.resume(throwing: error ?? CameraError.captureFailed)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        queue.async {
            let continuation = self.movieContinuation
            self.movieContinuation = nil
            self.detachMicrophone()
            if self.recordingStop == .discard { continuation?.resume(throwing: CancellationError()) }
            else if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                continuation?.resume(throwing: error)
            } else { continuation?.resume(returning: outputFileURL) }
            self.recordingStop = nil
        }
    }

    @MainActor private func perform(_ action: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { do { try action(); continuation.resume() } catch { continuation.resume(throwing: error) } }
        }
    }
}
