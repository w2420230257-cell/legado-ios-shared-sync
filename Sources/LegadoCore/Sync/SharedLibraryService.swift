import Foundation
import CryptoKit

/// The portable adapter excludes device-specific reader settings. Local files
/// and reading statistics have separate adapters instead of device path copies.
enum SharedLibraryProjection {
    static let separator = "\u{0}"
    static func bookKey(_ book: Book) -> String { "book:" + book.name + separator + book.author }
    static func memoKey(_ book: Book) -> String { "memo:" + book.name + separator + book.author }
    struct Memo: Codable { let content: String }
    static func online(_ book: Book) -> Bool {
        book.origin != "local" && book.origin != "loc_book" && !book.bookUrl.hasPrefix("file:") && !book.bookUrl.hasPrefix("content:")
    }

    static func values(_ snapshot: LibrarySnapshot, localBooks: [String: (SharedLocalBook, URL)] = [:]) throws -> [String: String] {
        var result: [String: String] = [:]
        func add<T: Encodable>(_ key: String, _ value: T) throws {
            guard result[key] == nil else { throw LibraryBackupError.invalid("duplicate sync identity") }
            result[key] = String(decoding: try LibrarySnapshot.encode(value), as: UTF8.self)
        }
        for var book in snapshot.books where online(book) {
            book.readConfig = nil
            book.remark = nil
            book.lastCheckTime = 0; book.lastCheckCount = 0; book.syncTime = 0
            try add(bookKey(book), book)
        }
        for var source in snapshot.sources {
            source.respondTime = 180_000
            try add("source:" + source.id, source)
        }
        for group in snapshot.groups where group.id > 0 { try add("group:" + String(group.id), group) }
        for bookmark in snapshot.bookmarks { try add("bookmark:" + String(bookmark.id), bookmark) }
        for var rule in snapshot.replaceRules {
            rule.sortOrder = min(Int(Int32.max), max(Int(Int32.min), rule.sortOrder))
            try add("replace:" + String(rule.id), rule)
        }
        for source in snapshot.rssSources { try add("rss:" + source.id, source) }
        for star in snapshot.rssStars { try add("star:" + star.id, star) }
        for sub in snapshot.subscriptions { try add("subscription:" + String(sub.id), sub) }
        for record in snapshot.records {
            let portable = try SharedReadingRecord(record)
            try add(portable.key, portable)
        }
        for (key, entry) in localBooks { try add(key, entry.0) }
        for book in snapshot.books where online(book) || localBooks[SharedLocalBook.key(book)] != nil {
            if let remark = book.remark, !remark.isEmpty { try add(memoKey(book), Memo(content: remark)) }
        }
        return result
    }

    static func apply(_ incoming: [String: SharedLibraryRecord], to original: LibrarySnapshot) throws -> LibrarySnapshot {
        var result = original
        func applyItems<T: Codable>(_ category: String, _ items: inout [T], key: (T) -> String) throws {
            for (identity, change) in incoming.sorted(by: { $0.key < $1.key }) where identity.hasPrefix(category + ":") {
                let oldIndex = items.firstIndex { key($0) == identity }
                if change.deleted {
                    if let oldIndex { items.remove(at: oldIndex) }
                } else if let payload = change.value {
                    let item = try JSONDecoder().decode(T.self, from: Data(payload.utf8))
                    guard key(item) == identity else { throw LibraryBackupError.invalid("sync identity mismatch") }
                    if let oldIndex { items[oldIndex] = item } else { items.append(item) }
                }
            }
        }
        // Handle books separately so platform-specific readConfig and newer
        // progress are not overwritten by a metadata edit from the other device.
        for (identity, change) in incoming where identity.hasPrefix("book:") {
            let oldIndex = result.books.firstIndex { bookKey($0) == identity }
            if let oldIndex, !online(result.books[oldIndex]) {
                throw LibraryBackupError.invalid("local/online book identity conflict")
            }
            if change.deleted {
                if let oldIndex {
                    result.chapters.removeValue(forKey: result.books[oldIndex].id)
                    result.books.remove(at: oldIndex)
                }
            } else if let payload = change.value {
                var book = try JSONDecoder().decode(Book.self, from: Data(payload.utf8))
                guard online(book), bookKey(book) == identity else { throw LibraryBackupError.invalid("invalid online book") }
                if let oldIndex {
                    let old = result.books[oldIndex]
                    book.readConfig = old.readConfig
                    book.remark = old.remark
                    if old.id == book.id && old.origin == book.origin && old.tocUrl == book.tocUrl {
                        if old.durChapterTime > book.durChapterTime { book.copyProgress(from: old) }
                        book.lastCheckTime = old.lastCheckTime; book.lastCheckCount = old.lastCheckCount
                        book.syncTime = old.syncTime
                    } else { result.chapters.removeValue(forKey: old.id) }
                    result.books[oldIndex] = book
                } else { result.books.append(book) }
            }
        }
        try applyItems("source", &result.sources) { "source:" + $0.id }
        try applyItems("group", &result.groups) { "group:" + String($0.id) }
        try applyItems("bookmark", &result.bookmarks) { "bookmark:" + String($0.id) }
        try applyItems("replace", &result.replaceRules) { "replace:" + String($0.id) }
        try applyItems("rss", &result.rssSources) { "rss:" + $0.id }
        try applyItems("star", &result.rssStars) { "star:" + $0.id }
        try applyItems("subscription", &result.subscriptions) { "subscription:" + String($0.id) }
        for (identity, change) in incoming where identity.hasPrefix("record:") {
            let index = result.records.firstIndex { (try? SharedReadingRecord($0).key) == identity }
            if change.deleted { if let index { result.records.remove(at: index) } }
            else if let payload = change.value {
                let portable = try JSONDecoder().decode(SharedReadingRecord.self, from: Data(payload.utf8))
                guard portable.key == identity else { throw LibraryBackupError.invalid("reading-record identity mismatch") }
                let record = try portable.native()
                if let index { result.records[index] = record } else { result.records.append(record) }
            }
        }
        return try result.validated()
    }

    static func applyMemos(_ incoming: [String: SharedLibraryRecord], to snapshot: inout LibrarySnapshot) throws {
        for (key, change) in incoming where key.hasPrefix("memo:") {
            guard let index = snapshot.books.firstIndex(where: { memoKey($0) == key }) else { continue }
            if change.deleted { snapshot.books[index].remark = nil }
            else if let payload = change.value {
                snapshot.books[index].remark = try JSONDecoder().decode(Memo.self, from: Data(payload.utf8)).content
            }
        }
    }
}

public actor SharedLibraryService {
    public static let shared = SharedLibraryService()
    private let client = WebDAVClient()
    private var running = false
    private var manifestCache: [String: SharedLibraryCacheEntry] = [:]
    private var cachedAccount: String?
    private static let directory = "LegadoSharedSyncV1"
    private static let maxManifestSize = 64 * 1024 * 1024

    private func receiveLocalBooks(_ changes: [String: SharedLibraryRecord], target: LibrarySnapshot,
        currentFiles: [String: (SharedLocalBook, URL)], credentials: WebDAVCredentials,
        temporary: URL, support: URL) async throws -> LibrarySnapshot {
        var result = target
        let folder = support.appendingPathComponent("LocalBooks", isDirectory: true)
        for (key, change) in changes where key.hasPrefix("local:") {
            let oldIndex = result.books.firstIndex { SharedLocalBook.key($0) == key }
            if let oldIndex, result.books[oldIndex].origin != "local" { throw LibraryBackupError.invalid("local/online book identity conflict") }
            if change.deleted {
                if let oldIndex {
                    result.chapters.removeValue(forKey: result.books[oldIndex].id)
                    result.books.remove(at: oldIndex)
                }
                continue // Keep the original book file, even when removing it from the shared shelf.
            }
            guard let payload = change.value else { throw LibraryBackupError.invalid("local-book metadata missing") }
            let value = try JSONDecoder().decode(SharedLocalBook.self, from: Data(payload.utf8))
            try value.validate()
            guard SharedLocalBook.key(value.book) == key else { throw LibraryBackupError.invalid("local-book identity mismatch") }
            if let oldIndex, let existing = currentFiles[key] {
                guard existing.0.sha256 == value.sha256 else { throw LibraryBackupError.invalid("same title, different local file; resolve before sync") }
                let old = result.books[oldIndex]
                var book = value.book
                book.bookUrl = old.bookUrl; book.tocUrl = old.tocUrl; book.readConfig = old.readConfig
                book.remark = old.remark
                book.originName = old.originName; book.charset = old.charset; book.customCoverUrl = old.customCoverUrl; book.coverUrl = old.coverUrl
                if old.durChapterTime > book.durChapterTime { book.copyProgress(from: old) }
                result.books[oldIndex] = book
                continue
            }
            guard oldIndex == nil else { throw LibraryBackupError.invalid("existing local book has no verified file") }
            let download = temporary.appendingPathComponent(value.filename)
            if !FileManager.default.fileExists(atPath: download.path) {
                _ = try await client.download(remoteFileName: value.filename, credentials: credentials, to: download)
            }
            try value.verify(download)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // A new unique path avoids replacing another imported book or an edited copy.
            let destination = folder.appendingPathComponent(UUID().uuidString + "." + value.extensionName)
            try FileManager.default.copyItem(at: download, to: destination)
            do {
                let report = try LocalBookService.live().openFile(at: destination)
                var book = value.book
                book.bookUrl = report.book.bookUrl; book.tocUrl = report.book.tocUrl
                book.charset = report.book.charset; book.totalChapterNum = report.chapters.count
                book.durChapterIndex = min(book.durChapterIndex, max(0, report.chapters.count - 1))
                if let title = book.durChapterTitle, let matched = report.chapters.firstIndex(where: { $0.title == title }) { book.durChapterIndex = matched }
                result.books.append(book)
                result.chapters[book.id] = report.chapters
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
        return try result.validated()
    }

    public func synchronize(credentials input: WebDAVCredentials) async throws -> Int {
        guard !running else { return 0 }
        running = true
        defer { running = false }
        var credentials = input
        credentials.remoteDirectory = Self.directory
        guard credentials.isConfigured else { throw WebDAVError.unauthorized }
        let support = LegadoDatabase.defaultURL().deletingLastPathComponent()
        let fingerprint = SHA256.hash(data: Data((credentials.serverURL + "\u{0}" + credentials.username).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let cacheURL = support.appendingPathComponent("shared-sync-cache-\(fingerprint).json")
        if cachedAccount != fingerprint {
            manifestCache = (try? JSONDecoder().decode([String: SharedLibraryCacheEntry].self, from: Data(contentsOf: cacheURL))) ?? [:]
            cachedAccount = fingerprint
        }
        let stateURL = support.appendingPathComponent("shared-sync-\(fingerprint).json")
        let state: SharedLibraryState
        if FileManager.default.fileExists(atPath: stateURL.path) {
            state = try JSONDecoder().decode(SharedLibraryState.self, from: Data(contentsOf: stateURL))
        } else { state = SharedLibraryState() }
        try await client.ensureDirectory(credentials: credentials)
        let legacyFiles = try await client.listBackups(credentials: credentials, fileExtension: "lgsync")
        let shardFiles = try await client.listBackups(credentials: credentials, fileExtension: "lgsync2")
        let files = legacyFiles + shardFiles
        guard files.count <= 4096 else { throw LibraryBackupError.tooLarge }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var manifests: [String: SharedLibraryManifest] = [:]
        var nextCache: [String: SharedLibraryCacheEntry] = [:]
        for file in files {
            guard let uuid = UUID(uuidString: String(file.fileName.prefix(36))),
                  file.fileName.hasPrefix(uuid.uuidString.lowercased()),
                  file.fileName.range(of: "^[a-z0-9-]+\\.lgsync2?$", options: .regularExpression) != nil,
                  file.sizeBytes <= Self.maxManifestSize else {
                throw LibraryBackupError.invalid("invalid shared sync filename")
            }
            let strong = file.etag.flatMap { $0.isEmpty || $0.hasPrefix("W/") ? nil : $0 }
            let now = Date()
            let etag: String? = strong.map { "etag:\($0):\(file.sizeBytes):\(file.lastModified?.timeIntervalSince1970 ?? 0)" }
                ?? (file.fileName.hasSuffix(".lgsync") && file.sizeBytes > 0 ? file.lastModified.map { "legacy:\($0.timeIntervalSince1970):\(file.sizeBytes)" } : nil)
            if let etag, let cached = manifestCache[file.fileName], cached.etag == etag,
               (strong != nil || (0...86400).contains(now.timeIntervalSince(cached.verifiedAt))),
               (try? SharedLibrarySync.validateFile(file.fileName, manifest: cached.manifest)) != nil {
                manifests[file.fileName] = cached.manifest; nextCache[file.fileName] = cached; continue
            }
            let destination = temporary.appendingPathComponent(file.fileName)
            _ = try await client.download(remoteFileName: file.fileName, credentials: credentials, to: destination)
            let data = try Data(contentsOf: destination, options: .mappedIfSafe)
            guard data.count <= Self.maxManifestSize else { throw LibraryBackupError.tooLarge }
            let manifest = try JSONDecoder().decode(SharedLibraryManifest.self, from: data)
            try SharedLibrarySync.validateFile(file.fileName, manifest: manifest)
            guard manifest.actor == uuid.uuidString.lowercased() else { throw LibraryBackupError.invalid("manifest owner mismatch") }
            manifests[file.fileName] = manifest
            if let etag { nextCache[file.fileName] = .init(etag: etag, manifest: manifest, verifiedAt: now) }
        }
        guard Set(manifests.values.map(\.actor)).count <= 30 else { throw LibraryBackupError.tooLarge }
        if nextCache != manifestCache {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            #if os(iOS)
            try LibrarySnapshot.encode(nextCache).write(to: cacheURL, options: [.atomic, .completeFileProtection])
            #else
            try LibrarySnapshot.encode(nextCache).write(to: cacheURL, options: .atomic)
            #endif
            var excludedURL = cacheURL
            var exclude = URLResourceValues(); exclude.isExcludedFromBackup = true
            try? excludedURL.setResourceValues(exclude)
        }
        manifestCache = nextCache
        let service = try LibraryBackupService.live()
        let snapshot = try await service.snapshot()
        let localFiles = try SharedLocalBook.collect(snapshot, support: support)
        let values = try SharedLibraryProjection.values(snapshot, localBooks: localFiles)
        var plan = try SharedLibrarySync.plan(local: values, state: state, remote: Array(manifests.values))
        var target = snapshot
        if !plan.incoming.isEmpty {
            if !state.initialized {
                for group in snapshot.groups where group.id > 0 {
                    if let change = plan.incoming["group:" + String(group.id)], let payload = change.value,
                       try JSONDecoder().decode(BookGroup.self, from: Data(payload.utf8)).groupName != group.groupName {
                        throw LibraryBackupError.invalid("Group ID conflict; resolve duplicate groups before first sync")
                    }
                }
            }
            target = try SharedLibraryProjection.apply(plan.incoming, to: snapshot)
            target = try await receiveLocalBooks(plan.incoming, target: target, currentFiles: localFiles,
                credentials: credentials, temporary: temporary, support: support)
            try SharedLibraryProjection.applyMemos(plan.incoming, to: &target)
            try await service.apply(target, expected: snapshot)
        }
        let targetFiles = try SharedLocalBook.collect(target, support: support)
        plan.state.baseline = try SharedLibraryProjection.values(target, localBooks: targetFiles)
        // Save the local baseline and outbound edits before network upload so an
        // interrupted upload can be retried without inventing duplicate edits.
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        #if os(iOS)
        try LibrarySnapshot.encode(plan.state).write(to: stateURL, options: [.atomic, .completeFileProtection])
        #else
        try LibrarySnapshot.encode(plan.state).write(to: stateURL, options: .atomic)
        #endif
        var excludedStateURL = stateURL
        var resourceValues = URLResourceValues(); resourceValues.isExcludedFromBackup = true
        try? excludedStateURL.setResourceValues(resourceValues)
        let manifest = plan.state.manifest
        let pending = SharedLibrarySync.pendingShards(manifest: manifest, remote: manifests)
        if !pending.isEmpty {
            let existingFiles = Set(try await client.listBackups(credentials: credentials, fileExtension: "lgblob").map(\.fileName))
            for (key, change) in pending.values.flatMap({ $0.records }) where key.hasPrefix("local:") && !change.deleted {
                guard let payload = change.value else { throw LibraryBackupError.invalid("missing local attachment") }
                let value = try JSONDecoder().decode(SharedLocalBook.self, from: Data(payload.utf8))
                try value.validate()
                if existingFiles.contains(value.filename) { continue }
                guard let file = targetFiles[key]?.1 ?? localFiles[key]?.1 else { throw LibraryBackupError.invalid("missing local attachment") }
                let staging = temporary.appendingPathComponent("upload-" + value.filename)
                if !FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.copyItem(at: file, to: staging) }
                try value.verify(staging)
                try await client.upload(fileURL: staging, remoteFileName: value.filename, credentials: credentials)
            }
            for (name, shard) in pending.sorted(by: { $0.key < $1.key }) {
                try SharedLibrarySync.validateFile(name, manifest: shard)
                let data = try LibrarySnapshot.encode(shard)
                guard data.count <= Self.maxManifestSize else { throw LibraryBackupError.tooLarge }
                let path = temporary.appendingPathComponent(name)
                try data.write(to: path, options: .atomic)
                try await client.upload(fileURL: path, remoteFileName: name, credentials: credentials)
            }
        }
        return plan.incoming.count
    }
}
