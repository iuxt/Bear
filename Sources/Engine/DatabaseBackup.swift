import CryptoKit
import Foundation
import SwiftData
import os
import BearCore

/// Manages automatic data backups.
///
/// Backups are written as a single self-contained JSON file per snapshot. This is
/// deliberately decoupled from SwiftData's on-disk SQLite layout — earlier versions
/// `cp`'d the raw `.store/.shm/.wal` files, which inherits every failure mode of the
/// live database (WAL loss, fd/inode divergence on macOS 15, schema migration corruption).
/// When the live store ever appeared empty, the very next scheduled backup would
/// faithfully capture the empty state and overwrite previous good backups.
///
/// Going through `context.fetch` reads tasks via SwiftData's open file descriptor —
/// which is the in-memory snapshot the user actually sees — so even if the on-disk
/// `.store` file has been replaced underneath us, a JSON backup still captures the
/// real data. Empty-data protection then refuses to overwrite a non-empty backup
/// with a zero-task snapshot.
@MainActor
final class DatabaseBackup: ObservableObject {
    static let shared = DatabaseBackup()

    private static let logger = Logger(subsystem: "iuxt.bear", category: "DatabaseBackup")
    private static let fileExtension = "bearbackup"
    /// Filenames look like `2026-04-21T10-30-45Z.bearbackup` so they sort lexically.
    private static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private var timer: Timer?
    private var modelContext: ModelContext?
    private(set) var isRestoring = false

    // MARK: - Settings (persisted via UserDefaults)

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "backupEnabled") }
    }
    @Published var intervalHours: Int {
        didSet { UserDefaults.standard.set(intervalHours, forKey: "backupIntervalHours") }
    }
    @Published var maxBackups: Int {
        didSet { UserDefaults.standard.set(maxBackups, forKey: "backupMaxCount") }
    }
    @Published var customDirectory: String {
        didSet { UserDefaults.standard.set(customDirectory, forKey: "backupDirectory") }
    }
    @Published var lastBackupDate: Date?
    @Published var nextBackupDate: Date?
    /// Set when the most recent automatic backup was skipped to protect against
    /// overwriting good data. UI surfaces this so the user knows why their backup
    /// list isn't growing.
    @Published var lastSkipReason: String?
    /// True when the last performBackup call short-circuited because content hadn't
    /// changed since the previous snapshot. Lets the manual "Backup Now" alert tell
    /// the user "nothing to do" instead of pretending it wrote a new file.
    @Published var lastBackupWasDedup: Bool = false

    private init() {
        self.isEnabled = UserDefaults.standard.object(forKey: "backupEnabled") as? Bool ?? true
        self.intervalHours = UserDefaults.standard.object(forKey: "backupIntervalHours") as? Int ?? 24
        self.maxBackups = UserDefaults.standard.object(forKey: "backupMaxCount") as? Int ?? 5
        let bundleId = Bundle.main.bundleIdentifier ?? "iuxt.bear"
        let subDir = bundleId.hasSuffix(".dev") ? "backups-dev" : "backups"
        let defaultDir = NSHomeDirectory() + "/.bear/" + subDir
        self.customDirectory = UserDefaults.standard.string(forKey: "backupDirectory") ?? defaultDir
    }

    // MARK: - Lifecycle

    private var activeStore: URL?
    private var storeName: String {
        activeStore?.lastPathComponent ?? (BundleContext.isDev ? "bear-dev.store" : "default.store")
    }
    func configure(storeURL: URL, modelContext: ModelContext? = nil) {
        activeStore = storeURL
        self.modelContext = modelContext
    }

    func startScheduledBackups() {
        timer?.invalidate()
        timer = nil
        guard isEnabled else {
            nextBackupDate = nil
            return
        }

        let interval = TimeInterval(intervalHours * 3600)
        let backups = listBackups()
        let lastBackup = backups.first
        lastBackupDate = lastBackup?.date

        let firstDelay: TimeInterval
        if let lastDate = lastBackup?.date {
            let elapsed = Date().timeIntervalSince(lastDate)
            if elapsed >= interval {
                performBackup()
                firstDelay = interval
            } else {
                firstDelay = interval - elapsed
            }
        } else {
            performBackup()
            firstDelay = interval
        }

        nextBackupDate = Date().addingTimeInterval(firstDelay)
        timer = Timer.scheduledTimer(withTimeInterval: firstDelay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.performBackup()
                self?.startPeriodicTimer(interval: interval)
            }
        }
    }

    private func startPeriodicTimer(interval: TimeInterval) {
        nextBackupDate = Date().addingTimeInterval(interval)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.performBackup()
                self?.nextBackupDate = Date().addingTimeInterval(interval)
            }
        }
    }

    func stopScheduledBackups() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Backup

    /// Writes a JSON backup. Returns true on success. Returns false (and sets
    /// `lastSkipReason`) when a non-empty previous backup would be overwritten by
    /// an empty snapshot — the safety guard that addresses the original bug.
    @discardableResult
    func performBackup() -> Bool {
        guard !isRestoring else { return false }
        guard let modelContext else {
            Self.logger.warning("No modelContext configured, skipping backup")
            return false
        }

        let tasks: [ScheduledTask]
        do {
            tasks = try modelContext.fetch(FetchDescriptor<ScheduledTask>())
        } catch {
            Self.logger.error("Pre-backup fetch failed, skipping: \(error.localizedDescription)")
            return false
        }

        // Empty-data protection: if we're about to write zero tasks but a previous
        // backup might have data, refuse the overwrite. Treats unknown task counts
        // (legacy `.store` dirs, partially-written JSON) as "possibly non-empty" so
        // a corrupted live store can never silently clobber the last good snapshot.
        if tasks.isEmpty {
            let existing = listBackups()
            if let latest = existing.first {
                let mightHaveData = latest.taskCount.map { $0 > 0 } ?? true
                if mightHaveData {
                    let countDesc = latest.taskCount.map(String.init) ?? "unknown"
                    let reason = "Live database has 0 tasks but most recent backup has \(countDesc). Refusing to overwrite."
                    Self.logger.warning("\(reason)")
                    lastSkipReason = reason
                    return false
                }
            }
        }

        // Remaining runs are part of the schedule for count-limited tasks.
        let exportedTasks = tasks.map(TaskExporter.makeBackupTask)
        let currentHash = Self.computeContentHash(tasks: exportedTasks)
        if let currentHash,
           let latest = listBackups().first,
           latest.format == .json,
           Self.backup(at: latest.url, matchesContentHash: currentHash) {
            Self.logger.info("Backup skipped: content unchanged since last snapshot (\(currentHash.prefix(8)))")
            lastBackupDate = Date()
            lastBackupWasDedup = true
            lastSkipReason = nil
            return true
        }

        let payload = BackupPayload(
            format: BackupPayload.currentFormat,
            appVersion: appVersion,
            exportDate: Date(),
            taskCount: exportedTasks.count,
            tasks: exportedTasks,
            contentHash: currentHash
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let data: Data
        do {
            data = try encoder.encode(payload)
        } catch {
            Self.logger.error("Backup encode failed: \(error.localizedDescription)")
            return false
        }

        let fm = FileManager.default
        let backupDir = URL(fileURLWithPath: customDirectory)
        do {
            try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        } catch {
            Self.logger.error("Failed to create backup directory: \(error.localizedDescription)")
            return false
        }

        let timestamp = Self.timestampFormatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let fileURL = backupDir.appendingPathComponent("\(timestamp).\(Self.fileExtension)")

        do {
            // Atomic write: data lands at a temp path then is renamed into place,
            // so a crash mid-write never leaves a half-written .bearbackup behind.
            try data.write(to: fileURL, options: .atomic)
            Self.logger.info("Backup written to \(fileURL.path) (\(exportedTasks.count) tasks)")
            Self.pruneOldBackups(in: backupDir, keeping: maxBackups, legacyStoreName: storeName,
                                 activeStore: activeStore, protecting: fileURL)
            lastBackupDate = Date()
            lastSkipReason = nil
            lastBackupWasDedup = false
            return true
        } catch {
            Self.logger.error("Backup write failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Restore

    enum RestoreResult {
        case success(taskCount: Int, requiresRestart: Bool = false)
        case failed(message: String)
    }

    /// Restore from a backup file (or legacy directory). The SwiftData rewrite
    /// runs on a detached background ModelContext so the UI thread never blocks —
    /// even with a backup that wipes thousands of accumulated execution logs via
    /// cascade delete. The main `mainContext` picks up the changes through the
    /// shared ModelContainer once the background save commits.
    @discardableResult
    func restore(from entry: BackupEntry) async -> RestoreResult {
        guard !isRestoring else { return .failed(message: "A restore is already in progress.") }
        guard validated(entry) else { return .failed(message: "Backup changed or is no longer available.") }
        let payload: BackupPayload?
        switch entry.format {
        case .json:
            do {
                payload = try Self.readPayload(at: entry.url)
            } catch {
                return .failed(message: "Cannot read backup file: \(error.localizedDescription)")
            }
        case .legacy:
            // Legacy `.store` dirs predate the JSON format. Fall back to the old
            // file-copy restore so users with backups from v1.4.0/v1.4.1 are not
            // stranded after upgrading. Returns a sentinel that triggers an app
            // restart (legacy restore swaps SQLite files under SwiftData, which
            // can't be reloaded in-place).
            payload = nil
        }

        isRestoring = true
        let scheduler = TaskScheduler.shared
        let executor = ScriptExecutor.shared
        scheduler.pauseForRestore()
        await executor.suspendAndDrainForRestore()
        var requiresRestart = false
        defer {
            isRestoring = false
            if !requiresRestart {
                executor.resumeAfterRestore()
                scheduler.resumeAfterRestore()
            }
        }

        guard let payload else {
            let result = await restoreLegacy(from: entry)
            if case .success = result { requiresRestart = true }
            return result
        }

        if BearApp._needsRecovery {
            let storeURL = BearApp._storeURL
            let result: RestoreResult = await Task.detached(priority: .userInitiated) {
                do {
                    try StoreRecovery.restore(payload.tasks, to: storeURL)
                    return .success(taskCount: payload.tasks.count, requiresRestart: true)
                } catch {
                    return .failed(message: "Persistent recovery failed: \(error.localizedDescription)")
                }
            }.value
            if case .success = result { requiresRestart = true }
            return result
        }

        // Heavy SwiftData work off main: capture the container on main, then detach
        // a task that builds its own ModelContext from it. Returning only the
        // primitive RestoreResult keeps the SwiftData objects on their original actor.
        guard let modelContext else { return .failed(message: "No model context configured.") }
        let container = modelContext.container
        let result: RestoreResult = await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            return Self.applyPayloadOnBackground(payload, in: bgContext)
        }.value

        guard case .success = result else { return result }

        // Restored tasks have no `nextRunAt` (we only persist user-authored config in
        // backups). Without this, the scheduler skips them — they'd display in the
        // list but never fire until the user toggled them off and back on.
        if let mainContext = self.modelContext {
            let descriptor = FetchDescriptor<ScheduledTask>(
                predicate: #Predicate { $0.isEnabled && $0.nextRunAt == nil }
            )
            if let restoredTasks = try? mainContext.fetch(descriptor) {
                for task in restoredTasks {
                    task.nextRunAt = TaskScheduler.shared.computeNextRunDate(for: task)
                }
                try? mainContext.save()
            }
        }
        TaskScheduler.shared.rebuildSchedule()
        return result
    }

    /// Restore the most recent JSON backup, used by Recovery Mode.
    @discardableResult
    func restoreFromLatestBackup() async -> Bool {
        let backups = listBackups()
        for backup in backups {
            if case .success = await restore(from: backup) { return true }
        }
        return false
    }

    /// Background-actor implementation. Runs entirely off the main queue using a
    /// dedicated ModelContext bound to the shared container. SwiftData merges the
    /// committed changes back into the main context via the container.
    nonisolated static func applyPayloadOnBackground(
        _ payload: BackupPayload, in context: ModelContext,
        commit: (ModelContext) throws -> Void = { try $0.save() }
    ) -> RestoreResult {
        let existingTasks: [ScheduledTask]
        do {
            existingTasks = try context.fetch(FetchDescriptor<ScheduledTask>())
        } catch {
            return .failed(message: "Failed to read existing tasks: \(error.localizedDescription)")
        }

        let oldFiles = existingTasks.flatMap { $0.executionLogs.compactMap(\.outputFilePath) }
        // Insert new first, then delete old. If save fails the rollback leaves the
        // original data intact (vs. delete-then-insert which would wipe everything).
        for item in payload.tasks {
            let task = TaskExporter.restoreTask(from: item)
            context.insert(task)
        }
        for task in existingTasks {
            context.delete(task)
        }

        do {
            try commit(context)
        } catch {
            context.rollback()
            return .failed(message: "Save failed: \(error.localizedDescription)")
        }

        for path in oldFiles {
            let file = URL(fileURLWithPath: path)
            try? LogFileWriter.removeFile(file)
            LogFileWriter.removeEmptyDirectory(file.deletingLastPathComponent())
        }
        return .success(taskCount: payload.tasks.count)
    }

    /// The replacement is staged and validated before any live path changes.
    private func restoreLegacy(from entry: BackupEntry) async -> RestoreResult {
        let storeURL = BearApp._storeURL
        let backupStore = entry.url.appendingPathComponent(storeURL.lastPathComponent)
        return await Task.detached(priority: .userInitiated) {
            do {
                try StoreRecovery.restoreLegacy(from: backupStore, to: storeURL)
                return RestoreResult.success(taskCount: 0, requiresRestart: true)
            } catch {
                return RestoreResult.failed(message: "Legacy restore failed: \(error.localizedDescription)")
            }
        }.value
    }

    // MARK: - List Backups

    struct BackupEntry: Identifiable {
        enum Format { case json, legacy }
        let id: String
        let name: String
        let date: Date
        let sizeBytes: Int
        let url: URL
        let format: Format
        /// Only populated for JSON backups (cheap to read from the meta header).
        /// Nil for legacy entries — peeking into the SQLite file just to count rows
        /// would require opening it under a read lock and isn't worth the complexity
        /// for a deprecated format.
        let taskCount: Int?
    }

    func listBackups() -> [BackupEntry] {
        Self.entries(in: URL(fileURLWithPath: customDirectory), legacyStoreName: storeName,
                     activeStore: activeStore)
    }

    private func validated(_ entry: BackupEntry) -> Bool {
        let root = URL(fileURLWithPath: customDirectory).resolvingSymlinksInPath()
        guard entry.url.deletingLastPathComponent().resolvingSymlinksInPath().path == root.path,
              let current = Self.checkedEntry(entry.url, storeName: storeName, activeStore: activeStore)
        else { return false }
        return current.format == entry.format && current.date == entry.date && current.sizeBytes == entry.sizeBytes
    }

    func deleteBackup(_ entry: BackupEntry) {
        guard validated(entry) else { return }
        Self.remove(entry, storeName: storeName, activeStore: activeStore)
        objectWillChange.send()
    }

    static func entries(in root: URL, legacyStoreName: String, activeStore: URL? = nil) -> [BackupEntry] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { checkedEntry($0, storeName: legacyStoreName, activeStore: activeStore) }
            .sorted { $0.date == $1.date ? $0.name > $1.name : $0.date > $1.date }
    }

    private static func checkedEntry(_ url: URL, storeName: String, activeStore: URL?) -> BackupEntry? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else { return nil }
        if type == .typeRegular, url.pathExtension == fileExtension,
           let payload = try? readPayload(at: url) {
            return BackupEntry(id: url.lastPathComponent, name: url.deletingPathExtension().lastPathComponent,
                               date: payload.exportDate, sizeBytes: attrs[.size] as? Int ?? 0,
                               url: url, format: .json, taskCount: payload.taskCount)
        }
        let name = url.lastPathComponent
        let allowed = [storeName, storeName + "-wal", storeName + "-shm"]
        guard type == .typeDirectory, let date = parseDate(fromName: name),
              timestampFormatter.string(from: date).replacingOccurrences(of: ":", with: "-") == name,
              url.appendingPathComponent(storeName).resolvingSymlinksInPath().path != activeStore?.resolvingSymlinksInPath().path,
              let files = try? fm.contentsOfDirectory(atPath: url.path), files.contains(storeName),
              files.allSatisfy(allowed.contains) else { return nil }
        var size = 0
        for file in files {
            let path = url.appendingPathComponent(file).path
            guard let info = try? fm.attributesOfItem(atPath: path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  info[.referenceCount] as? Int == 1 else { return nil }
            size += info[.size] as? Int ?? 0
        }
        return BackupEntry(id: name, name: name, date: date, sizeBytes: size, url: url,
                           format: .legacy, taskCount: nil)
    }

    static func remove(_ entry: BackupEntry, storeName: String, activeStore: URL?) {
        guard let checked = checkedEntry(entry.url, storeName: storeName, activeStore: activeStore),
              checked.format == entry.format, checked.date == entry.date, checked.sizeBytes == entry.sizeBytes
        else { return }
        do {
            if entry.format == .json {
                try LogFileWriter.removeFile(entry.url)
            } else {
                for suffix in ["-wal", "-shm", ""] {
                    try LogFileWriter.removeFile(entry.url.appendingPathComponent(storeName + suffix))
                }
                LogFileWriter.removeEmptyDirectory(entry.url)
            }
        } catch { logger.error("Cannot remove backup: \(error.localizedDescription)") }
    }

    private static func parseDate(fromName name: String) -> Date? {
        // Format: "2026-04-21T10-30-45Z" — colons replaced with dashes for filename safety.
        guard let tIndex = name.firstIndex(of: "T") else { return nil }
        let datePart = name[name.startIndex...tIndex]
        let timePart = name[name.index(after: tIndex)...].replacingOccurrences(of: "-", with: ":")
        let restored = String(datePart) + timePart
        return timestampFormatter.date(from: restored)
    }

    /// Hash a snapshot of user-authored content. Returns nil only if encoding fails,
    /// in which case the caller must fall back to writing a backup unconditionally —
    /// dedup must never silently swallow a backup window when we can't prove equality.
    static func computeContentHash(tasks: [TaskExporter.ExportedTask]) -> String? {
        struct HashInput: Encodable {
            let tasks: [TaskExporter.ExportedTask]
        }
        let encoder = JSONEncoder()
        // sortedKeys + iso8601 give a deterministic byte sequence so two semantically
        // identical snapshots produce identical hashes across processes/launches.
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(HashInput(tasks: tasks)) else {
            return nil
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verify the actual file, not a cached preference or unverified header.
    /// Deleting, replacing, corrupting or moving a snapshot must cause a write.
    static func backup(at url: URL, matchesContentHash hash: String) -> Bool {
        guard let payload = try? readPayload(at: url) else { return false }
        // readPayload validates stored hashes. Older backups omit the field.
        return (payload.contentHash ?? computeContentHash(tasks: payload.tasks)) == hash
    }

    private static func readPayload(at url: URL) throws -> BackupPayload {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(BackupPayload.self, from: data)
        let owners = payload.tasks.compactMap(\.serviceLogOwner)
        guard Set(owners).count == owners.count,
              payload.format == BackupPayload.currentFormat,
              payload.taskCount == payload.tasks.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let expected = payload.contentHash, computeContentHash(tasks: payload.tasks) != expected {
            throw CocoaError(.fileReadCorruptFile)
        }
        return payload
    }

    static func pruneOldBackups(in directory: URL, keeping count: Int, legacyStoreName: String,
                                activeStore: URL? = nil, protecting: URL? = nil) {
        let backups = entries(in: directory, legacyStoreName: legacyStoreName, activeStore: activeStore)
        let protectedPath = protecting?.resolvingSymlinksInPath().path
        let others = backups.filter { $0.url.resolvingSymlinksInPath().path != protectedPath }
        let slots = max(1, count) - (backups.count - others.count)
        for old in others.dropFirst(slots) {
            remove(old, storeName: legacyStoreName, activeStore: activeStore)
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? AppVersion.current
    }
}

// MARK: - Backup Payload

/// On-disk format for a single JSON backup. Versioned via `format`; older readers
/// reject unknown formats rather than silently mis-decoding.
struct BackupPayload: Codable {
    static let currentFormat = "bear-backup-v1"

    let format: String
    let appVersion: String
    let exportDate: Date
    let taskCount: Int
    let tasks: [TaskExporter.ExportedTask]
    /// Optional so backups produced by older versions still decode.
    let contentHash: String?

    init(format: String,
         appVersion: String,
         exportDate: Date,
         taskCount: Int,
         tasks: [TaskExporter.ExportedTask],
         contentHash: String? = nil) {
        self.format = format
        self.appVersion = appVersion
        self.exportDate = exportDate
        self.taskCount = taskCount
        self.tasks = tasks
        self.contentHash = contentHash
    }
}
