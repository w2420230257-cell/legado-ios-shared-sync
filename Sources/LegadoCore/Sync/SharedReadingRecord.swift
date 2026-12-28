import Foundation

/// The Android store keys time by device/title/author; iOS keys by device/title.
/// Imported Android authors receive a reversible synthetic device ID so distinct
/// authors cannot collide or double-count on the iOS store.
struct SharedReadingRecord: Codable {
    var platform: String
    var deviceId: String
    var bookName: String
    var author: String
    var readTime: Int64
    var lastRead: Int64
    var dailyReadTimes: [String: Int64]?
    var chapterEvents: [ReadChapterEvent]?
    private static let prefix = "shared-android:"

    var key: String { "record:" + platform + "\u{0}" + deviceId + "\u{0}" + bookName + "\u{0}" + author }

    init(_ record: ReadRecord) throws {
        platform = "ios"; deviceId = record.deviceId; author = ""
        if record.deviceId.hasPrefix(Self.prefix),
           let data = Data(base64Encoded: String(record.deviceId.dropFirst(Self.prefix.count))),
           let parts = try? JSONDecoder().decode([String].self, from: data), parts.count == 2 {
            platform = "android"; deviceId = parts[0]; author = parts[1]
        }
        bookName = record.bookName; readTime = record.readTime; lastRead = record.lastRead
        dailyReadTimes = record.dailyReadTimes; chapterEvents = record.chapterEvents
    }

    func native() throws -> ReadRecord {
        guard ["ios", "android"].contains(platform), !deviceId.isEmpty, !bookName.isEmpty,
              readTime >= 0, platform != "ios" || author.isEmpty else { throw LibraryBackupError.invalid("invalid reading record") }
        let id = platform == "android"
            ? Self.prefix + (try LibrarySnapshot.encode([deviceId, author])).base64EncodedString()
            : deviceId
        return .init(deviceId: id, bookName: bookName, readTime: readTime, lastRead: lastRead,
                     dailyReadTimes: dailyReadTimes ?? [:], chapterEvents: chapterEvents ?? [])
    }
}
