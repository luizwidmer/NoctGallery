import Foundation

actor TemporaryExportStore {
    enum ExportError: LocalizedError {
        case invalidExportURL

        var errorDescription: String? {
            "The temporary export location is invalid."
        }
    }

    private let rootURL: URL
    private let fileManager: FileManager
    private var sessionID = UUID()

    init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.rootURL = rootURL ?? fileManager.temporaryDirectory
            .appendingPathComponent("NoctGalleryShareExports", isDirectory: true)
    }

    func currentSession() -> UUID { sessionID }

    func byteCount() throws -> Int64 {
        guard fileManager.fileExists(atPath: rootURL.path) else { return 0 }
        return try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.fileSizeKey]).reduce(0) {
            $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
    }

    func write(_ image: SanitizedImage, session: UUID? = nil) throws -> URL {
        if let session, session != sessionID { throw CancellationError() }
        guard ["heic", "jpg", "png"].contains(image.fileExtension) else {
            throw ExportError.invalidExportURL
        }
        try prepareDirectory()
        let filename = "shared-\(UUID().uuidString.lowercased()).\(image.fileExtension)"
        let url = rootURL.appendingPathComponent(filename, isDirectory: false)
        do {
            try image.data.write(to: url, options: [.atomic, .completeFileProtection])
            try applyProtection(to: url, permissions: 0o600)
        } catch {
            try? fileManager.removeItem(at: url)
            throw error
        }
        return url
    }

    func remove(_ url: URL) throws {
        guard contains(url) else { throw ExportError.invalidExportURL }
        try MediaFileProtection.removeIfPresent(url, using: fileManager)
    }

    /// Attempts every removal and reports whether older review copies still need cleanup.
    func discard(_ urls: [URL]) throws -> Bool {
        var firstFailure: Error?
        for url in urls {
            do { try remove(url) }
            catch { firstFailure = firstFailure ?? error }
        }
        if let firstFailure { throw firstFailure }
        return !(try MediaFileProtection.contentsIfPresent(rootURL, using: fileManager)).isEmpty
    }

    func adoptVideo(_ source: URL, session expected: UUID) throws -> URL {
        guard expected == sessionID else { throw CancellationError() }
        try prepareDirectory()
        let url = rootURL.appendingPathComponent("shared-\(UUID().uuidString.lowercased()).mov")
        do {
            try fileManager.moveItem(at: source, to: url)
            try applyProtection(to: url, permissions: 0o600)
            return url
        } catch { try? fileManager.removeItem(at: url); throw error }
    }

    func purgeAll() throws {
        try MediaFileProtection.removeIfPresent(rootURL, using: fileManager)
    }

    /// Invalidates work started before reset, including an export still decoding.
    func reset() throws {
        sessionID = UUID()
        try purgeAll()
    }

    private func prepareDirectory() throws {
        try fileManager.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let attributes = try fileManager.attributesOfItem(atPath: rootURL.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw ExportError.invalidExportURL
        }
        try applyProtection(to: rootURL, permissions: 0o700)
    }

    private func contains(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        // Only files returned by write are eligible, never a nested path that
        // could traverse a symbolic link into another directory.
        let candidate = url.standardizedFileURL
        return candidate.deletingLastPathComponent().path == rootURL.standardizedFileURL.path
            && candidate.lastPathComponent.hasPrefix("shared-")
    }

    private func applyProtection(to url: URL, permissions: Int) throws {
        try fileManager.setAttributes([
            .protectionKey: FileProtectionType.complete,
            .posixPermissions: permissions
        ], ofItemAtPath: url.path)
        var protectedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedURL.setResourceValues(values)
    }
}
