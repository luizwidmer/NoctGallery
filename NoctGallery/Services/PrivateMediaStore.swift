import CryptoKit
import Foundation
import Security

protocol PrivateMediaKeyStore: Sendable {
    func loadOrCreate(allowCreate: Bool) throws -> Data
    func replace(_ data: Data) throws
    func delete() throws
}

struct KeychainPrivateMediaKeyStore: PrivateMediaKeyStore {
    let service: String
    init(service: String = (Bundle.main.bundleIdentifier ?? "NoctGallery") + ".private-media.v1") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "master", kSecAttrSynchronizable as String: false]
    }

    func loadOrCreate(allowCreate: Bool) throws -> Data {
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 { return data }
        guard status == errSecItemNotFound, allowCreate else { throw PrivateMediaStore.StoreError.keyUnavailable }
        var bytes = Data(count: 32)
        let randomStatus = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard randomStatus == errSecSuccess else { throw PrivateMediaStore.StoreError.keyUnavailable }
        var create = query
        create[kSecValueData as String] = bytes
        create[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(create as CFDictionary, nil) == errSecSuccess else { throw PrivateMediaStore.StoreError.keyUnavailable }
        return bytes
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PrivateMediaStore.StoreError.keyUnavailable }
    }

    func replace(_ data: Data) throws {
        guard data.count == 32 else { throw PrivateMediaStore.StoreError.keyUnavailable }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw PrivateMediaStore.StoreError.keyUnavailable }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw PrivateMediaStore.StoreError.keyUnavailable }
    }
}

/// All persistent records, thumbnails and media are encrypted. Large files are
/// sealed in bounded chunks; AAD binds each chunk to its item, position and size.
/// File-system operations are actor-serialized, including lock/reset/import.
actor PrivateMediaStore {
    enum StoreError: LocalizedError {
        case locked, keyUnavailable, invalidRecord, mediaTooLarge, resetPending, tooManyTags
        var errorDescription: String? {
            switch self {
            case .locked: "Unlock the private gallery to continue."
            case .keyUnavailable: "The private gallery key is unavailable. Existing media has not been replaced."
            case .invalidRecord: "This private item is damaged or could not be authenticated."
            case .mediaTooLarge: "Private media must be between 1 byte and 1 GB."
            case .resetPending: "A private gallery reset must finish before opening it."
            case .tooManyTags: "Each item can have up to 32 tags. Remove tags from the full item or add fewer tags."
            }
        }
    }

    struct StoredRecord: Codable {
        let version: Int
        let asset: PhotoAssetRecord
        let fileExtension: String
        let byteCount: Int
        let chunkCount: Int
        var resources: [GalleryStoredResource]? = nil
    }

    static let maximumBytes = 1_024 * 1_024 * 1_024
    static let chunkSize = 1_024 * 1_024
    private let root: URL
    private let keys: any PrivateMediaKeyStore
    private var master: SymmetricKey?
    private var session = UUID()
    private let manager = FileManager.default

    init(root: URL? = nil, keys: any PrivateMediaKeyStore = KeychainPrivateMediaKeyStore()) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PrivateGallery", isDirectory: true)
        self.keys = keys
    }

    func currentSession() throws -> UUID {
        guard master != nil else { throw StoreError.locked }
        return session
    }

    func unlock() throws -> [PhotoAssetRecord] {
        if manager.fileExists(atPath: root.appendingPathComponent("reset.pending").path)
            || manager.fileExists(atPath: root.appendingPathComponent("duress.ready").path)
            || manager.fileExists(atPath: duressOld.path) { throw StoreError.resetPending }
        try MediaFileProtection.prepareDirectory(root)
        let hasItems = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .contains { UUID(uuidString: $0.lastPathComponent) != nil || $0.lastPathComponent == "organization.sealed" }
        let data = try keys.loadOrCreate(allowCreate: !hasItems)
        master = SymmetricKey(data: data)
        session = UUID()
        do {
            // Incomplete imports are never made visible as saved items.
            for url in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where url.lastPathComponent.hasPrefix("staging-") { try manager.removeItem(at: url) }
            try purgeExpiredDeleted()
            return try list()
        } catch { master = nil; throw error }
    }

    func lock() { master = nil; session = UUID() }

    func list() throws -> [PhotoAssetRecord] {
        guard master != nil else { throw StoreError.locked }
        let organization = try organization()
        return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil && organization.items[$0.lastPathComponent]?.deletedAt == nil }
            .map { try record(id: $0.lastPathComponent, organization: organization).asset }
            .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
    }

    func save(file: URL, fileExtension: String, kind: GalleryMediaKind, width: Int, height: Int,
              duration: Double, thumbnail: Data, profile: SyntheticMetadataProfile?, session expected: UUID) throws -> PhotoAssetRecord {
        try requireSession(expected)
        guard ["jpg", "heic", "png", "mov", "mp4", "m4v"].contains(fileExtension),
              width > 0, height > 0, duration.isFinite, duration >= 0, thumbnail.count <= 4_194_304 else { throw StoreError.invalidRecord }
        if let profile { _ = try profile.validated() }
        let attributes = try manager.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= Self.maximumBytes else { throw StoreError.mediaTooLarge }
        let id = UUID().uuidString.lowercased()
        var asset = PhotoAssetRecord(localIdentifier: id, creationDate: profile?.capturedAt ?? Date(), modificationDate: nil,
            pixelWidth: width, pixelHeight: height, kind: kind, duration: duration, source: .privateLibrary, decoyProfile: profile)
        asset.importedAt = Date()
        let count = (size + Self.chunkSize - 1) / Self.chunkSize
        let record = StoredRecord(version: 1, asset: asset, fileExtension: fileExtension, byteCount: size, chunkCount: count)
        let staging = root.appendingPathComponent("staging-" + id, isDirectory: true)
        try MediaFileProtection.prepareDirectory(staging)
        do {
            let key = try itemKey(id)
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let target = staging.appendingPathComponent("media.sealed")
            try MediaFileProtection.createFile(target)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var total = 0
            for index in 0..<count {
                try Task.checkCancellation()
                let plain = try input.read(upToCount: min(Self.chunkSize, size - total)) ?? Data()
                guard plain.count == min(Self.chunkSize, size - total) else { throw StoreError.invalidRecord }
                let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad(id, index, size)).combined!
                try output.write(contentsOf: sealed)
                total += plain.count
            }
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
            try output.synchronize()
            try seal(JSONEncoder().encode(record), to: staging.appendingPathComponent("record.sealed"), key: key, context: id + ":record")
            try seal(thumbnail, to: staging.appendingPathComponent("thumbnail.sealed"), key: key, context: id + ":thumbnail")
            try Task.checkCancellation()
            try manager.moveItem(at: staging, to: itemDirectory(id))
            return asset
        } catch { try? manager.removeItem(at: staging); throw error }
    }

    func thumbnail(id: String) throws -> Data {
        _ = try record(id: id)
        let key = try itemKey(id)
        return try open(itemDirectory(id).appendingPathComponent("thumbnail.sealed"), key: key, context: id + ":thumbnail", limit: 4_194_332)
    }

    func saveOriginal(resources: [GalleryOriginalResource], originalKind: GalleryOriginalKind?,
                      creationDate: Date?, kind: GalleryMediaKind, width: Int, height: Int,
                      duration: Double, thumbnail: Data, session expected: UUID) throws -> PhotoAssetRecord {
        try requireSession(expected)
        guard !resources.isEmpty, resources.count <= 3, width > 0, height > 0,
              duration.isFinite, duration >= 0, thumbnail.count <= 4_194_304,
              (kind == .video) == (resources.first?.role == .video),
              creationDate?.timeIntervalSince1970.isFinite != false,
              try GalleryOriginalFormats.classify(resources.map { ($0.role, $0.typeIdentifier) }) == originalKind else { throw StoreError.invalidRecord }
        var total = 0
        let manifest = try resources.map { resource -> GalleryStoredResource in
            guard GalleryOriginalFormats.suffix(for: resource.typeIdentifier) == resource.fileExtension else { throw StoreError.invalidRecord }
            let attributes = try manager.attributesOfItem(atPath: resource.url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size > 0, size <= Self.maximumBytes - total else { throw StoreError.mediaTooLarge }
            total += size
            return GalleryStoredResource(id: UUID().uuidString.lowercased(), role: resource.role,
                fileExtension: resource.fileExtension, typeIdentifier: resource.typeIdentifier,
                byteCount: size, chunkCount: (size + Self.chunkSize - 1) / Self.chunkSize)
        }
        let id = UUID().uuidString.lowercased()
        var asset = PhotoAssetRecord(localIdentifier: id, creationDate: creationDate ?? Date(), modificationDate: nil,
            pixelWidth: width, pixelHeight: height, kind: kind, duration: duration, source: .privateLibrary, originalKind: originalKind)
        asset.importedAt = Date()
        let first = manifest[0]
        let record = StoredRecord(version: 2, asset: asset, fileExtension: first.fileExtension,
            byteCount: first.byteCount, chunkCount: first.chunkCount, resources: manifest)
        let staging = root.appendingPathComponent("staging-" + id, isDirectory: true)
        try MediaFileProtection.prepareDirectory(staging)
        do {
            let key = try itemKey(id)
            for (source, resource) in zip(resources, manifest) {
                let input = try FileHandle(forReadingFrom: source.url)
                defer { try? input.close() }
                let target = staging.appendingPathComponent(resource.id + ".sealed")
                try MediaFileProtection.createFile(target)
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                var remaining = resource.byteCount
                for index in 0..<resource.chunkCount {
                    try Task.checkCancellation()
                    var plain = try input.read(upToCount: min(Self.chunkSize, remaining)) ?? Data()
                    defer { plain.resetBytes(in: plain.startIndex..<plain.endIndex) }
                    guard plain.count == min(Self.chunkSize, remaining) else { throw StoreError.invalidRecord }
                    try output.write(contentsOf: AES.GCM.seal(plain, using: key,
                        authenticating: resourceAAD(id, resource, index)).combined!)
                    remaining -= plain.count
                }
                guard remaining == 0, try input.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
                try output.synchronize()
            }
            try seal(JSONEncoder().encode(record), to: staging.appendingPathComponent("record.sealed"), key: key, context: id + ":record")
            try seal(thumbnail, to: staging.appendingPathComponent("thumbnail.sealed"), key: key, context: id + ":thumbnail")
            try Task.checkCancellation()
            try manager.moveItem(at: staging, to: itemDirectory(id))
            return asset
        } catch { try? manager.removeItem(at: staging); throw error }
    }

    func materialize(id: String, resourceID: String? = nil, to url: URL, session expected: UUID) throws {
        try requireSession(expected)
        let record = try record(id: id)
        let resources = mediaResources(record)
        guard let resource = resourceID == nil ? resources.first : resources.first(where: { $0.id == resourceID }) else { throw StoreError.invalidRecord }
        let input = try encryptedInput(id: id, resource: resource)
        defer { try? input.close() }
        try MediaFileProtection.createFile(url)
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            let key = try itemKey(id)
            var remaining = resource.byteCount
            for index in 0..<resource.chunkCount {
                try Task.checkCancellation()
                let bytes = min(Self.chunkSize, remaining)
                let sealed = try input.read(upToCount: bytes + 28) ?? Data()
                guard sealed.count == bytes + 28 else { throw StoreError.invalidRecord }
                var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: resourceAAD(id, resource, index))
                defer { plain.resetBytes(in: plain.startIndex..<plain.endIndex) }
                guard plain.count == bytes else { throw StoreError.invalidRecord }
                try output.write(contentsOf: plain)
                remaining -= bytes
            }
            guard remaining == 0, try input.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
            try output.synchronize()
        } catch { try? manager.removeItem(at: url); throw error }
    }

    func fileExtension(id: String) throws -> String { try record(id: id).fileExtension }

    func resources(id: String) throws -> [GalleryStoredResource] { mediaResources(try record(id: id)) }

    func storageItems() throws -> [String: GalleryStorageItem] {
        let organization = try organization()
        var result: [String: GalleryStorageItem] = [:]
        for asset in try list() {
            try Task.checkCancellation()
            let resources = mediaResources(try record(id: asset.id, organization: organization))
            var bytes: Int64 = 0
            for file in try manager.contentsOfDirectory(at: itemDirectory(asset.id), includingPropertiesForKeys: nil) {
                let attributes = try manager.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StoreError.invalidRecord }
                bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
            }
            result[asset.id] = .init(id: asset.id, mediaBytes: resources.reduce(0) { $0 + Int64($1.byteCount) }, storedBytes: bytes)
        }
        return result
    }

    /// Fingerprints all original components, without materializing plaintext files.
    func contentDigest(id: String, session expected: UUID) throws -> Data {
        try requireSession(expected)
        let resources = mediaResources(try record(id: id))
        let key = try itemKey(id)
        var digest = SHA256()
        digest.update(data: Data("NoctGallery.duplicate.v1".utf8))
        for resource in resources.sorted(by: { $0.role.rawValue < $1.role.rawValue }) {
            digest.update(data: Data("\(resource.role.rawValue):\(resource.fileExtension):\(resource.byteCount):".utf8))
            let input = try encryptedInput(id: id, resource: resource)
            defer { try? input.close() }
            var remaining = resource.byteCount
            for index in 0..<resource.chunkCount {
                try Task.checkCancellation()
                let bytes = min(Self.chunkSize, remaining)
                let sealed = try input.read(upToCount: bytes + 28) ?? Data()
                guard sealed.count == bytes + 28 else { throw StoreError.invalidRecord }
                var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: resourceAAD(id, resource, index))
                defer { plain.resetBytes(in: plain.startIndex..<plain.endIndex) }
                digest.update(data: plain)
                remaining -= plain.count
            }
            guard remaining == 0, try input.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
        }
        return Data(digest.finalize())
    }

    func setTextSearch(enabled: Bool, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        value.textSearchEnabled = enabled
        if !enabled { for id in Array(value.items.keys) { value.items[id]?.recognizedText = nil } }
        try saveOrganization(value)
        return value
    }

    func setRecognizedText(id: String, text: String, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        _ = try record(id: id)
        var value = try organization()
        guard value.textSearchEnabled == true else { throw StoreError.invalidRecord }
        var item = value.items[id] ?? .init()
        item.recognizedText = String(text.prefix(16_000))
        value.items[id] = item
        try saveOrganization(value)
        return value
    }

    func setVisualSearch(enabled: Bool, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        value.visualSearchEnabled = enabled
        if !enabled { for id in Array(value.items.keys) { value.items[id]?.visualTags = nil } }
        try saveOrganization(value)
        return value
    }

    func editSearchAliases(_ edit: GallerySearchAliasEdit, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        var groups = value.effectiveSearchAliasGroups
        switch edit {
        case .save(let group, let existingID):
            if let existingID {
                guard group.id == existingID, let index = groups.firstIndex(where: { $0.id == existingID }) else { throw GallerySearchAliasError.missingGroup }
                groups[index] = group
            } else {
                guard !groups.contains(where: { $0.id == group.id }) else { throw GallerySearchAliasError.missingGroup }
                groups.append(group)
            }
            value.searchAliasGroups = groups
        case .delete(let id):
            guard groups.contains(where: { $0.id == id }) else { throw GallerySearchAliasError.missingGroup }
            groups.removeAll { $0.id == id }; value.searchAliasGroups = groups
        case .restoreDefaults: value.searchAliasGroups = nil
        }
        try saveOrganization(value)
        return value
    }

    func setAIQueryInterpretation(enabled: Bool, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        value.aiQueryInterpretationEnabled = enabled
        try saveOrganization(value)
        return value
    }

    func setVisualTags(id: String, tags: [GalleryVisualTag], photoEdits: GalleryPhotoEdits? = nil, replacing previousTags: [GalleryVisualTag]? = nil, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        guard try record(id: id).asset.kind == .photo else { throw StoreError.invalidRecord }
        var value = try organization()
        guard value.visualSearchEnabled == true else { throw StoreError.invalidRecord }
        var item = value.items[id] ?? .init()
        guard item.photoEdits == photoEdits, item.visualTags == previousTags else { throw StoreError.invalidRecord }
        item.visualTags = tags
        value.items[id] = item
        try saveOrganization(value)
        return value
    }

    /// Authenticate every saved byte and compare it with the imported original
    /// before Photos deletion. This check creates no plaintext output file.
    func verifySavedCopy(id: String, original: URL, session expected: UUID) throws {
        try requireSession(expected)
        let record = try record(id: id)
        guard mediaResources(record).count == 1 else { throw StoreError.invalidRecord }
        try verifyResource(id: id, resource: mediaResources(record)[0], original: original)
    }

    func verifyOriginal(id: String, originals: [GalleryOriginalResource], session expected: UUID) throws {
        try requireSession(expected)
        let stored = mediaResources(try record(id: id))
        guard stored.count == originals.count else { throw StoreError.invalidRecord }
        for (resource, original) in zip(stored, originals) {
            guard resource.fileExtension == original.fileExtension,
                  resource.id.isEmpty || (resource.role == original.role && resource.typeIdentifier == original.typeIdentifier) else { throw StoreError.invalidRecord }
            try verifyResource(id: id, resource: resource, original: original.url)
        }
    }

    private func verifyResource(id: String, resource: GalleryStoredResource, original: URL) throws {
        _ = try thumbnail(id: id)
        let source = try FileHandle(forReadingFrom: original)
        defer { try? source.close() }
        let encrypted = try encryptedInput(id: id, resource: resource)
        defer { try? encrypted.close() }
        let key = try itemKey(id)
        var remaining = resource.byteCount
        for index in 0..<resource.chunkCount {
            try Task.checkCancellation()
            let count = min(Self.chunkSize, remaining)
            let sealed = try encrypted.read(upToCount: count + 28) ?? Data()
            guard sealed.count == count + 28 else { throw StoreError.invalidRecord }
            var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key,
                                        authenticating: resourceAAD(id, resource, index))
            defer { plain.resetBytes(in: plain.startIndex..<plain.endIndex) }
            guard plain.count == count, plain == (try source.read(upToCount: count)) else { throw StoreError.invalidRecord }
            remaining -= count
        }
        guard remaining == 0, try source.read(upToCount: 1)?.isEmpty != false,
              try encrypted.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
    }

    func delete(id: String, session expected: UUID? = nil) throws {
        if let expected { try requireSession(expected) }
        _ = try record(id: id)
        var organization = try organization()
        try manager.removeItem(at: itemDirectory(id))
        organization.items.removeValue(forKey: id)
        try saveOrganization(organization)
    }

    func organization() throws -> GalleryOrganization {
        guard master != nil else { throw StoreError.locked }
        let url = root.appendingPathComponent("organization.sealed")
        guard manager.fileExists(atPath: url.path) else { return .init() }
        var data = try open(url, key: organizationKey(), context: "NoctGallery.organization.v1", limit: 4_194_332)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        let value = try JSONDecoder().decode(GalleryOrganization.self, from: data).validated()
        return value
    }

    static let deletedRetention: TimeInterval = 7 * 24 * 60 * 60

    /// Recovery has its own thumbnail-only access. Ordinary record access still
    /// rejects deleted items, and originals must be restored before opening.
    func deletedThumbnail(id: String, session expected: UUID, now: Date = Date()) throws -> Data {
        try requireSession(expected)
        guard now.timeIntervalSince1970.isFinite, let deleted = try organization().items[id]?.deletedAt,
              now < deleted.addingTimeInterval(Self.deletedRetention) else { throw StoreError.invalidRecord }
        _ = try record(id: id, includingDeleted: true)
        return try open(itemDirectory(id).appendingPathComponent("thumbnail.sealed"), key: itemKey(id), context: id + ":thumbnail", limit: 4_194_332)
    }

    func recentlyDeleted() throws -> [GalleryDeletedItem] {
        var value = try organization()
        var missing: [String] = []
        let result = try value.items.compactMap { id, item -> GalleryDeletedItem? in
            guard let date = item.deletedAt else { return nil }
            // A previous permanent deletion may have removed the media before a
            // failed metadata write. Never offer those stale entries to restore.
            guard manager.fileExists(atPath: try itemDirectory(id).path) else { missing.append(id); return nil }
            return GalleryDeletedItem(asset: try record(id: id, includingDeleted: true).asset, deletedAt: date)
        }.sorted { $0.deletedAt > $1.deletedAt }
        if !missing.isEmpty {
            for id in missing { value.items.removeValue(forKey: id) }
            try saveOrganization(value)
        }
        return result
    }

    func recentlyDeletedBytes() throws -> Int64 {
        try recentlyDeleted().reduce(0) { total, item in
            try total + manager.contentsOfDirectory(at: itemDirectory(item.id), includingPropertiesForKeys: nil).reduce(Int64(0)) { sum, file in
                let attributes = try manager.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw StoreError.invalidRecord }
                return sum + ((attributes[.size] as? NSNumber)?.int64Value ?? 0)
            }
        }
    }

    func setRecentlyDeleted(enabled: Bool, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        // Disabling retention never silently erases or restores retained media.
        guard enabled || !value.items.values.contains(where: { $0.deletedAt != nil }) else { throw StoreError.invalidRecord }
        value.recentlyDeletedEnabled = enabled
        try saveOrganization(value)
        return value
    }

    func remove(ids: Set<String>, session expected: UUID, now: Date = Date()) throws {
        try requireSession(expected)
        guard !ids.isEmpty, ids.count <= 500, now.timeIntervalSince1970.isFinite else { throw StoreError.invalidRecord }
        var value = try organization()
        for id in ids { _ = try record(id: id, organization: value) }
        if value.recentlyDeletedEnabled == true {
            for id in ids { var item = value.items[id] ?? .init(); item.deletedAt = now; value.items[id] = item }
            try saveOrganization(value)
        } else {
            try permanentlyRemove(ids: ids, organization: &value)
        }
    }

    func restoreDeleted(ids: Set<String>, session expected: UUID, now: Date = Date()) throws {
        try requireSession(expected)
        guard !ids.isEmpty, ids.count <= 500, now.timeIntervalSince1970.isFinite else { throw StoreError.invalidRecord }
        var value = try organization()
        for id in ids {
            guard let date = value.items[id]?.deletedAt, now < date.addingTimeInterval(Self.deletedRetention) else { throw StoreError.invalidRecord }
            _ = try record(id: id, includingDeleted: true)
        }
        for id in ids { value.items[id]?.deletedAt = nil }
        try saveOrganization(value)
    }

    func emptyRecentlyDeleted(ids: Set<String>? = nil, session expected: UUID) throws {
        try requireSession(expected)
        var value = try organization()
        let deleted = Set(value.items.compactMap { $0.value.deletedAt == nil ? nil : $0.key })
        let selected = ids ?? deleted
        guard selected.isSubset(of: deleted), ids == nil || selected.count <= 500 else { throw StoreError.invalidRecord }
        if !selected.isEmpty { try permanentlyRemove(ids: selected, organization: &value) }
    }

    func purgeExpiredDeleted(now: Date = Date()) throws {
        guard now.timeIntervalSince1970.isFinite else { throw StoreError.invalidRecord }
        var value = try organization()
        let expired = Set(value.items.compactMap { id, item in
            item.deletedAt.map { now >= $0.addingTimeInterval(Self.deletedRetention) } == true ? id : nil
        })
        if !expired.isEmpty { try permanentlyRemove(ids: expired, organization: &value) }
    }

    private func permanentlyRemove(ids: Set<String>, organization value: inout GalleryOrganization) throws {
        do {
            for id in ids {
                let directory = try itemDirectory(id)
                if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
                value.items.removeValue(forKey: id)
            }
        } catch {
            // Preserve completed deletions when a later file cannot be removed.
            try? saveOrganization(value)
            throw error
        }
        try saveOrganization(value)
    }

    func saveAlbum(id: UUID? = nil, name: String, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        guard GalleryOrganization.validName(name) else { throw StoreError.invalidRecord }
        var value = try organization()
        if let id {
            guard let index = value.albums.firstIndex(where: { $0.id == id }) else { throw StoreError.invalidRecord }
            value.albums[index].name = name
        } else { value.albums.append(GalleryAlbum(id: UUID(), name: name)) }
        try saveOrganization(value)
        return value
    }

    func deleteAlbum(id: UUID, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        value.albums.removeAll { $0.id == id }
        for key in Array(value.items.keys) { value.items[key]?.albumIDs.remove(id) }
        try saveOrganization(value)
        return value
    }

    func editSmartAlbums(_ change: GallerySmartAlbumChange, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        var value = try organization()
        var albums = value.savedSmartAlbums
        switch change {
        case .save(let album, let replacing):
            let index = albums.firstIndex { $0.id == album.id }
            if replacing {
                guard let index else { throw StoreError.invalidRecord }
                albums[index] = album
            } else {
                guard index == nil else { throw StoreError.invalidRecord }
                albums.append(album)
            }
        case .delete(let id):
            albums.removeAll { $0.id == id }
        }
        value.smartAlbums = albums.isEmpty ? nil : albums
        try saveOrganization(value)
        return value
    }

    func organize(ids: Set<String>, edit: GalleryOrganizationEdit, session expected: UUID) throws -> GalleryOrganization {
        try requireSession(expected)
        guard !ids.isEmpty, ids.count <= 500 else { throw StoreError.invalidRecord }
        var value = try organization()
        for id in ids {
            _ = try record(id: id, organization: value)
            var item = value.items[id] ?? .init()
            switch edit {
            case .favorite(let flag): item.favorite = flag
            case .tags(let tags): item.tags = tags
            case .addTags(let tags): item.tags = try GalleryOrganization.tags(adding: tags, to: item.tags)
            case .description(let caption, let notes): item.caption = caption; item.notes = notes
            case .photoEdits(let edits):
                item.photoEdits = try edits?.validated()
                item.recognizedText = nil; item.visualTags = nil
            case .removeVisualTag(let label): item.visualTags?.removeAll { $0.label == label }
            case .addToAlbum(let album):
                guard value.albums.contains(where: { $0.id == album }) else { throw StoreError.invalidRecord }
                item.albumIDs.insert(album)
            case .removeFromAlbum(let album): item.albumIDs.remove(album)
            }
            value.items[id] = item
        }
        try saveOrganization(value)
        return value
    }

    func copyOrganization(from oldID: String, to newID: String, session expected: UUID) throws {
        try requireSession(expected)
        _ = try record(id: oldID)
        _ = try record(id: newID)
        var value = try organization()
        value.items[newID] = value.items[oldID]
        try saveOrganization(value)
    }

    private func organizationKey() throws -> SymmetricKey {
        guard let master else { throw StoreError.locked }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data("organization".utf8),
            info: Data("NoctGallery.organization.v1".utf8), outputByteCount: 32)
    }

    private func saveOrganization(_ value: GalleryOrganization) throws {
        var data = try JSONEncoder().encode(value.validated())
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        guard data.count <= 4_194_304 else { throw StoreError.invalidRecord }
        try seal(data, to: root.appendingPathComponent("organization.sealed"), key: organizationKey(), context: "NoctGallery.organization.v1")
    }

    func reset() throws {
        master = nil
        session = UUID()
        try MediaFileProtection.prepareDirectory(root)
        // Presence is the recovery signal; the marker has no plaintext payload.
        let resetMarker = root.appendingPathComponent("reset.pending")
        try Data().write(to: resetMarker, options: [.atomic, .completeFileProtection])
        try MediaFileProtection.protect(resetMarker)
        for url in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where url.lastPathComponent != "reset.pending" { try manager.removeItem(at: url) }
        try keys.delete()
        for url in [duressNext, duressOld] where manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        try manager.removeItem(at: root)
    }

    private var duressNext: URL { root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + ".duress-next") }
    private var duressOld: URL { root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + ".duress-old") }

    /// The caller persists the plan in Keychain before entering this transaction.
    /// Re-encrypt retained items in bounded memory, then atomically swap directories.
    /// Never cancel a committed action on backgrounding; resume it before any unlock.
    func applyDuress(_ plan: GalleryDuressPlan) throws {
        guard plan.replacementMediaKey.count == 32,
              plan.action != .reset || plan.retainedIDs.isEmpty else { throw StoreError.invalidRecord }
        master = nil
        session = UUID()
        defer { master = nil }
        let markerName = "duress.ready"
        let marker = Data(plan.id.uuidString.utf8)
        let markerKey = SymmetricKey(data: plan.replacementMediaKey)
        let markerAAD = Data("NoctGallery.duress.ready.v1".utf8)
        func isReady(_ directory: URL) -> Bool {
            guard let stored = try? Data(contentsOf: directory.appendingPathComponent(markerName)) else { return false }
            // Resume a transition created by an older build before replacing
            // its plaintext marker with the sealed format below.
            if stored == marker { return true }
            guard let box = try? AES.GCM.SealedBox(combined: stored),
                  let opened = try? AES.GCM.open(box, using: markerKey, authenticating: markerAAD) else { return false }
            return opened == marker
        }
        if manager.fileExists(atPath: duressOld.path) {
            if !manager.fileExists(atPath: root.path), isReady(duressNext) {
                try manager.moveItem(at: duressNext, to: root)
            }
            guard isReady(root) else { throw StoreError.invalidRecord }
        } else if !isReady(root) {
            if manager.fileExists(atPath: duressNext.path) { try manager.removeItem(at: duressNext) }
            try MediaFileProtection.prepareDirectory(root)
            try MediaFileProtection.prepareDirectory(duressNext)
            if !plan.retainedIDs.isEmpty {
                master = SymmetricKey(data: try keys.loadOrCreate(allowCreate: false))
                let deleted = Set(try organization().items.compactMap { $0.value.deletedAt == nil ? nil : $0.key })
                let existing = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .filter { plan.retainedIDs.contains($0.lastPathComponent) && !deleted.contains($0.lastPathComponent) }
                for source in existing { try rekey(id: source.lastPathComponent, to: duressNext, newMaster: plan.replacementMediaKey) }
            }
            let sealedMarker = try AES.GCM.seal(marker, using: markerKey, authenticating: markerAAD).combined!
            let markerURL = duressNext.appendingPathComponent(markerName)
            try sealedMarker.write(to: markerURL, options: [.atomic, .completeFileProtection])
            try MediaFileProtection.protect(markerURL)
            try manager.moveItem(at: root, to: duressOld)
            try manager.moveItem(at: duressNext, to: root)
        }
        // Update the one persistent media key before retiring old ciphertext.
        // If this fails, the Keychain plan and ready marker make retry idempotent.
        try keys.replace(plan.replacementMediaKey)
        if manager.fileExists(atPath: duressOld.path) { try manager.removeItem(at: duressOld) }
        let ready = root.appendingPathComponent(markerName)
        if manager.fileExists(atPath: ready.path) { try manager.removeItem(at: ready) }
    }

    private func rekey(id: String, to directory: URL, newMaster: Data) throws {
        let record = try record(id: id)
        let oldKey = try itemKey(id)
        let newKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: newMaster), salt: Data(id.utf8),
            info: Data("NoctGallery.private-media.v1".utf8), outputByteCount: 32)
        let destination = directory.appendingPathComponent(id)
        try MediaFileProtection.prepareDirectory(destination)
        try seal(JSONEncoder().encode(record), to: destination.appendingPathComponent("record.sealed"), key: newKey, context: id + ":record")
        try seal(thumbnail(id: id), to: destination.appendingPathComponent("thumbnail.sealed"), key: newKey, context: id + ":thumbnail")
        for resource in mediaResources(record) {
            let input = try encryptedInput(id: id, resource: resource)
            defer { try? input.close() }
            let target = destination.appendingPathComponent(resourceFilename(resource))
            try MediaFileProtection.createFile(target)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var remaining = resource.byteCount
            for index in 0..<resource.chunkCount {
                let bytes = min(Self.chunkSize, remaining)
                let encrypted = try input.read(upToCount: bytes + 28) ?? Data()
                guard encrypted.count == bytes + 28 else { throw StoreError.invalidRecord }
                var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: oldKey,
                    authenticating: resourceAAD(id, resource, index))
                defer { plain.resetBytes(in: plain.startIndex..<plain.endIndex) }
                guard plain.count == bytes else { throw StoreError.invalidRecord }
                try output.write(contentsOf: AES.GCM.seal(plain, using: newKey,
                    authenticating: resourceAAD(id, resource, index)).combined!)
                remaining -= bytes
            }
            guard remaining == 0, try input.read(upToCount: 1)?.isEmpty != false else { throw StoreError.invalidRecord }
            try output.synchronize()
        }
    }

    func resumeResetIfNeeded() throws {
        if manager.fileExists(atPath: root.appendingPathComponent("reset.pending").path) { try reset() }
    }

    private func requireSession(_ expected: UUID) throws {
        guard master != nil else { throw StoreError.locked }
        guard expected == session else { throw CancellationError() }
    }

    private func itemDirectory(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else { throw StoreError.invalidRecord }
        return root.appendingPathComponent(id, isDirectory: true)
    }

    private func itemKey(_ id: String) throws -> SymmetricKey {
        _ = try itemDirectory(id)
        guard let master else { throw StoreError.locked }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data(id.utf8),
            info: Data("NoctGallery.private-media.v1".utf8), outputByteCount: 32)
    }

    private func aad(_ id: String, _ index: Int, _ total: Int) -> Data { Data("\(id):media:\(index):\(total)".utf8) }

    private func resourceAAD(_ id: String, _ resource: GalleryStoredResource, _ index: Int) -> Data {
        if resource.id.isEmpty { return aad(id, index, resource.byteCount) }
        return Data("\(id):resource:\(resource.id):\(resource.role.rawValue):\(resource.typeIdentifier):\(index):\(resource.byteCount)".utf8)
    }

    private func resourceFilename(_ resource: GalleryStoredResource) -> String {
        resource.id.isEmpty ? "media.sealed" : resource.id + ".sealed"
    }

    private func mediaResources(_ record: StoredRecord) -> [GalleryStoredResource] {
        record.resources ?? [.init(id: "", role: record.asset.kind == .photo ? .photo : .video,
            fileExtension: record.fileExtension, typeIdentifier: "", byteCount: record.byteCount, chunkCount: record.chunkCount)]
    }

    private func encryptedInput(id: String, resource: GalleryStoredResource) throws -> FileHandle {
        let url = try itemDirectory(id).appendingPathComponent(resourceFilename(resource))
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == resource.byteCount + resource.chunkCount * 28 else { throw StoreError.invalidRecord }
        return try FileHandle(forReadingFrom: url)
    }

    private func record(id: String, includingDeleted: Bool = false, organization checkedOrganization: GalleryOrganization? = nil) throws -> StoredRecord {
        if !includingDeleted {
            let value = try checkedOrganization ?? organization()
            if value.items[id]?.deletedAt != nil { throw StoreError.invalidRecord }
        }
        var data = try open(itemDirectory(id).appendingPathComponent("record.sealed"), key: itemKey(id), context: id + ":record", limit: 65_536)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        let record = try JSONDecoder().decode(StoredRecord.self, from: data)
        guard [1, 2].contains(record.version), record.asset.id == id, record.asset.source == .privateLibrary,
              record.asset.pixelWidth > 0, record.asset.pixelHeight > 0, record.asset.duration.isFinite, record.asset.duration >= 0,
              (1...Self.maximumBytes).contains(record.byteCount),
              record.chunkCount == (record.byteCount + Self.chunkSize - 1) / Self.chunkSize,
              GalleryOriginalFormats.extensions.contains(record.fileExtension) else { throw StoreError.invalidRecord }
        if record.version == 1 {
            guard record.resources == nil, record.asset.originalKind == nil,
                  ["jpg", "heic", "png", "mov", "mp4", "m4v"].contains(record.fileExtension) else { throw StoreError.invalidRecord }
        } else {
            guard let resources = record.resources, (1...3).contains(resources.count),
                  Set(resources.map(\.id)).count == resources.count,
                  resources[0].fileExtension == record.fileExtension, resources[0].byteCount == record.byteCount,
                  resources[0].chunkCount == record.chunkCount,
                  (record.asset.kind == .video) == (resources[0].role == .video),
                  try GalleryOriginalFormats.classify(resources.map { ($0.role, $0.typeIdentifier) }) == record.asset.originalKind else { throw StoreError.invalidRecord }
            var total = 0
            for resource in resources {
                guard UUID(uuidString: resource.id)?.uuidString.lowercased() == resource.id,
                      GalleryOriginalFormats.suffix(for: resource.typeIdentifier) == resource.fileExtension,
                      resource.byteCount > 0, resource.byteCount <= Self.maximumBytes - total,
                      resource.chunkCount == (resource.byteCount + Self.chunkSize - 1) / Self.chunkSize else { throw StoreError.invalidRecord }
                total += resource.byteCount
            }
        }
        return record
    }

    private func seal(_ data: Data, to url: URL, key: SymmetricKey, context: String) throws {
        let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(context.utf8)).combined!
        try sealed.write(to: url, options: [.atomic, .completeFileProtection])
        try MediaFileProtection.protect(url)
    }

    private func open(_ url: URL, key: SymmetricKey, context: String, limit: Int) throws -> Data {
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= limit else { throw StoreError.invalidRecord }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: url)), using: key, authenticating: Data(context.utf8))
    }
}

enum MediaFileProtection {
    static func removeIfPresent(_ url: URL, using manager: FileManager) throws {
        do { try manager.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    static func contentsIfPresent(_ directory: URL, using manager: FileManager) throws -> [URL] {
        do {
            let attributes = try manager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw PrivateMediaStore.StoreError.invalidRecord }
            return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return [] }
    }

    static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw PrivateMediaStore.StoreError.invalidRecord }
        try protect(url, permissions: 0o700)
    }
    static func createFile(_ url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil,
                attributes: [.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete]) else { throw PrivateMediaStore.StoreError.invalidRecord }
        try protect(url)
    }
    static func protect(_ url: URL, permissions: Int = 0o600) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions, .protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

/// A protected, backup-excluded scratch directory for capture, conversion and
/// playback. Callers own exact leases; launch and lock invalidate old leases.
actor MediaWorkStore {
    private let root: URL
    private let manager: FileManager
    private var session = UUID()
    private var sessionPrefix: String { session.uuidString.lowercased() + "-" }
    private var releasedFiles: Set<String> = []

    init(root: URL? = nil, fileManager: FileManager = .default) {
        self.manager = fileManager
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("NoctGalleryMediaWork", isDirectory: true)
    }
    func currentSession() -> UUID { session }
    func byteCount() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: root.path) else { return 0 }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey]).reduce(0) {
            $0 + Int64(try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
    }
    func allocate(extension suffix: String, session expected: UUID) throws -> URL {
        guard session == expected else { throw CancellationError() }
        guard GalleryOriginalFormats.extensions.contains(suffix) else { throw PrivateMediaStore.StoreError.invalidRecord }
        try MediaFileProtection.prepareDirectory(root)
        return root.appendingPathComponent(sessionPrefix + UUID().uuidString.lowercased() + "." + suffix)
    }
    func write(_ data: Data, extension suffix: String, session expected: UUID) throws -> URL {
        let url = try allocate(extension: suffix, session: expected)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            try MediaFileProtection.protect(url)
            return url
        } catch { try? remove(url); throw error }
    }
    func remove(_ url: URL) throws {
        guard url.standardizedFileURL.deletingLastPathComponent() == root.standardizedFileURL else { throw PrivateMediaStore.StoreError.invalidRecord }
        let name = url.lastPathComponent
        do {
            try MediaFileProtection.removeIfPresent(url, using: manager)
            releasedFiles.remove(name)
        } catch {
            if name.hasPrefix(sessionPrefix) { releasedFiles.insert(name) }
            throw error
        }
    }
    func reset() throws {
        session = UUID()
        releasedFiles.removeAll()
        try MediaFileProtection.removeIfPresent(root, using: manager)
    }

    /// Only released files and previous sessions are safe to remove while another player is open.
    func removeAbandoned() throws {
        var firstFailure: Error?
        for url in try MediaFileProtection.contentsIfPresent(root, using: manager)
        where !url.lastPathComponent.hasPrefix(sessionPrefix) || releasedFiles.contains(url.lastPathComponent) {
            do { try remove(url) }
            catch { firstFailure = firstFailure ?? error }
        }
        if let firstFailure { throw firstFailure }
    }
}
