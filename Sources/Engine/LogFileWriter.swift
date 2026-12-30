import Foundation
import Darwin
import BearCore

/// Streams a single running script's stdout/stderr to a plain-text log file
/// under `~/Library/Logs/Bear/`. Designed for the manual-script /
/// dev-server scenario where the user wants `tail -f` from a terminal or
/// drag the file into Console.app.
///
/// Manual tasks truncate on each run. Background programs append and can
/// rotate by size. The executor surfaces file errors independently of the
/// script exit status.
final class LogFileWriter: @unchecked Sendable {
    let fileURL: URL
    private let customOwner: UUID?
    private var handle: FileHandle?
    private let queue = DispatchQueue(label: "iuxt.bear.logwriter")
    private let maximumBytes: Int64
    private let rotationCount: Int
    private let truncateAtLimit: Bool
    private var didReachLimit = false
    private var failed = false
    private var closed = false
    var hasCompleteFile: Bool { queue.sync { closed && !failed && !didReachLimit } }
    var writeFailed: Bool { queue.sync { failed } }
    private var currentBytes: Int64
    enum Stream { case stdout, stderr }
    private var stdoutDecoder = ProcessOutputDecoder()
    private var stderrDecoder = ProcessOutputDecoder()

    init?(
        taskName: String,
        taskId: UUID? = nil,
        path: String? = nil,
        append: Bool = false,
        maximumBytes: Int64 = 0,
        rotationCount: Int = 0,
        truncateAtLimit: Bool = false
    ) {
        let url: URL
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = NSString(string: path).expandingTildeInPath
            url = URL(fileURLWithPath: expanded)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } else {
            guard let defaultURL = Self.fileURL(for: taskName, taskId: taskId) else { return nil }
            url = defaultURL
        }
        let owner = (path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && append) ? taskId : nil
        self.customOwner = owner
        guard let handle = Self.openLog(url, owner: owner, append: append) else { return nil }
        let fm = FileManager.default
        if append { _ = try? handle.seekToEnd() }
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        self.fileURL = url
        self.handle = handle
        self.maximumBytes = max(0, maximumBytes)
        self.rotationCount = max(0, rotationCount)
        self.truncateAtLimit = truncateAtLimit && maximumBytes > 0
        self.currentBytes = size
    }

    /// Serialize each chunk with clear and rotation. If the disk falls behind,
    /// backpressure reaches the pipe reader instead of queuing unbounded output.
    ///
    /// Each stream keeps its own ANSI and UTF-8 state between pipe reads.
    func append(_ data: Data, stream: Stream = .stdout) {
        guard !data.isEmpty else { return }
        queue.sync {
            guard handle != nil, !failed, !didReachLimit else { return }
            let text: String
            switch stream {
            case .stdout: text = stdoutDecoder.decode(data)
            case .stderr: text = stderrDecoder.decode(data)
            }
            write(Data(text.utf8))
        }
    }

    private static let limitMarker = Data("\n[Log file size limit reached]\n".utf8)
    static let scheduledRunMaximumBytes: Int64 = 10 * 1024 * 1024

    private func write(_ data: Data) {
        guard !data.isEmpty, let handle, !failed, !didReachLimit else { return }
        guard truncateAtLimit else {
            writeRotating(data)
            return
        }

        let marker = Self.limitMarker.prefix(Int(maximumBytes))
        let available = max(0, Int(maximumBytes - currentBytes))
        let remaining = max(0, available - marker.count)
        if data.count <= remaining {
            do {
                try handle.write(contentsOf: data)
                currentBytes += Int64(data.count)
            } catch {
                failed = true
            }
        } else {
            let count = Self.scalarBoundary(in: data, at: remaining)
            var finalChunk = data.prefix(count)
            finalChunk.append(marker.prefix(available - count))
            didReachLimit = true
            do { try handle.write(contentsOf: finalChunk) } catch { failed = true }
        }
    }

    /// Writes all bytes while keeping each active file at or below the limit
    /// (unless rotation is disabled). Large pipe chunks are split across
    /// rotations rather than temporarily exceeding the configured maximum.
    private func writeRotating(_ data: Data) {
        guard handle != nil else { return }
        guard maximumBytes > 0 else {
            do {
                try handle?.write(contentsOf: data)
                currentBytes += Int64(data.count)
            } catch { failed = true }
            return
        }

        var offset = 0
        while offset < data.count {
            if currentBytes >= maximumBytes {
                guard rotate() else { failed = true; return }
            }
            let capacity = Int(maximumBytes - currentBytes)
            guard capacity > 0 else { return }
            var count = min(capacity, data.count - offset)
            // `data` is valid UTF-8 from UTF8StreamDecoder. Rotate before a
            // scalar rather than splitting its continuation bytes between two
            // individually-invalid log files.
            if offset + count < data.count {
                count = Self.scalarBoundary(in: data, at: offset + count, floor: offset) - offset
            }
            if count == 0 {
                if currentBytes > 0 {
                    guard rotate() else { failed = true; return }
                    continue
                }
                // A pathological byte limit smaller than one scalar: keep the
                // scalar intact even if that single write exceeds the limit.
                var scalarEnd = offset + 1
                while scalarEnd < data.count, Self.isUTF8Continuation(data[scalarEnd]) {
                    scalarEnd += 1
                }
                count = scalarEnd - offset
            }
            let chunk = data.subdata(in: offset..<(offset + count))
            do {
                try handle?.write(contentsOf: chunk)
                currentBytes += Int64(count)
                offset += count
            } catch {
                failed = true
                return
            }
        }
    }

    private static let ownerAttribute = "iuxt.bear.logOwner"

    static func validDestination(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT }
        return (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
    }

    // A rotating service must be able to rotate what it writes. Editing and
    // opening use the same ownership rule, including after an app restart.
    static func validServiceDestination(_ url: URL, taskId: UUID) -> Bool {
        guard validDestination(url) else { return false }
        return !FileManager.default.fileExists(atPath: url.path) || owns(url, owner: taskId)
    }

    static func owns(_ url: URL, owner: UUID?) -> Bool {
        guard validDestination(url), FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let owner else { return true }
        var bytes = [UInt8](repeating: 0, count: 36)
        let n = getxattr(url.path, ownerAttribute, &bytes, 36, 0, XATTR_NOFOLLOW)
        return n == 36 && bytes.elementsEqual(owner.uuidString.utf8)
    }

    private static func openLog(_ url: URL, owner: UUID?, append: Bool, exclusive: Bool = false) -> FileHandle? {
        guard validDestination(url) else { return nil }
        let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | (append ? O_APPEND : 0)
        var fd = open(url.path, flags | O_CREAT | O_EXCL, 0o600)
        if fd >= 0, let owner {
            guard owner.uuidString.withCString({ fsetxattr(fd, ownerAttribute, $0, 36, 0, 0) }) == 0 else {
                Darwin.close(fd)
                return nil
            }
        } else if fd < 0, errno == EEXIST, !exclusive {
            fd = open(url.path, flags)
            if fd >= 0, let owner {
                var bytes = [UInt8](repeating: 0, count: 36)
                guard fgetxattr(fd, ownerAttribute, &bytes, 36, 0, 0) == 36,
                      bytes.elementsEqual(owner.uuidString.utf8) else {
                    Darwin.close(fd)
                    return nil
                }
            }
        }
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, append || ftruncate(fd, 0) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func removeFile(_ url: URL) throws {
        guard owns(url, owner: nil) else {
            if FileManager.default.fileExists(atPath: url.path) { throw CocoaError(.fileWriteNoPermission) }
            return
        }
        if unlink(url.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }

    private func rotate() -> Bool {
        guard Self.owns(fileURL, owner: customOwner) else { return false }
        do { try handle?.close() } catch { return false }
        handle = nil
        if rotationCount > 0 {
            for index in stride(from: rotationCount, through: 1, by: -1) {
                let destination = rotatedURL(index)
                let source = index == 1 ? fileURL : rotatedURL(index - 1)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                guard Self.owns(source, owner: customOwner),
                      Self.validDestination(destination),
                      !FileManager.default.fileExists(atPath: destination.path)
                        || Self.owns(destination, owner: customOwner),
                      rename(source.path, destination.path) == 0 else { return false }
            }
        } else if unlink(fileURL.path) != 0 {
            return false
        }
        guard let newHandle = Self.openLog(fileURL, owner: customOwner, append: false, exclusive: true)
        else { return false }
        handle = newHandle
        currentBytes = 0
        return true
    }

    private static func isUTF8Continuation(_ byte: UInt8) -> Bool {
        (byte & 0xC0) == 0x80
    }

    private static func scalarBoundary(in data: Data, at end: Int, floor: Int = 0) -> Int {
        var boundary = end
        while boundary > floor, isUTF8Continuation(data[boundary]) {
            boundary -= 1
        }
        return boundary
    }

    private func rotatedURL(_ index: Int) -> URL {
        URL(fileURLWithPath: fileURL.path + ".\(index)")
    }

    /// Truncate in place so a running process keeps writing to the same file.
    /// Serializing with append/rotation also resets the current byte count.
    func clear(includingArchives: Bool = false) throws {
        try queue.sync {
            // A failed rotation may already have closed the file or moved it
            // into an archive. Retry the same ownership-checked open as launch.
            if failed && !closed {
                guard let replacement = Self.openLog(fileURL, owner: customOwner, append: true)
                else { throw CocoaError(.fileWriteNoPermission) }
                try? handle?.close()
                handle = replacement
            }
            if customOwner != nil && !Self.owns(fileURL, owner: customOwner) {
                throw CocoaError(.fileWriteNoPermission)
            }
            if includingArchives {
                for url in Self.filesIncludingArchives(at: fileURL) where url != fileURL && Self.owns(url, owner: customOwner) {
                    try Self.truncate(url)
                }
            }
            if let handle {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
            } else {
                try Self.truncate(fileURL)
            }
            currentBytes = 0
            didReachLimit = false
            if !closed { failed = false }
            stdoutDecoder = ProcessOutputDecoder()
            stderrDecoder = ProcessOutputDecoder()
        }
    }

    static func truncate(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard owns(url, owner: nil) else { throw CocoaError(.fileWriteNoPermission) }
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
    }

    /// Idempotent — closes the underlying handle. Subsequent appends are
    /// no-ops. The on-disk file is left in place for the user to inspect.
    func close() {
        queue.sync { [self] in
            closed = true
            write(Data(stdoutDecoder.finish().utf8))
            write(Data(stderrDecoder.finish().utf8))
            do { try handle?.close() } catch { failed = true }
            handle = nil
        }
    }

    /// Deletion can finish before the asynchronous open returns. Remove
    /// only Bear's default file and only if it is still the one we opened.
    func discardAfterTaskDeletion() {
        defer { close() }
        queue.sync {
            guard customOwner == nil, let handle else { return }
            var opened = stat(), current = stat()
            guard fstat(handle.fileDescriptor, &opened) == 0, lstat(fileURL.path, &current) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else { return }
            try? Self.removeFile(fileURL)
        }
    }

    deinit {
        // Defensive: `close()` should have been called explicitly when the
        // process ended, but if the executor was deallocated mid-flight we
        // still want the fd released so the file isn't held open forever.
        try? handle?.close()
    }

    // MARK: - Static helpers

    /// `~/Library/Logs/Bear/<bundle-id>/`. Returns nil only if the user's
    /// Library directory itself can't be located or created — extremely rare.
    /// Bundle-ID subdir keeps dev / release log files isolated. Pre-bundle-ID
    /// logs at `~/Library/Logs/Bear/<slug>.log` are orphaned; acceptable
    /// per the comment above that log files are ephemeral.
    static func logsDirectory() -> URL? {
        let fm = FileManager.default
        guard let lib = try? fm.url(
            for: .libraryDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let bundleId = BundleContext.bundleID
        let dir = lib.appendingPathComponent("Logs/Bear/\(bundleId)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    /// Map a user-visible task name to a filesystem-safe filename stem.
    /// Keeps CJK and most printable characters — only neutralizes the few
    /// that confuse macOS (`/`, `:`, `\`) plus control characters. Falls
    /// back to "task" when sanitization leaves an empty string.
    static func slug(for taskName: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:")
            .union(.controlCharacters)
        var result = ""
        for scalar in taskName.unicodeScalars {
            result.unicodeScalars.append(forbidden.contains(scalar) ? "-" : scalar)
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "task" : trimmed
    }

    /// URL of a task's log file (without checking existence). Used by views
    /// that want to surface the path even when no run has happened yet.
    static func fileURL(for taskName: String, taskId: UUID? = nil) -> URL? {
        guard let dir = logsDirectory() else { return nil }
        let suffix = taskId.map { "-\($0.uuidString.prefix(8).lowercased())" } ?? ""
        return dir.appendingPathComponent("\(slug(for: taskName))\(suffix).log")
    }

    /// The folder uses the visible task name; each execution has its own file.
    static func executionDirectory(for taskName: String) -> URL? {
        logsDirectory()?.appendingPathComponent(slug(for: taskName), isDirectory: true)
    }

    static func legacyExecutionDirectory(for taskId: UUID) -> URL? {
        logsDirectory()?.appendingPathComponent(taskId.uuidString.lowercased(), isDirectory: true)
    }

    static func executionFileURL(taskName: String, logId: UUID, startedAt: Date) -> URL? {
        executionDirectory(for: taskName).map { executionFileURL(in: $0, logId: logId, startedAt: startedAt) }
    }

    static func executionFileURL(in directory: URL, logId: UUID, startedAt: Date) -> URL {
        let stamp = startedAt.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("\(stamp)-\(logId.uuidString.lowercased()).log")
    }

    /// Never recursively remove a name-based folder: another task can share it.
    static func removeEmptyDirectory(_ url: URL) {
        _ = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.rmdir($0) } ?? -1
        }
    }

    /// Includes all numeric rotation archives, even after the configured count
    /// is reduced. Never includes unrelated files beside a custom log path.
    static func filesIncludingArchives(at url: URL) -> [URL] {
        let siblings = (try? FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )) ?? []
        let prefix = url.lastPathComponent + "."
        return [url] + siblings.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(prefix) && Int(name.dropFirst(prefix.count)).map { $0 > 0 } == true
        }
    }

    /// Best-effort cleanup of only the deleted task's execution and stream files.
    static func deleteFile(
        for taskName: String,
        taskId: UUID? = nil,
        path: String? = nil,
        rotationCount: Int = 0,
        executionFilePaths: [String] = []
    ) {
        for path in executionFilePaths {
            let file = URL(fileURLWithPath: path)
            try? removeFile(file)
            removeEmptyDirectory(file.deletingLastPathComponent())
        }
        if let taskId, let directory = legacyExecutionDirectory(for: taskId) {
            removeEmptyDirectory(directory)
        }
        // Custom logs may be shared with other tasks or programs.
        guard path?.isEmpty != false, let url = fileURL(for: taskName, taskId: taskId) else { return }
        try? removeFile(url)
        if rotationCount > 0 {
            for index in 1...rotationCount {
                try? removeFile(URL(fileURLWithPath: url.path + ".\(index)"))
            }
        }
    }
}
