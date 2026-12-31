//
//  InitialSyncBenchmarkTests.swift
//  CloudKitSynchronizerIntegrationTests
//
//  Measures the local cost of an initial sync: everything CloudSynchronizer does
//  with pulled records after CloudKit hands them over. CloudKit itself is replaced
//  with a fake pull operation that delivers synthetic records exactly the way
//  `CloudKitRecordPullOperation` does (one delegate callback per record, then
//  `cloudPullOperationDidComplete`), so results are deterministic and need no
//  iCloud account or network.
//

import Testing
import Foundation
import CloudKit
import GRDB
@testable import CloudKitSynchronizerApp
@testable import CloudKitSynchronizer

@MainActor
@Suite("Initial sync benchmark", .serialized)
struct InitialSyncBenchmarkTests {

    @Test("Pull N records into an empty database", arguments: [100, 1_000, 10_000])
    func initialPull(recordCount: Int) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InitialSyncBenchmark-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let databaseQueue = try DatabaseQueue(path: directory.appendingPathComponent("data.db").path)
        try LSTDatabaseMigrator.setupMigrator().migrate(databaseQueue)

        let factory = FakeOperationFactory()
        let synchronizer = try CloudSynchronizer(
            databaseQueue: databaseQueue,
            container: CKContainer(identifier: "iCloud.com.kellyhuberty.CloudKitSynchronizer"),
            operationFactory: factory
        )
        synchronizer.synchronizedTables = [TableConfiguration(table: "Item")]
        synchronizer.startSync()
        try await waitUntilSyncing(synchronizer)

        factory.recordsToPull = Self.makeRecords(count: recordCount, zoneID: synchronizer.zoneId)

        let clock = ContinuousClock()
        let start = clock.now
        synchronizer.pullFromCloud {}
        let total = clock.now - start

        let timings = try #require(factory.lastPullTimings)
        print("""
            [InitialSyncBenchmark] records=\(recordCount) \
            staging=\(timings.staging.formatted(Self.durationStyle)) \
            propagation=\(timings.propagation.formatted(Self.durationStyle)) \
            total=\(total.formatted(Self.durationStyle))
            """)

        // Every pulled record should land in the user table and be marked synced.
        let (itemCount, syncedCount) = try await databaseQueue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM Item") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(TableNames.CloudRecords) WHERE status = ?",
                              arguments: [CloudRecordMutationType.synced.rawValue]) ?? 0)
        }
        #expect(itemCount == recordCount)
        #expect(syncedCount == recordCount)
    }

    // MARK: - Helpers

    private static let durationStyle = Duration.UnitsFormatStyle(
        allowedUnits: [.seconds, .milliseconds], width: .narrow, fractionalPart: .show(length: 1))

    /// Synthetic records shaped like the TestApp's `Item` rows.
    private static func makeRecords(count: Int, zoneID: CKRecordZone.ID) -> [CKRecord] {
        (0..<count).map { index in
            let identifier = UUID().uuidString
            let record = CKRecord(recordType: "Item",
                                  recordID: CKRecord.ID(recordName: identifier, zoneID: zoneID))
            record["identifier"] = identifier
            record["text"] = "Item \(index) with some representative text content"
            record["nextIdentifier"] = UUID().uuidString
            record["localNumber"] = index
            return record
        }
    }

    /// `startSync()` checks account status and creates zones asynchronously before
    /// the synchronizer will hand out pull operations.
    private func waitUntilSyncing(_ synchronizer: CloudSynchronizer) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !synchronizer.isSyncing {
            try #require(ContinuousClock.now < deadline, "Synchronizer never reached .syncing")
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Fake CloudKit operations

private struct PullTimings {
    /// Time spent in per-record delegate callbacks (staging into SyncCloudRecords).
    var staging: Duration
    /// Time spent in `cloudPullOperationDidComplete` (writing into user tables).
    var propagation: Duration
}

private final class FakeOperationFactory: CloudOperationProducing {
    var recordsToPull: [CKRecord] = []
    var lastPullTimings: PullTimings?

    func newPullOperation(delegate: CloudRecordPullOperationDelegate) -> CloudRecordPullOperation {
        let operation = FakePullOperation(records: recordsToPull)
        operation.delegate = delegate
        operation.onTimings = { [weak self] in self?.lastPullTimings = $0 }
        return operation
    }

    func newPushOperation(delegate: CloudRecordPushOperationDelegate) -> CloudRecordPushOperation {
        FakePushOperation()
    }

    func newZoneAvailablityOperation() -> CloudZoneAvailablityOperation {
        FakeZoneOperation()
    }
}

/// Mirrors `CloudKitRecordPullOperation`'s delegate call pattern. Runs synchronously in `start()`.
private final class FakePullOperation: Operation, CloudRecordPullOperation, @unchecked Sendable {
    var zoneId: CKRecordZone.ID?
    var previousServerChangeToken: CKServerChangeToken?
    weak var delegate: CloudRecordPullOperationDelegate?
    var onTimings: ((PullTimings) -> Void)?

    private let records: [CKRecord]

    init(records: [CKRecord]) {
        self.records = records
    }

    override func main() {
        guard let delegate else { return }
        let clock = ContinuousClock()

        let stagingStart = clock.now
        for record in records {
            delegate.cloudPullOperation(self, processedUpdatedRecords: [record], status: .success)
        }
        let staging = clock.now - stagingStart

        let propagationStart = clock.now
        delegate.cloudPullOperationDidComplete(self)
        let propagation = clock.now - propagationStart

        onTimings?(PullTimings(staging: staging, propagation: propagation))
    }
}

private final class FakePushOperation: Operation, CloudRecordPushOperation, @unchecked Sendable {
    weak var delegate: CloudRecordPushOperationDelegate?
    var updates: [CKRecord] = []
    var deleteIds: [CKRecord.ID] = []
}

private final class FakeZoneOperation: Operation, CloudZoneAvailablityOperation, @unchecked Sendable {
    var zoneIdsToCreate: [CKRecordZone.ID] = []
    var zoneIdsToDelete: [CKRecordZone.ID] = []
}
