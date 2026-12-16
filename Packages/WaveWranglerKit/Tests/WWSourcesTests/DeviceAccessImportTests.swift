import Foundation
import Testing
import WWCore
@testable import WWSources

@Suite("Conditional import access publication", .serialized)
struct DeviceAccessImportTests {
    @Test func conditionalReplacementRejectsRemovalABAAndForeignSnapshots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-replace-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = record()
        let stores: [any DeviceAccessConditionalStore] = [
            InMemoryDeviceAccessStore([source]), FileDeviceAccessStore(fileURL: root.appendingPathComponent("access.json"))
        ]
        for store in stores {
            if try await store.record(for: source.key) == nil { try await store.save(source) }
            let before = try #require(try await store.snapshot(for: source.key))
            var refreshed = source
            refreshed.lastBookmarkRefreshAt = Date(timeIntervalSince1970: 200)
            let after = try #require(try await store.replace(refreshed, matching: before))
            #expect(after.mutationGeneration != nil)
            await #expect(throws: DeviceAccessConditionalError.changed(source.key)) {
                try await store.replace(source, matching: before)
            }
            try await store.removeRecord(for: source.key)
            await #expect(throws: DeviceAccessConditionalError.changed(source.key)) {
                try await store.replace(refreshed, matching: after)
            }
            try await store.save(refreshed)
            let current = try await store.snapshot(for: source.key)
            await #expect(throws: DeviceAccessConditionalError.changed(source.key)) {
                try await store.replace(source, matching: after)
            }
            #expect(try await store.snapshot(for: source.key) == current)
            let foreign = try #require(await InMemoryDeviceAccessStore([refreshed]).snapshot(for: source.key))
            await #expect(throws: DeviceAccessConditionalError.changed(source.key)) {
                try await store.replace(nil, matching: foreign)
            }
            #expect(try await store.snapshot(for: source.key) == current)
        }
    }
    @Test func mutationRevisionsDetectRevocationAndEqualRecordRestoration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-access-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let stores: [any DeviceAccessImportStore & DeviceAccessRevisionStore] = [
            InMemoryDeviceAccessStore(), FileDeviceAccessStore(fileURL: root.appendingPathComponent("access.json"))
        ]
        for store in stores {
            let source = record()
            try await store.save(source)
            let original = try await store.mutationRevision()
            #expect(try await store.mutationRevision() == original)
            try await store.save(source)
            #expect(try await store.mutationRevision() != original)
            let rewritten = try await store.mutationRevision()
            try await store.removeRecord(for: source.key)
            #expect(try await store.mutationRevision() != rewritten)
            try await store.save(source)
            #expect(try await store.record(for: source.key) == source)
            #expect(try await store.mutationRevision() != original)
        }
    }

    @Test func revisionsObserveOtherStoreWritersWithoutChangingUnrelatedSnapshots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-access-external-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("access.json")
        let reader = FileDeviceAccessStore(fileURL: url), writer = FileDeviceAccessStore(fileURL: url)
        let source = record(), unrelated = record()
        try await reader.save(source)
        let frozen = try await reader.snapshot(for: source.key)
        let original = try await reader.mutationRevision()
        try await writer.save(unrelated)
        #expect(try await reader.mutationRevision() != original)
        #expect(try await reader.snapshot(for: source.key) == frozen)
        let updated = try await reader.mutationRevision()
        try await writer.removeRecord(for: source.key)
        let keys: Set<DeviceAccessKey> = [source.key, unrelated.key]
        let batch = try await reader.snapshots(for: keys)
        #expect(batch.count == 1 && batch[unrelated.key]?.record == unrelated)
        try await writer.save(source)
        #expect(try await reader.mutationRevision() != updated)
        let restored = try await reader.snapshots(for: keys)
        #expect(restored.count == 2 && restored[source.key] != frozen && restored[unrelated.key] == batch[unrelated.key])
    }

    #if DEBUG
    @Test func unchangedLedgerDecodesOnceButNeverMasksExternalReplacementOrFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-access-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("access.json")
        let reader = FileDeviceAccessStore(fileURL: url), writer = FileDeviceAccessStore(fileURL: url)
        let source = record()
        try await writer.save(source)
        let original = try #require(try await reader.snapshot(for: source.key))
        for _ in 0..<6 {
            #expect(try await reader.record(for: source.key) == source)
            #expect(try await reader.snapshot(for: source.key) == original)
        }
        #expect(await reader.decodeCount == 1)
        try await writer.save(source)
        let updated = try #require(try await reader.snapshot(for: source.key))
        #expect(updated.mutationGeneration != original.mutationGeneration)
        #expect(await reader.decodeCount == 2)
        try Data(#"{"schemaVersion":99}"#.utf8).write(to: url, options: .atomic)
        await #expect(throws: DeviceAccessStoreError.unsupportedNewerSchema(99)) {
            try await reader.record(for: source.key)
        }
        try FileManager.default.removeItem(at: url)
        await #expect(throws: DeviceAccessStoreError.self) { try await reader.snapshot(for: source.key) }
    }
    #endif

    @Test func fileMutationWitnessDoesNotDecodeOrAuthorizeCorruptRecords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-access-witness-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("access.json")
        let store = FileDeviceAccessStore(fileURL: url)
        let source = record()
        try await store.save(source)
        let original = try await store.mutationRevision()
        try Data("invalid access records".utf8).write(to: url, options: .atomic)
        #expect(try await store.mutationRevision() != original)
        await #expect(throws: DeviceAccessStoreError.self) { try await store.record(for: source.key) }
        try FileManager.default.removeItem(at: url)
        await #expect(throws: DeviceAccessStoreError.self) { try await store.mutationRevision() }
    }

    private func record() -> DeviceAccessRecord {
        .init(showID: ShowID(), sourceID: SourceID(), createdAt: Date(timeIntervalSince1970: 100))
    }

    @Test func occupiedAndDuplicateBatchesNeverPartiallyPublish() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-import-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let stores: [any DeviceAccessImportStore] = [
            InMemoryDeviceAccessStore(), FileDeviceAccessStore(fileURL: root.appendingPathComponent("access.json"))
        ]
        for store in stores {
            let a = record(), b = record()
            let initial = try await store.insertNew([a])
            await #expect(throws: DeviceAccessImportError.occupiedKey(a.key)) { try await store.insertNew([b, a]) }
            #expect(try await store.record(for: b.key) == nil)
            #expect(try await store.snapshot(for: a.key) == initial.first)
            await #expect(throws: DeviceAccessImportError.duplicateKey(b.key)) { try await store.insertNew([b, b]) }
            #expect(try await store.record(for: b.key) == nil)
        }
    }

    @Test func concurrentImportsHaveExactlyOneOwnerAndNoOverwrite() async throws {
        let store = InMemoryDeviceAccessStore(), a = record()
        let first = Task { try await store.insertNew([a]) }
        let second = Task { try await store.insertNew([a]) }
        let outcomes = await [first.result, second.result]
        #expect(outcomes.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(await store.allRecords() == [a])
    }

    @Test func conditionalDiscardPreservesABAAndForeignStoreGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-import-aba-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for store: any DeviceAccessImportStore in [
            InMemoryDeviceAccessStore(), FileDeviceAccessStore(fileURL: root.appendingPathComponent("access.json"))
        ] {
            let a = record(), b = record()
            let ownership = try await store.insertNew([a, b])
            var changed = a
            changed.lastKnownPath = "/different"
            try await store.save(changed)
            try await store.save(a)
            #expect(try await store.discardImported(ownership) == [a.key])
            #expect(try await store.record(for: a.key) == a)
            #expect(try await store.record(for: b.key) == nil)
            let other = InMemoryDeviceAccessStore()
            let foreign = try await other.insertNew([a])
            #expect(try await store.discardImported(foreign) == [a.key])
            #expect(try await store.record(for: a.key) == a)
        }
    }

    @Test func failedDurablePublicationReloadsOnlyThePriorRecords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ww-import-failure-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appendingPathComponent("access.json")
        let store = FileDeviceAccessStore(fileURL: url), a = record(), b = record()
        let inserted = try await store.insertNew([a])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        await #expect(throws: (any Error).self) { try await store.insertNew([b]) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let reloaded = FileDeviceAccessStore(fileURL: url)
        #expect(try await reloaded.allRecords() == [a])
        #expect(try await reloaded.snapshot(for: a.key)?.mutationGeneration == inserted.first?.mutationGeneration)
        #expect(try await reloaded.discardImported(inserted) == [a.key], "A different store instance does not inherit cleanup ownership.")
    }
}
