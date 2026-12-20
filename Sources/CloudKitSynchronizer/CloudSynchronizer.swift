//
//  CloudSynchronizer.swift
//  VHX
//
//  Created by Kelly Huberty on 2/9/19.
//  Copyright © 2019 Kelly Huberty. All rights reserved.
//

import Foundation
import CloudKit
import GRDB

typealias DatabaseValueDictionary = [String:DatabaseValueConvertible?]

struct TableNames{
    static let Migration = "SyncMigration"
    static let CloudRecords = "SyncCloudRecords"
    static let ChangeTags = "SyncChangeTags"
}

@MainActor
@propertyWrapper final class CloudKitAvailablity {

    public struct Status: Sendable {
        enum Availablity: Sendable {
            init(_ accountStatus: CKAccountStatus) {
                switch accountStatus {
                case .available:
                    self = .available
                case .couldNotDetermine:
                    self = .couldNotDetermine
                case .noAccount:
                    self = .noAccount
                case .restricted:
                    self = .restricted
//                #if swift(>=5.5)
//                //TODO: Re-add when support settles down.
//                case .temporarilyUnavailable:
//                    self = .temporarilyUnavailable
//                #endif
                default:
                    self = .couldNotDetermine
                }
            }
            
            case available
            case couldNotDetermine
            case noAccount
            case restricted
            case temporarilyUnavailable
            case retrieving
        }
        
        public let accountStatus: Availablity
        fileprivate let error: Error?
        public var errorMessage: String? {
            return error?.localizedDescription
        }
        
        fileprivate init(_ accountStatus: Availablity, error: Error? = nil) {
            self.accountStatus = accountStatus
            self.error = error
        }
    }
    
    var wrappedValue: Status {
        return currentStatus
    }
    
    private(set) var currentStatus: Status = Status(.retrieving) {
        didSet{
            delivery?(currentStatus)
        }
    }

    private let container: CKContainer
    private let delivery: (@MainActor (Status) -> Void)?
    private var observer: NSObjectProtocol?

    nonisolated init(_ container: CKContainer, delivery: (@MainActor (Status) -> Void)? ) {
        self.container = container
        self.delivery = delivery
    }

    public func checkAvailablity(_ completion: ((Status) -> Void)? ){
        // Account change observation starts on first check, since the nonisolated
        // initializer can't touch main actor state once `self` is initialized.
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.checkAvailablity(nil)
                }
            }
        }

        Task {
            let status: Status
            do {
                status = Status(Status.Availablity(try await container.accountStatus()))
            } catch {
                status = Status(.couldNotDetermine, error: error)
            }
            currentStatus = status
            completion?(status)
        }
    }
}

public class CloudSynchronizer {

    public enum Status {
        case unstarted
        case syncing
        case stopped
        case halted(error:Error?)
    }

    public enum ZoneName {
        public static let defaultZoneName = Domain.current
        public static let testingZoneName = Domain.current + ".testing"
    }
    

    private static let defaultZoneIdDomain = Domain.current
    
    let log = OSLog(subsystem: Domain.current, category: "CloudSynchronizer")
    
    static let Prefix = "cloudRecord"
    
    var zoneId: CKRecordZone.ID
    
    private let localDatabasePool:DatabaseQueue
    
    private let _operationFactory:CloudOperationProducing
    
    private let _tableObserverFactory:TableObserverProducing

    private let cloudDatabase: CKDatabase

    public private(set) var status: Status {
        didSet {
            
        }
    }
    
    public var isSyncing: Bool {
        get{
            switch status {
            case .syncing:
                return true
            default:
                return false
            }
        }
    }
    
    private var operationFactory:CloudOperationProducing? {
        get{
            switch status {
            case .syncing:
                log.debug("Current syncing status is enabled.")
                return _operationFactory
            default:
                log.debug("Current syncing status is disabled.")
                return nil
            }
        }
    }
    
    private let cloudRecordStore: CloudRecordStoring
    
    private let availabilityMonitor: CloudKitAvailablity

    @MainActor var availability: CloudKitAvailablity.Status {
        availabilityMonitor.wrappedValue
    }
    
    private var currentChangeTagCache:CKServerChangeToken?
    
    private var currentChangeTag:CKServerChangeToken? {
        get{
            guard currentChangeTagCache == nil else {
                return currentChangeTagCache
            }
            
            do {
                let tag = try read { (db) -> CloudChangeTag? in
                    return try CloudChangeTag.fetchOne(db,
                                                       sql: """
                                                    SELECT *
                                                    FROM \(TableNames.ChangeTags)
                                                   """)
                }
                
                //Error: changeTokenSaveError
                currentChangeTagCache = try! tag?.getChangeToken()
            } catch let error {
                handleDatabaseError(error)
                return nil
            }
            
            return currentChangeTagCache
        }
        set{
            guard let newValue = newValue else{
                return
            }
            do {
                let newTag = try CloudChangeTag(token:newValue, processDate: Date())
                
                try write { (db) in
                    try newTag.save(db)
                }
                currentChangeTagCache = try newTag.getChangeToken()
            } catch let error {
                handleDatabaseError(error)
                return
            }
        }
    }
    
    private var observers:[TableObserving] = []

    /// Pulled records waiting to be staged in `SyncCloudRecords`. CloudKit delivers
    /// records one at a time; writing each in its own transaction is very slow for
    /// large pulls (every commit also runs every table observer), so they are
    /// buffered and written in batches.
    private let pendingPulledRecords = BatchBuffer<CKRecord>(batchSize: 400)

    private let assetProcessor: AssetProcessing

    ///Unused
    // weak var delegate: CloudSynchronizerDelegate?
    
    init(databaseQueue: DatabaseQueue,
         container: CKContainer = CKContainer.default(),
         operationFactory: CloudOperationProducing? = nil,
         tableObserverFactory: TableObserverProducing? = nil,
         cloudRecordStore: CloudRecordStoring? = nil,
         defaultZoneName: String = ZoneName.defaultZoneName,
         assetProcessor: AssetProcessing = AssetProcessor()
    ) throws {
        
        
        
        self.localDatabasePool = databaseQueue

        self.cloudDatabase = container.privateCloudDatabase

        if let operationFactory = operationFactory {
            self._operationFactory = operationFactory
        }
        else {
            self._operationFactory = CloudKitOperationProducer(database: container.privateCloudDatabase)
        }
        
        if let tableObserverFactory = tableObserverFactory {
            self._tableObserverFactory = tableObserverFactory
        }
        else {
            self._tableObserverFactory = SQLiteTableObserverFactory(databaseQueue: databaseQueue)
        }
        
        if let cloudRecordStore = cloudRecordStore {
            self.cloudRecordStore = cloudRecordStore
        }
        else {
            self.cloudRecordStore = CloudRecordStore()
        }
        
        self.zoneId = CKRecordZone.ID(zoneName: defaultZoneName, ownerName: CKCurrentUserDefaultName)

        self.status = .unstarted
        
        self.assetProcessor = assetProcessor
        
        availabilityMonitor = CloudKitAvailablity(container) { status in
            
        }
        
        //Error: databaseMigration
        try! databaseQueue.write { (db) in
            try runSynchronizerMigrations(db)
        }
    }
    
    public func startSync() {

        var start: Bool = false
        
        switch status {
        case .unstarted:
            start = true
        case .stopped:
            break
        case .syncing:
            break
        case .halted(_):
            break
        }

        guard start else {
            return
        }
        
        // CloudSynchronizer isn't Sendable yet, so its work is wrapped to cross onto the main actor.
        let onAvailable = SendingWrapper { [weak self] in
//            self?.setupSubscriptions {
                self?.initilizeZones {
                    self?.status = .syncing
                }
//            }
        }
        let availability = availabilityMonitor
        Task { @MainActor in
            availability.checkAvailablity { _ in
                onAvailable.invoke()
            }
        }
    }
    
    public func stopSync() {
        status = .stopped
    }
    
    var synchronizedTables:[TableConfigurable] = [] {
        didSet{
            setSyncRequest()
        }
    }
    
    public func processCloudNotificationPayload(_ userInfo:[AnyHashable : Any]){
        
        let _ = CKNotification(fromRemoteNotificationDictionary: userInfo)!
        //TODO: Support for push notification changes
    }
    
    private func setSyncRequest(){
        
        for table in synchronizedTables {
            //Error: table setup error
            try! startObservingTable(table)
        }
    }
    
    private func addTableObserver(_ tableObserver:TableObserving){
        
        observers.append(tableObserver)
    }
    
    private func tableObserver(for name:String) -> TableObserving {
        
        for observer in observers {
            if observer.tableName == name {
                return observer
            }
        }
        
        //TODO: Lets not fatal error here
        fatalError("Unable to find observed table \(name)")
        
    }
    
    private func mapper(for name:String) -> CloudRecordMapping {
        
        let tableObserver = tableObserver(for: name)
        
        let tableConfig = tableObserver.tableConfiguration
        
        var transforms = [String: AssetTransformer]()
        
        for assetConfig in tableConfig.syncedAssets {
            transforms[assetConfig.column] =
                AssetTransformer(table: name,
                                 assetConfig: assetConfig,
                                 processor: self.assetProcessor)
        }
        
        return CloudRecordMapper(tableName: tableObserver.tableName,
                                 columnNames: tableObserver.columnNames,
                                 transforms: transforms)
    }
    
    private func startObservingTable(_ syncedTable:TableConfigurable) throws {
        let tableObserver = _tableObserverFactory.newTableObserver(syncedTable)
        tableObserver.delegate = self
        addTableObserver(tableObserver)
    }
    
    func initilizeZones(completion:@escaping ()->Void) {
        let createZoneOperation = _operationFactory.newZoneAvailablityOperation()
        createZoneOperation.zoneIdsToCreate = [zoneId]
        
        let completion = SendingWrapper {
            completion()
        }
        
        createZoneOperation.completionBlock = {
            completion.invoke()
        }
        createZoneOperation.start()
    }
        
    
    func setupSubscriptions() async {
        let requiredSubscriptions = generateCKSubscriptions()

        guard requiredSubscriptions.count > 0 else {
            return
        }

/// Eventually going to add diffing here and remove all unneded subscriptions, but for now we're just going to add all required.
/// Current subscriptions can be fetched with `try await cloudDatabase.allSubscriptions()`.
//                let subscriptionIdsToRemove = Set(currentSubscriptions.keys).subtracting(requiredSubscriptions.keys)
//                let subscriptionsToRemove = currentSubscriptions.filter { id, sub in subscriptionIdsToRemove.contains(id) }.values
//                let subscriptionIdsToAdd = Set(requiredSubscriptions.keys).subtracting(currentSubscriptions.keys)
//                let subscriptionsToAdd = requiredSubscriptions.filter { id, sub in subscriptionIdsToAdd.contains(id) }.values

        do {
            let (saveResults, _) = try await cloudDatabase.modifySubscriptions(saving: Array(requiredSubscriptions.values),
                                                                               deleting: [])

            // Per-subscription failures are reported in the results rather than thrown.
            for (id, result) in saveResults {
                if case .failure(let error) = result {
                    log.error("Unable to save subscription %{public}@: %{public}@", id, String(describing: error))
                }
            }
        } catch {
            log.error("Unable to save subscriptions: %{public}@", String(describing: error))
        }
    }

    private func generateCKSubscriptions() -> SubscriptionDictionary {
        var subscriptions = SubscriptionDictionary()
        for table in synchronizedTables {
            subscriptions.merge(table.ckSubscriptions) { lh, rh in return lh }
        }
        return subscriptions
    }
    
    func runSynchronizerMigrations(_ db:Database) throws {
        
        try self.initilizeSyncDatabase(db)
    }
        
    func initilizeSyncDatabase(_ db:Database) throws {
        
        let versionRow = try? Row.fetchOne(db, sql: "SELECT version FROM \(TableNames.Migration) ORDER BY version DESC")
        
        let versionStr: String = versionRow?["version"] as? String ?? "0"
        var version = Int(versionStr) ?? 0
        
        if version <= 0 {

            version += 1
            
            try db.create(table: TableNames.Migration, body: { (table) in
                table.column("version", Database.ColumnType.text).unique(onConflict: Database.ConflictResolution.replace).primaryKey()
                table.column("completionDate", Database.ColumnType.date).unique(onConflict: Database.ConflictResolution.replace)
            })

            try db.create(table: TableNames.CloudRecords, body: { (table) in
                table.column("identifier", Database.ColumnType.text).unique(onConflict: Database.ConflictResolution.replace).primaryKey()
                table.column("tableName", Database.ColumnType.text)
                table.column("ckRecordData", Database.ColumnType.blob)
                table.column("conflictedCkRecordData", Database.ColumnType.blob)
                table.column("cloudChangeTag", Database.ColumnType.text)
                table.column("status", Database.ColumnType.text).notNull()
                table.column("errorType", Database.ColumnType.text)
                table.column("errorDescription", Database.ColumnType.text)
                table.column("changeDate", Database.ColumnType.text)
            })
            
            try db.create(table: TableNames.ChangeTags, body: { (table) in
                table.autoIncrementedPrimaryKey("identifier")
                table.column("changeTokenData", Database.ColumnType.blob)
                table.column("processDate", Database.ColumnType.text)
            })

        }
        
        try db.execute(
            sql: "INSERT INTO \(TableNames.Migration) (version, completionDate) VALUES (?, ?)",
                arguments: [version, Date()])
    }
    
    private func propagatePulledChangesToDatabase() throws {
        
        try write { (db) in
            
            let cloudRecordsToDelete = try cloudRecordStore.cloudRecords(with: .pullingDelete, using: db)
            
            let cloudRecordsToUpdate = try cloudRecordStore.cloudRecords(with: .pullingUpdate, using: db)
            
            //Deletes
            var cloudRecordsToDeleteGrouped = [String:[String]]()
            
            for cloudRecord in cloudRecordsToDelete {
                var recordGroup = cloudRecordsToDeleteGrouped[cloudRecord.tableName] ?? [String]()
                recordGroup.append(cloudRecord.identifier)
                cloudRecordsToDeleteGrouped[cloudRecord.tableName] = recordGroup
            }
            
            for (tableName, group) in cloudRecordsToDeleteGrouped {

                disableCloudObservers(for:tableName)
                try propegatesDeletesToDatabase(group, in: tableName, database: db)
                enableCloudObservers(for:tableName)

            }
        

            //Updates
            var cloudRecordsToUpdateGrouped = [String:[CKRecord]]()

            for cloudRecord in cloudRecordsToUpdate {
                var recordGroup = cloudRecordsToUpdateGrouped[cloudRecord.tableName] ?? [CKRecord]()
                guard let ckRecord = cloudRecord.record else {continue}
                recordGroup.append(ckRecord)
                cloudRecordsToUpdateGrouped[cloudRecord.tableName] = recordGroup
            }
            
            for (tableName, group) in cloudRecordsToUpdateGrouped {

                disableCloudObservers(for:tableName)
                try propegatesUpdatesToDatabase(group, in: tableName, database: db)
                enableCloudObservers(for:tableName)

            }
            
            let allIdentifiersToUpdate = cloudRecordsToUpdate.map({ (record) -> String in
                return record.identifier
            })
            
            let allIdentifiersToDelete = cloudRecordsToDelete.map({ (record) -> String in
                return record.identifier
            })
            
            try cloudRecordStore.checkinCloudRecordIds(allIdentifiersToUpdate, with: .synced, using: db)
            
            try cloudRecordStore.removeCloudRecords(identifiers: allIdentifiersToDelete, using: db)
            
        }
        
    }
    
    private func propegatesDeletesToDatabase(_ identifiers:[String], in tableName:String, database:Database) throws {
                
        let args = StatementArguments(identifiers)
        
        //Delete From Table
        try database.execute(sql: "DELETE FROM `\(tableName)` WHERE `identifier` IN ( \(identifiers.sqlPlaceholderString()) )", arguments: args)
        
        try cloudRecordStore.removeCloudRecords(identifiers: identifiers, using: database)
    }
    
    private func propegatesUpdatesToDatabase(_ ckRecords:[CKRecord], in tableName:String, database:Database) throws {
        
        
        let mapper = mapper(for:tableName)
        
        let sortedSqlColumnString = mapper.sortedSqlColumnString()
        
        let sqlValues = mapper.sqlValues(forRecords: ckRecords)
         
        guard sqlValues.count > 0 else {
            return
        }
        
        let sqlValuesString = mapper.sqlValuesString(forRecords: ckRecords)

        let arguments = StatementArguments(sqlValues)
        
        //Update cloud record table
        try database.execute(sql: """
                                INSERT OR REPLACE INTO \(tableName) \(sortedSqlColumnString) VALUES \(sqlValuesString)
                              """
            , arguments: arguments)
        
        //Clean up from CloudRecordTable
        
    }
    
    private func disableCloudObservers(for table:String) {
        let observer = tableObserver(for: table)
        observer.isObserving = false
    }
    
    private func enableCloudObservers(for table:String) {
        let observer = tableObserver(for: table)
        observer.isObserving = true
    }
    
    public func refreshFromCloud(_ completion: @escaping (() -> Void)) {

        guard isSyncing else {
            completion()
            return
        }
        
        DispatchQueue.global().async { [weak self] in
            guard let self = self else {
                completion()
                return
            }
            
            let pullSemaphore = DispatchSemaphore(value: 0)
            let pushSemaphore = DispatchSemaphore(value: 0)

            self.pullFromCloud {
                pullSemaphore.signal()
            }
            
            self.retryFailedPushesToCloud {
                pushSemaphore.signal()
            }
            
            pullSemaphore.wait()
            pushSemaphore.wait()

            completion()
        }
    }
    
    @available(macOS 10.15, iOS 13.0, *)
    public func refreshFromCloud() async {
        return await withCheckedContinuation { [weak self] (continuation: CheckedContinuation<Void, Never>) in
            guard let self = self else {
                continuation.resume()
                return
            }
            self.refreshFromCloud {
                continuation.resume()
            }
        }
    }
    
    public func resetZones(_ completion: @escaping (() -> Void)) {

        let deleteZoneOperation = _operationFactory.newZoneAvailablityOperation()
        deleteZoneOperation.zoneIdsToDelete = [zoneId]
        
        let complete = SendingWrapper { completion() }
        
        deleteZoneOperation.completionBlock = {
            complete.invoke()
        }
        deleteZoneOperation.start()
    }
    
    public func resetZones() async {
        return await withCheckedContinuation { [weak self] (continuation: CheckedContinuation<Void, Never>) in
            guard let self = self else {
                continuation.resume()
                return
            }
            self.resetZones {
                continuation.resume()
            }
        }
    }
    
    public func pullFromCloud(_ completion: @escaping (() -> Void)) {
        guard let operation = operationFactory?.newPullOperation(delegate: self) else {
            completion()
            return
        }
        
        operation.zoneId = zoneId
        operation.previousServerChangeToken = currentChangeTag
        
        let complete = SendingWrapper {
            completion()
        }
        
        operation.completionBlock = {
            complete.invoke()
        }
        operation.start()
    }
    
//    public func pullFromCloud() async {
//        return await withCheckedContinuation { [weak self] (continuation: CheckedContinuation<Void, Never>) in
//            guard let self = self else {
//                continuation.resume()
//                return
//            }
//            self.pullFromCloud {
//                continuation.resume()
//            }
//        }
//    }
    
    public func retryFailedPushesToCloud(_ completion: @escaping (() -> Void)) {
        
        let recordsToDeleteIds = recordsMarkedRetry(with: .pushingDelete).map{ $0.recordID }
        let recordsToUpdate = recordsMarkedRetry(with: .pushingUpdate)

        guard recordsToDeleteIds.count > 0 || recordsToUpdate.count > 0 else {
            completion()
            return
        }

        guard let currentPushOperation =
            self.operationFactory?.newPushOperation(delegate: self) else {
            completion()
                return
        }
        
        currentPushOperation.updates = recordsToUpdate
        currentPushOperation.deleteIds = recordsToDeleteIds
        
        let complete = SendingWrapper { completion() }
        
        currentPushOperation.completionBlock = {
            complete.invoke()
        }
        
        currentPushOperation.start()
    }
    
//    public func retryFailedPushesToCloud() async {
//        return await withCheckedContinuation { [weak self] (continuation: CheckedContinuation<Void, Never>) in
//            guard let self = self else {
//                continuation.resume()
//                return
//            }
//            self.retryFailedPushesToCloud {
//                continuation.resume()
//            }
//        }
//    }
    
    private func write<T>(_ updates: (GRDB.Database) throws -> T) throws -> T {
        do {
            return try localDatabasePool.write(updates)
        }
        catch let error {
            handleDatabaseError(error)
            throw error
        }
    }
    
    private func read<T>(_ block: (Database) throws -> T) throws -> T {
        do {
            return try localDatabasePool.read(block)
        }
        catch let error {
            handleDatabaseError(error)
            throw error
        }
    }
    
    func preprocessCloudKitError(_ error: CloudKitError) -> CloudRecordError? {
        
        log.debug("""
                [CKS] CloudKitSynchronizer CloudKit\n/
                ERROR: %i
                LocalizedError: %@
                FailureReason: %@
                RecoverySuggestion: %@
                RecoveryType: %@
                """,
                     error.ckError?.errorCode ?? 0,
                     error.localizedDescription,
                     error.failureReason ?? "",
                     error.recoverySuggestion ?? "",
                     error.code.rawValue)
        
        switch error.code {
        case .unhandled:
            // No op. Maybe record issue
            log.error("Unhandled error received: %@",
                      error.localizedDescription,
                      error.underlyingError.localizedDescription)
            break
        case .haltSync:
            // Stop syncing
            log.error("Halting Sync due to error: %@",
                      error.localizedDescription)
            status = .halted(error: error)
            break
        case .retryLater:
            break // Just record in table (Not handled here.)
        case .recordConflict:
            break //Log message, Tell User issue occured
        case .constraintViolation:
            break //Log message, Tell User issue occured
        case .fullRepull:
            log.error("Recommending full repull due to error: %@",
                      error.localizedDescription)
            break //Log message, Tell User issue occured, Recommend full repull
        case .message:
            break // notify user
        }
        
        return CloudRecordError(error)
    }
    
    func postprocessCloudKitError(_ error: CloudKitError?) {
        
        guard let error = error else {
            return
        }
        
        log.debug("""
                [CKS] CloudKitSynchronizer CloudKit
                LocalizedError: %@
                FailureReason: %@
                """,  error.localizedDescription, error.failureReason ?? "")
        
        switch error.code {
        case .unhandled:
            break // No op. Maybe record issue
        case .haltSync:
            break // Stop syncing
        case .retryLater:
            break // Just record in table
        case .recordConflict:
            break //Log message, Tell User issue occured
        case .constraintViolation:
            break //Log message, Tell User issue occured
        case .fullRepull:
            break //Log message, Tell User issue occured, Recommend full repull
        case .message:
            break // notify user
        }
        
    }
    
    func handleDatabaseError(_ error: Error) {
        log.debug("[CKS] CloudKitSynchronizer db Error: ",  error.localizedDescription)
    }
    
}

extension CloudSynchronizer: CloudRecordPushOperationDelegate {
    func cloudPushOperation(_ operation: CloudRecordPushOperation, processedDeletedRecords: [CKRecord.ID], status: CloudRecordOperationStatus) {
        
        if case .error(let error) = status {
            let cloudRecordError = preprocessCloudKitError(error)
            
            try? write { (db) in
                
                try? cloudRecordStore.checkinCloudRecordIds(processedDeletedRecords,
                                                            with: .pushingDelete,
                                                            having: CloudRecordMutationType.All,
                                                            error: cloudRecordError, using: db)
                
            }
            return
        }
        
        try? write { (db) in
            try? cloudRecordStore.removeCloudRecords(identifiers: processedDeletedRecords,
                                                     using: db)
        }
    }
    
    
    func cloudPushOperation(_ operation: CloudRecordPushOperation, processedUpdatedRecords processedRecords: [CKRecord], status: CloudRecordOperationStatus) {
        
        if case .error(let error) = status  {
            let cloudRecordError = preprocessCloudKitError(error)
            
            try? write { (db) in
                try? cloudRecordStore.checkinCloudRecords(processedRecords,
                                                          with: nil,
                                                          having: CloudRecordMutationType.All,
                                                          error: cloudRecordError,
                                                          using: db)
            }
            return
        }
        
        try? write { (db) in
            try? cloudRecordStore.checkinCloudRecords(processedRecords, with: .synced,
                                                      having: CloudRecordMutationType.All,
                                                      error: nil,
                                                      using: db)
            
            
        }

    }
    
    func cloudPushOperationDidComplete(_ operation: CloudRecordPushOperation) {
        //No-Op
        //TODO: If possible, and if in makes sense,
        //See if we can add some kind of consolidated changes here
        //To improve performance.
    }
    
}

extension CloudSynchronizer: CloudRecordPullOperationDelegate {
    
    func cloudPullOperation(_ operation: CloudRecordPullOperation, processedUpdatedRecords: [CKRecord], status: CloudRecordOperationStatus) {

        if case .error(let error) = status {
            let cloudRecordError = preprocessCloudKitError(error)

            // Keep staged writes in arrival order before writing the error.
            flushPendingPulledRecords()

            try? write { [weak self] (db) in
                try? self?.cloudRecordStore.checkinCloudRecords(processedUpdatedRecords,
                                                                with: .pullingUpdate,
                                                                having: CloudRecordMutationType.All,
                                                                error: cloudRecordError,
                                                                using:db)
            }
            return
        }

        if pendingPulledRecords.append(contentsOf: processedUpdatedRecords) {
            flushPendingPulledRecords()
        }
    }

    /// Writes all buffered pulled records to `SyncCloudRecords` in a single transaction.
    private func flushPendingPulledRecords() {
        let records = pendingPulledRecords.drain()

        guard !records.isEmpty else {
            return
        }

        try? write { [weak self] (db) in
            try? self?.cloudRecordStore.checkinCloudRecords(records,
                                                            with: .pullingUpdate,
                                                            having: CloudRecordMutationType.All,
                                                            error: nil,
                                                            using:db)
        }
    }

    func cloudPullOperation(_ operation: CloudRecordPullOperation, processedDeletedRecordIds: [CKRecord.ID], status: CloudRecordOperationStatus) {

        let cloudRecordError: CloudRecordError?

        if case .error(let error) = status {
            cloudRecordError = preprocessCloudKitError(error)
        }
        else {
            cloudRecordError = nil
        }

        // A buffered update for this record must be staged before the delete,
        // otherwise flushing it later would overwrite the delete.
        flushPendingPulledRecords()

        try? write { [weak self] (db) in
            try? self?.cloudRecordStore.checkinCloudRecordIds(processedDeletedRecordIds,
                                                            with: .pullingDelete,
                                                            having: [],
                                                            error: cloudRecordError,
                                                            using:db)
        }
        
    }
    
    func cloudPullOperation(_ operation: CloudRecordPullOperation, pulledNewChangeTag: CKServerChangeToken?) {
        // The token covers every record delivered so far, so those must be
        // persisted before the token is.
        flushPendingPulledRecords()
        self.currentChangeTag = pulledNewChangeTag
    }

    func cloudPullOperationDidComplete(_ operation: CloudRecordPullOperation) {
        flushPendingPulledRecords()
        do {
            try self.propagatePulledChangesToDatabase()
        } catch let error {
            handleDatabaseError(error)
        }
    }
    
}

extension CloudSynchronizer {
    func recordsMarkedRetry(with status: CloudRecordMutationType) -> [CKRecord] {
        var records = [CKRecord]()
        try! read { [weak self] (db) in
            guard let self = self else { return }
            
            let cloudRecords = try self.cloudRecordStore.cloudRecords(with: status, using: db)
            
            let ckRecords = cloudRecords.compactMap { $0.record }
                        
            records.append(contentsOf: ckRecords)
        }
        return records
    }
}

extension CloudSynchronizer: TableObserverDelegate {
    
    private func mapAndCheckoutRecord(from tableRows:[TableRow], from table:String, using db: Database) throws -> [CKRecord] {

        let mapper = mapper(for: table)

        let rowIdentifers = tableRows.map { $0.identifier }

        let ckRecords = try cloudRecordStore.checkoutRecord(with: rowIdentifers, zoneID:zoneId, from: table, for: .processing, sorted: true, using: db)

        let ckRecordsDictionary:[String:CKRecord] = ckRecords.reduce(into: [String:CKRecord]()) { return $0[$1.recordID.recordName] = $1 }

        var mappedCkRecords = [CKRecord]()

        var ignoredCkRecords = [CKRecord]()
        
        for row in tableRows {

            guard let ckRecord = ckRecordsDictionary[row.identifier] else {
                continue
            }
            
            let mappedCKRecord = mapper.map(data: row.dict, to: ckRecord)

            if mappedCKRecord.changedKeys().count > 0 {
                mappedCkRecords.append(mappedCKRecord)
            }
            else {
                ignoredCkRecords.append(ckRecord)
            }
        }
        
        try? cloudRecordStore.checkinCloudRecords(mappedCkRecords, with: .pushingUpdate, having: nil, error: nil, using: db)
        
        try? cloudRecordStore.checkinCloudRecords(ignoredCkRecords, with: .synced, having: nil, error: nil, using: db)

        
        return mappedCkRecords
    }
    
    func tableObserver(_ observer: TableObserving, created: [TableRow], updated: [TableRow], deleted: [TableRow.Identifier]) {
        
        let table = observer.tableName
        
        let deletedIdentifiers = deleted
        
        var recordsToDelete: [CKRecord] = []
        var recordsToUpdate: [CKRecord] = []
        var recordsToCreate: [CKRecord] = []
        
        do {
            try write { (db) in
                
                recordsToDelete = try cloudRecordStore.checkoutRecord(with: deletedIdentifiers, zoneID:zoneId, from: table, for: .pushingDelete, sorted: true, using: db)
                recordsToUpdate = try self.mapAndCheckoutRecord(from: updated, from: table, using: db)
                recordsToCreate = try self.mapAndCheckoutRecord(from: created, from: table, using: db)
            }
        } catch let error {
            handleDatabaseError(error)
            return
        }
        
        let deleteIds = recordsToDelete.map{ $0.recordID }
        
        let recordsToCreateOrUpdate = recordsToUpdate + recordsToCreate
        
        guard let currentPushOperation =
            self.operationFactory?.newPushOperation(delegate: self) else {
            
            log.debug("Unable to create new push operation")
                return
        }
        
        currentPushOperation.updates = recordsToCreateOrUpdate
        currentPushOperation.deleteIds = deleteIds
        
        currentPushOperation.start()
    }
    
}

enum UserDefaultsKeys : CustomStringConvertible {
    var description: String {
        switch self {
        case .migrationVersion:
            return UserDefaultsKeys.Domain + ".migrationVersion"
        }
        
    }
    
    static let Domain = "com.kellyhuberty.CloudKitSynchronizer"

    case migrationVersion
}

protocol CloudOperationProducing : AnyObject {
    func newPullOperation(delegate: CloudRecordPullOperationDelegate) -> CloudRecordPullOperation
    func newPushOperation(delegate: CloudRecordPushOperationDelegate) -> CloudRecordPushOperation
    func newZoneAvailablityOperation() -> CloudZoneAvailablityOperation
}

extension Array where Element == String {

    func sqlPlaceholderString() -> String{
        
        var quoteArr = [String]()
        
        for _ in 0 ..< self.count{
            quoteArr.append("?")
        }
        
        return quoteArr.joined(separator: ",")
    }
}

fileprivate typealias SubscriptionDictionary = [CKSubscription.ID: CKSubscription]

fileprivate extension TableConfigurable {

    var ckSubscriptions: SubscriptionDictionary {
        guard subscriptions.count > 0 else {
            return [:]
        }

        var returnedSubscriptions = SubscriptionDictionary()

        for subscription in subscriptions {
            var options: CKQuerySubscription.Options = []

            var identifier = "\(self.tableName)"

            if subscription.sendEvents.contains(.create) {
                identifier = identifier + "Create"
                options = options.union(.firesOnRecordCreation)
            }
            if subscription.sendEvents.contains(.update) {
                identifier = identifier + "Update"
                options = options.union(.firesOnRecordUpdate)
            }
            if subscription.sendEvents.contains(.delete) {
                identifier = identifier + "Delete"
                options = options.union(.firesOnRecordDeletion)
            }

            identifier = identifier + "_\(String(describing: subscription.hash))"

            let newSubscription = CKQuerySubscription(recordType: self.tableName,
                                                      predicate: NSPredicate(value: true),
                                                      subscriptionID: identifier,
                                                      options: options)

            newSubscription.zoneID = CKRecordZone.ID(zoneName: CloudSynchronizer.ZoneName.defaultZoneName, ownerName: CKCurrentUserDefaultName)

            newSubscription.notificationInfo = subscription.notificationInfo

            returnedSubscriptions[newSubscription.subscriptionID] = newSubscription
        }

        return returnedSubscriptions
    }
}
