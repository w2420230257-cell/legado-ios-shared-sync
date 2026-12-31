import Foundation
import Testing
@testable import LegadoCore

struct SharedLibrarySyncTests {
    private let a = "11111111-1111-1111-1111-111111111111"
    private let b = "22222222-2222-2222-2222-222222222222"

    @Test func firstJoinAndDeletion() throws {
        let local = ["source:a": #"{"enabled":true,"bookSourceUrl":"a"}"#]
        var first = try SharedLibrarySync.plan(local: local, state: .init(actor: a), remote: []).state
        first.baseline = local
        let second = try SharedLibrarySync.plan(local: [:], state: .init(actor: b), remote: [first.manifest])
        #expect(second.incoming["source:a"]?.value == local["source:a"])
        #expect(second.state.manifest.records.isEmpty)
        var joined = second.state
        joined.baseline = local
        let deleted = try SharedLibrarySync.plan(local: [:], state: joined, remote: [first.manifest])
        #expect(deleted.state.manifest.records["source:a"]?.deleted == true)
        let returned = try SharedLibrarySync.plan(local: local, state: first, remote: [deleted.state.manifest])
        #expect(returned.incoming["source:a"]?.deleted == true)
    }

    @Test func localChangesPreserveForeignFields() throws {
        let key = "source:test"
        let initial = [key: #"{"enabled":true,"foreign":"keep"}"#]
        var remote = try SharedLibrarySync.plan(local: initial, state: .init(actor: a), remote: []).state
        remote.baseline = initial
        var joined = try SharedLibrarySync.plan(local: [:], state: .init(actor: b), remote: [remote.manifest]).state
        joined.baseline = [key: #"{"enabled":true}"#]
        let edit = try SharedLibrarySync.plan(local: [key: #"{"enabled":false}"#], state: joined, remote: [remote.manifest])
        let payload = try #require(edit.state.manifest.records[key]?.value)
        let obj = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        #expect(obj["enabled"] as? Bool == false)
        #expect(obj["foreign"] as? String == "keep")
    }

    @Test func newDeviceDoesNotResurrectDeletedCloudItem() throws {
        let key = "source:deleted"
        let original = [key: #"{"enabled":true}"#]
        var source = try SharedLibrarySync.plan(local: original, state: .init(actor: a), remote: []).state
        source.baseline = original
        let deleted = try SharedLibrarySync.plan(local: [:], state: source, remote: []).state
        let joined = try SharedLibrarySync.plan(local: original, state: .init(actor: b), remote: [deleted.manifest])
        #expect(joined.incoming[key]?.deleted == true)
        #expect(joined.state.manifest.records.isEmpty)
    }

    @Test func projectionExcludesLocalPathsAndReaderSettings() throws {
        var snap = LibrarySnapshot()
        var book = Book(bookUrl: "https://example.invalid/book", name: "Test", origin: "https://example.invalid")
        book.readConfig = BookReadConfig(); book.readConfig?.pageAnim = 2
        snap.books = [book, Book(bookUrl: "file:///private/local.txt", name: "Local")]
        let values = try SharedLibraryProjection.values(snap)
        #expect(values.count == 1)
        let payload = try #require(values[SharedLibraryProjection.bookKey(book)])
        #expect(!payload.contains("pageAnim"))
        #expect(!payload.contains("private/local.txt"))
    }

    @Test func concurrentEditsApplyMergedResultLocally() throws {
        let key = "book:test"
        let initial = [key: #"{"group":4611686018427387904,"enabled":true,"position":10}"#]
        var first = try SharedLibrarySync.plan(local: initial, state: .init(actor: a), remote: []).state
        first.baseline = initial
        var second = try SharedLibrarySync.plan(local: [:], state: .init(actor: b), remote: [first.manifest]).state
        second.baseline = initial
        let remote = try SharedLibrarySync.plan(local: [key: #"{"group":4611686018427387904,"enabled":false,"position":10}"#], state: first, remote: []).state
        let merged = try SharedLibrarySync.plan(local: [key: #"{"group":4611686018427387904,"enabled":true,"position":20}"#], state: second, remote: [remote.manifest])
        let payload = try #require(merged.incoming[key]?.value)
        let result = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        #expect(result["enabled"] as? Bool == false)
        #expect(result["position"] as? Int == 20)
        #expect((result["group"] as? NSNumber)?.int64Value == 4611686018427387904)
    }
    @Test func trafficRegressionExistingLargeShelfOnlyUploadsProgressShard() throws {
        let key = "book:test"
        var initial = Dictionary(uniqueKeysWithValues: (0..<1692).map { ("source:s\($0)", "{\"rule\":\"" + String(repeating: "x", count: 7200) + "\"}") })
        initial[key] = #"{"origin":"a","bookUrl":"a/book","tocUrl":"a/toc","durChapterIndex":10}"#
        var first = try SharedLibrarySync.plan(local: initial, state: .init(actor: a), remote: []).state
        first.baseline = initial
        let legacy = [a + ".lgsync": first.manifest]
        #expect(SharedLibrarySync.pendingShards(manifest: first.manifest, remote: legacy).isEmpty)
        var changed = initial
        changed[key] = #"{"origin":"a","bookUrl":"a/book","tocUrl":"a/toc","durChapterIndex":11}"#
        let next = try SharedLibrarySync.plan(local: changed, state: first, remote: Array(legacy.values)).state
        let pending = SharedLibrarySync.pendingShards(manifest: next.manifest, remote: legacy)
        #expect(pending.count == 1)
        let shard = try #require(pending.values.first)
        #expect(Set(shard.records.keys) == Set([key]))
        #expect(try JSONEncoder().encode(shard).count < 4096)
        try SharedLibrarySync.validateFile(try #require(pending.keys.first), manifest: shard)
        let cloud = legacy.merging(pending) { _, new in new }
        #expect(SharedLibrarySync.pendingShards(manifest: next.manifest, remote: cloud).isEmpty)
        let received = try SharedLibrarySync.plan(local: [:], state: .init(actor: b), remote: Array(cloud.values))
        #expect(received.incoming.count == 1693)
        #expect(received.incoming[key]?.value?.contains("11") == true)
    }

    @Test func shardDeletionSurvivesLegacyMigrationAndRetry() throws {
        let key = "source:gone"
        let data = [key: #"{"bookSourceUrl":"gone"}"#]
        var first = try SharedLibrarySync.plan(local: data, state: .init(actor: a), remote: []).state
        first.baseline = data
        let legacy = [a + ".lgsync": first.manifest]
        let next = try SharedLibrarySync.plan(local: [:], state: first, remote: Array(legacy.values)).state
        let pending = SharedLibrarySync.pendingShards(manifest: next.manifest, remote: legacy)
        #expect(pending.values.first?.records[key]?.deleted == true)
        let cloud = legacy.merging(pending) { _, new in new }
        #expect(SharedLibrarySync.pendingShards(manifest: next.manifest, remote: cloud).isEmpty)
        let received = try SharedLibrarySync.plan(local: data, state: .init(actor: b), remote: Array(cloud.values))
        #expect(received.incoming[key]?.deleted == true)
        #expect(SharedLibrarySync.shardName(actor: a, key: key) == a + "-source-1.lgsync2")
    }
}
