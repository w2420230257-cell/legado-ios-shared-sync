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

public struct SharedLibraryPlan: Sendable {
    public var state: SharedLibraryState
    public let incoming: [String: SharedLibraryRecord]
}

public enum SharedLibrarySync {
    /// Keep fields that only the other platform understands, while applying the
    /// fields actually edited here. The JSON numbers are kept as Foundation
    /// integers, not converted to floating-point timestamps/group IDs.
    private static func overlay(_ value: String, before: String?, onto remote: String?) throws -> String {
        guard let before, let remote,
              let old = try JSONSerialization.jsonObject(with: Data(before.utf8)) as? [String: Any],
              let local = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
              var result = try JSONSerialization.jsonObject(with: Data(remote.utf8)) as? [String: Any] else { return value }
        for field in Set(old.keys).union(local.keys) {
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
            let payload = try value.map { try overlay($0, before: state.baseline[key], onto: winners[key]?.value) }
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
