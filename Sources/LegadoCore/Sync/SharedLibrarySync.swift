import Foundation

/// Wire format shared with the Android client. Each installation writes only its
/// own manifest; concurrent devices never overwrite one another's WebDAV file.
/// Payloads are JSON strings so 64-bit identifiers are preserved across platforms.
public struct SharedLibraryRecord: Codable, Equatable, Sendable {
    public let clock: Int64
    public let actor: String
    public let deleted: Bool
    public let value: String?

    var stamp: String { "\(clock):\(actor)" }
    func newer(than other: Self) -> Bool {
        clock != other.clock ? clock > other.clock : actor > other.actor
    }
}

public struct SharedLibraryManifest: Codable, Equatable, Sendable {
    public var schema = 1
    public var actor: String
    public var records: [String: SharedLibraryRecord] = [:]
    public init(actor: String) { self.actor = actor }

    public func validate() throws {
        guard schema == 1, UUID(uuidString: actor) != nil,
              actor == actor.lowercased(), records.count <= 100_000 else {
            throw LibraryBackupError.invalid("invalid shared sync manifest")
        }
        for (key, record) in records {
            guard !key.isEmpty, key.utf8.count <= 16_384,
                  record.actor == actor, record.clock > 0, record.clock < Int64.max - 100_000,
                  record.deleted == (record.value == nil),
                  (record.value?.utf8.count ?? 0) <= 4 * 1024 * 1024 else {
                throw LibraryBackupError.invalid("invalid shared sync record")
            }
        }
    }
}

public struct SharedLibraryState: Codable, Equatable, Sendable {
    public var manifest: SharedLibraryManifest
    public var initialized = false
    public var baseline: [String: String] = [:]
    public var seen: [String: String] = [:]
    public init(actor: String = UUID().uuidString.lowercased()) {
        manifest = SharedLibraryManifest(actor: actor)
    }
}

struct SharedLibraryCacheEntry: Codable, Equatable, Sendable {
    let etag: String
    let manifest: SharedLibraryManifest
    let verifiedAt: Date
}

public struct SharedLibraryPlan: Sendable {
    public var state: SharedLibraryState
    public let incoming: [String: SharedLibraryRecord]
}

public enum SharedLibrarySync {
    private static let shardCategories: Set<String> = ["book", "source", "group", "bookmark", "replace", "rss", "star", "subscription", "record", "local", "memo"]

    // V1 manifests stay readable but are not rewritten. V2 buckets contain
    // only records changed since V1, with deterministic cross-platform names.
    static func shardName(actor: String, key: String) -> String {
        let prefix = String(key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let category = shardCategories.contains(prefix) ? prefix : "other"
        var hash: UInt32 = 0x811c9dc5
        for byte in key.utf8 { hash = (hash ^ UInt32(byte)) &* 0x01000193 }
        return "\(actor)-\(category)-\(String(hash & 15, radix: 16)).lgsync2"
    }

    static func validateFile(_ name: String, manifest: SharedLibraryManifest) throws {
        try manifest.validate()
        let valid = name.hasSuffix(".lgsync") ? name == manifest.actor + ".lgsync" :
            !manifest.records.isEmpty && manifest.records.keys.allSatisfy { shardName(actor: manifest.actor, key: $0) == name }
        guard valid else { throw LibraryBackupError.invalid("invalid shared sync shard") }
    }

    static func pendingShards(manifest: SharedLibraryManifest, remote: [String: SharedLibraryManifest]) -> [String: SharedLibraryManifest] {
        var published: [String: SharedLibraryRecord] = [:]
        for m in remote.values where m.actor == manifest.actor {
            for (key, record) in m.records where published[key].map({ record.newer(than: $0) }) ?? true {
                published[key] = record
            }
        }
        var result: [String: SharedLibraryManifest] = [:]
        for (key, record) in manifest.records {
            if let previous = published[key], !record.newer(than: previous) { continue }
            let name = shardName(actor: manifest.actor, key: key)
            var shard = result[name] ?? remote[name] ?? SharedLibraryManifest(actor: manifest.actor)
            shard.records[key] = record
            result[name] = shard
        }
        return result
    }

    private static let sourceIdentity: Set<String> = ["origin", "bookUrl", "tocUrl"]
    private static let sourceBound = sourceIdentity.union(["originName", "type", "variable", "charset", "latestChapterTitle", "latestChapterTime", "totalChapterNum", "durChapterIndex", "durChapterPos", "durChapterTitle", "durChapterTime", "originOrder"])
    /// Keep fields that only the other platform understands, while applying the
    /// fields actually edited here. The JSON numbers are kept as Foundation
    /// integers, not converted to floating-point timestamps/group IDs.
    private static func overlay(_ key: String, _ value: String, before: String?, onto remote: String?) throws -> String {
        guard let before, let remote,
              let old = try JSONSerialization.jsonObject(with: Data(before.utf8)) as? [String: Any],
              let local = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
              var result = try JSONSerialization.jsonObject(with: Data(remote.utf8)) as? [String: Any] else { return value }
        let isBook = key.hasPrefix("book:")
        let localChangedSource = isBook && sourceIdentity.contains { (old[$0] as? NSObject) != (local[$0] as? NSObject) }
        let remoteChangedSource = isBook && sourceIdentity.contains { (old[$0] as? NSObject) != (result[$0] as? NSObject) }
        for field in Set(old.keys).union(local.keys) {
            if isBook && sourceBound.contains(field) && (localChangedSource || remoteChangedSource) {
                if localChangedSource { result[field] = local[field] }
                continue
            }
            let previous = old[field] as? NSObject
            let current = local[field] as? NSObject
            if previous == current { continue }
            result[field] = local[field]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
    }
    /// First contact merges disjoint items, never treats an empty new device as a
    /// deletion, and gives an existing cloud item priority over imported duplicates.
    /// Thereafter only changes relative to the last successfully applied projection
    /// become edits (including tombstones). Lamport clocks avoid device clock skew.
    public static func plan(local: [String: String], state: SharedLibraryState,
                            remote: [SharedLibraryManifest]) throws -> SharedLibraryPlan {
        var next = state
        try state.manifest.validate()
        var winners: [String: SharedLibraryRecord] = [:]
        var clock: Int64 = 0
        for manifest in remote + [state.manifest] {
            try manifest.validate()
            for (key, record) in manifest.records {
                clock = max(clock, record.clock)
                if manifest.actor == state.manifest.actor,
                   next.manifest.records[key].map({ record.newer(than: $0) }) ?? true {
                    next.manifest.records[key] = record
                }
                if let old = winners[key], !record.newer(than: old) { continue }
                winners[key] = record
            }
        }
        let keys = Set(local.keys).union(state.baseline.keys)
        var editedKeys = Set<String>()
        for key in keys.sorted() {
            let value = local[key]
            let edited = state.initialized ? value != state.baseline[key] : value != nil && winners[key] == nil
            guard edited else { continue }
            clock += 1
            let payload = try value.map { try overlay(key, $0, before: state.baseline[key], onto: winners[key]?.value) }
            let record = SharedLibraryRecord(clock: clock, actor: state.manifest.actor,
                                              deleted: value == nil, value: payload)
            next.manifest.records[key] = record
            winners[key] = record
            editedKeys.insert(key)
        }
        var incoming: [String: SharedLibraryRecord] = [:]
        for (key, record) in winners {
            if next.seen[key] != record.stamp &&
                (editedKeys.contains(key) ? record.value != local[key] :
                    (record.actor != state.manifest.actor || state.manifest.records[key] != record)) {
                incoming[key] = record
            }
            next.seen[key] = record.stamp
        }
        next.initialized = true
        try next.manifest.validate()
        return SharedLibraryPlan(state: next, incoming: incoming)
    }
}
