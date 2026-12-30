import BearCore
import Foundation
import SQLite3
import SwiftData

enum BearSchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] { [ScheduledTask.self, ExecutionLog.self] }
}

private enum BearMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [BearSchemaV1.self, BearSchemaV2.self] }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: BearSchemaV1.self, toVersion: BearSchemaV2.self)]
    }
}

enum BearStore {
    static func open(at url: URL) throws -> ModelContainer {
        if FileManager.default.fileExists(atPath: url.path), try needsUpgrade(url) {
            try StoreRecovery.replaceStore(at: url, upgrade: upgrade)
        }
        return try container(at: url)
    }

    private static func container(at url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: BearSchemaV2.self)
        let config = ModelConfiguration(schema: schema, url: url)
        return try ModelContainer(for: schema, migrationPlan: BearMigrationPlan.self, configurations: [config])
    }

    // Even very old stores predate the versioned migration plan. Normalize
    // those on a disposable snapshot using V1's inferred migrations first.
    private static func needsUpgrade(_ url: URL) throws -> Bool {
        var db: OpaquePointer?
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, """
                SELECT COUNT(*), COUNT(*) FILTER (WHERE name = 'ZKINDRAW')
                FROM pragma_table_info('ZSCHEDULEDTASK')
                """, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_int(statement, 0) > 0
        else { throw CocoaError(.fileReadCorruptFile) }
        return sqlite3_column_int(statement, 1) == 0
    }

    private static func upgrade(_ url: URL) throws -> ModelContainer {
        let (kinds, expectedLogs) = try autoreleasepool {
            let schema = Schema(versionedSchema: BearSchemaV1.self)
            let config = ModelConfiguration(schema: schema, url: url)
            let old = try ModelContainer(for: schema, configurations: [config])
            let context = ModelContext(old)
            var kinds: [UUID: TaskKind] = [:]
            for task in try context.fetch(FetchDescriptor<BearSchemaV1.ScheduledTask>()) {
                // Keep both rows and their original relationships on collisions.
                if kinds[task.id] != nil { task.id = UUID() }
                kinds[task.id] = TaskKind(manual: task.isManualOnly, service: task.isBackgroundService)
            }
            var ids = Set<UUID>()
            var request = FetchDescriptor<BearSchemaV1.ExecutionLog>()
            request.propertiesToFetch = [\.id]
            try context.enumerate(request, batchSize: 256, allowEscapingMutations: true) { log in
                if !ids.insert(log.id).inserted {
                    log.id = UUID()
                    ids.insert(log.id)
                }
            }
            try context.save()
            return (kinds, ids)
        }

        let upgraded = try container(at: url)
        let context = ModelContext(upgraded)
        for task in try context.fetch(FetchDescriptor<ScheduledTask>()) {
            guard let kind = kinds[task.id] else { throw CocoaError(.fileReadCorruptFile) }
            task.kind = kind
            if kind != .scheduled { task.nextRunAt = nil }
        }
        try context.save()
        let check = ModelContext(upgraded)
        let saved = try check.fetch(FetchDescriptor<ScheduledTask>())
        guard saved.count == kinds.count, saved.allSatisfy({ kinds[$0.id] == $0.kind }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var remaining = expectedLogs
        var request = FetchDescriptor<ExecutionLog>()
        request.propertiesToFetch = [\.id]
        try check.enumerate(request, batchSize: 256) { log in
            guard remaining.remove(log.id) != nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard remaining.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return upgraded
    }
}
