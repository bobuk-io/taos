import Foundation

nonisolated struct TaoVaultDeviceState: Codable, Sendable {
    struct Desired: Codable, Sendable {
        var enabled: Bool
        var revision = UUID().uuidString
        var vaultID: String
        var backfill: [TaoFileVaultCandidate]
    }
    var local: [String: TaoFileVaultCandidate] = [:]
    var desired: Desired?
    var readyBackfill: [TaoFileVaultCandidate] = []
    var backfillVaultID: String?
}

/// All journal IO/encoding runs off the UI executor and merges the latest state atomically.
actor TaoFileVaultDisk {
    private let store: TaoLocalStore
    init(store: TaoLocalStore) { self.store = store }
    func device(root: URL, scope: String) throws -> TaoVaultDeviceState {
        guard let data = try TaoFileVaultJournal.readSealed(root: root, name: "device-" + scope, store: store) else { return .init() }
        return try JSONDecoder().decode(TaoVaultDeviceState.self, from: data)
    }
    private func save(_ state: TaoVaultDeviceState, root: URL, scope: String) throws {
        try TaoFileVaultJournal.writeSealed(JSON.data(state), root: root, name: "device-" + scope, store: store)
    }
    func noteLocal(_ candidates: [TaoFileVaultCandidate], root: URL, scope: String) throws {
        guard !candidates.isEmpty else { return }
        var state = try device(root: root, scope: scope)
        for candidate in candidates { _ = try candidate.payload(); state.local[candidate.attachment.blob.fileID] = candidate }
        try save(state, root: root, scope: scope)
    }
    func desire(_ enabled: Bool, vaultID: String, backfill: [TaoFileVaultCandidate], root: URL, scope: String) throws {
        var state = try device(root: root, scope: scope)
        state.desired = .init(enabled: enabled, vaultID: vaultID, backfill: enabled ? backfill : [])
        if !enabled { state.readyBackfill = []; state.backfillVaultID = nil; state.local = [:] }
        try save(state, root: root, scope: scope)
    }
    func confirm(_ revision: String, currentVault: String, root: URL, scope: String) throws {
        var state = try device(root: root, scope: scope)
        guard let desired = state.desired, desired.revision == revision else { return }
        if desired.enabled && desired.vaultID == currentVault {
            state.readyBackfill = desired.backfill; state.backfillVaultID = currentVault
        }
        state.desired = nil
        try save(state, root: root, scope: scope)
    }
    func discardLocal(root: URL, scope: String) throws {
        var state = try device(root: root, scope: scope)
        guard !state.local.isEmpty || !state.readyBackfill.isEmpty else { return }
        state.local = [:]; state.readyBackfill = []; state.backfillVaultID = nil
        try save(state, root: root, scope: scope)
    }
    func stage(enabled: Bool, vaultID: String, root: URL, deviceScope: String, journalScope: String) throws -> TaoFileVaultJournal {
        var state = try device(root: root, scope: deviceScope)
        var journal = try TaoFileVaultJournal.load(root: root, scope: journalScope, store: store)
        if enabled {
            let before = journal.jobs.count
            let explicit = state.backfillVaultID == vaultID ? state.readyBackfill : []
            try journal.enqueue(Array(state.local.values) + explicit)
            if journal.jobs.count != before { try journal.save(root: root, scope: journalScope, store: store) }
        }
        if !state.local.isEmpty || !state.readyBackfill.isEmpty {
            // Journal first, then consumption: a crash can replay an ID but cannot lose its key.
            state.local = [:]; state.readyBackfill = []; state.backfillVaultID = nil
            try save(state, root: root, scope: deviceScope)
        }
        return journal
    }
    func envelope(_ proposed: MessageEnvelopePayload, fileID: String, root: URL, scope: String) throws -> MessageEnvelopePayload? {
        var journal = try TaoFileVaultJournal.load(root: root, scope: scope, store: store)
        guard var job = journal.jobs[fileID] else { return nil }
        if job.envelope == nil { job.envelope = proposed; journal.jobs[fileID] = job; try journal.save(root: root, scope: scope, store: store) }
        return job.envelope
    }
    func finish(_ id: String, shared: Bool, root: URL, scope: String) throws -> Int {
        var journal = try TaoFileVaultJournal.load(root: root, scope: scope, store: store)
        if journal.jobs.removeValue(forKey: id) != nil {
            if shared { journal.completed.insert(id) } else { journal.skipped.insert(id) }
            try journal.save(root: root, scope: scope, store: store)
        }
        return journal.completed.count
    }
}

@MainActor final class TaoFileVaultSerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}
