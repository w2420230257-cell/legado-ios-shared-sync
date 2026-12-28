import Foundation
import CryptoKit

/// Original TXT/EPUB bytes are stored separately from sync metadata, under a
/// content address. No device filesystem path is placed in the cloud manifest.
struct SharedLocalBook: Codable, Sendable {
    var sha256: String
    var extensionName: String
    var size: Int64
    var book: Book
    var filename: String { sha256 + "." + extensionName + ".lgblob" }
    func validate() throws {
        guard sha256.count == 64, sha256.allSatisfy({ "0123456789abcdef".contains($0) }),
              ["txt", "epub"].contains(extensionName), size > 0, size <= 512 * 1024 * 1024,
              book.bookUrl == "shared-local:" + sha256, book.origin == "local", !book.name.isEmpty else {
            throw LibraryBackupError.invalid("invalid local-book attachment")
        }
    }
    static func digest(_ url: URL) throws -> (String, Int64) {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size > 0, size <= 512 * 1024 * 1024 else { throw LibraryBackupError.invalid("invalid local-book file") }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var digest = SHA256(); var bytes: Int64 = 0
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(data.count)
            guard bytes <= 512 * 1024 * 1024 else { throw LibraryBackupError.tooLarge }
            digest.update(data: data)
        }
        guard bytes == Int64(size) else { throw LibraryBackupError.changed }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), bytes)
    }
    func verify(_ file: URL) throws {
        let (actual, bytes) = try Self.digest(file)
        guard actual == sha256, bytes == size else { throw LibraryBackupError.invalid("local-book attachment checksum differs") }
    }

    static func key(_ book: Book) -> String { "local:" + book.name + "\u{0}" + book.author }
    static func collect(_ snapshot: LibrarySnapshot, support: URL) throws -> [String: (SharedLocalBook, URL)] {
        var values: [String: (SharedLocalBook, URL)] = [:]
        for original in snapshot.books where original.origin == "local" {
            let ext = URL(string: original.bookUrl)?.pathExtension.lowercased() ?? ""
            guard ["txt", "epub"].contains(ext) else { continue }
            guard let file = LocalBookService.resolveLocalFileURL(for: original.bookUrl, supportDirectory: support) else {
                throw LibraryBackupError.invalid("local book file is unavailable")
            }
            let (hash, size) = try digest(file)
            var book = original
            book.bookUrl = "shared-local:" + hash
            book.tocUrl = ""; book.readConfig = nil; book.customCoverUrl = nil; book.remark = nil
            if let cover = book.coverUrl, cover.hasPrefix("file:") { book.coverUrl = nil }
            book.lastCheckTime = 0; book.lastCheckCount = 0; book.syncTime = 0
            let value = SharedLocalBook(sha256: hash, extensionName: ext, size: size, book: book)
            try value.validate()
            values[key(book)] = (value, file)
        }
        return values
    }
}
