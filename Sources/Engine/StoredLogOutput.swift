import BearCore
import CryptoKit
import Foundation

/// Only replace a stream with a preview if its exact display text is also
/// present in the per-run file. Interleaved or normalized text may not match.
struct StoredLogOutput: Sendable {
    static let previewBytes = 8 * 1024
    private struct Slice: Codable {
        let offset: Int
        let length: Int
        let digest: Data

        init?(_ text: String?, in file: Data) {
            guard let text, text.utf8.count > previewBytes,
                  text.utf8.count <= ExecutionLog.maxOutputSize else { return nil }
            let bytes = Data(text.utf8)
            guard let range = file.range(of: bytes, options: .backwards) else { return nil }
            offset = range.lowerBound - file.startIndex
            length = range.count
            digest = Data(SHA256.hash(data: bytes))
        }

        func read(_ file: Data) -> String? {
            guard offset >= 0, length > 0, length <= ExecutionLog.maxOutputSize,
                  offset <= file.count - length else { return nil }
            let bytes = file.dropFirst(offset).prefix(length)
            guard SHA256.hash(data: bytes).elementsEqual(digest) else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }

    private struct Ranges: Codable {
        let stdout: Slice?
        let stderr: Slice?
    }

    let stdout: String?
    let stderr: String?
    let ranges: Data?

    init(_ log: ExecutionLog) {
        stdout = log.stdout
        stderr = log.stderr
        ranges = log.outputFileDeleted ? nil : log.outputFileRanges
    }

    init(stdout: String?, stderr: String?, file: Data? = nil) {
        if let file, file.count <= LogFileWriter.scheduledRunMaximumBytes {
            let locations = Ranges(stdout: Slice(stdout, in: file), stderr: Slice(stderr, in: file))
            if locations.stdout != nil || locations.stderr != nil,
               let encoded = try? JSONEncoder().encode(locations) {
                self.stdout = locations.stdout == nil ? stdout : stdout.map { ExecutionLog.tail($0, bytes: Self.previewBytes) }
                self.stderr = locations.stderr == nil ? stderr : stderr.map { ExecutionLog.tail($0, bytes: Self.previewBytes) }
                ranges = encoded
                return
            }
        }
        self.stdout = stdout
        self.stderr = stderr
        ranges = nil
    }

    var preferredText: String {
        let out = stdout ?? ""
        return ScriptExecutor.hasMeaningfulContent(out) ? out : (stderr ?? "")
    }

    func apply(to log: ExecutionLog) {
        log.stdout = stdout
        log.stderr = stderr
        log.outputFileRanges = ranges
    }

    func resolved(from file: Data?) -> StoredLogOutput {
        guard let ranges, let file, let locations = try? JSONDecoder().decode(Ranges.self, from: ranges)
        else { return self }
        return StoredLogOutput(stdout: locations.stdout?.read(file) ?? stdout,
                               stderr: locations.stderr?.read(file) ?? stderr)
    }

    func resolved(at path: String?) -> StoredLogOutput {
        guard ranges != nil, let path else { return self }
        return resolved(from: Self.readFile(at: URL(fileURLWithPath: path)))
    }

    static func readFile(at url: URL) -> Data? {
        guard LogFileWriter.owns(url, owner: nil),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: Int(LogFileWriter.scheduledRunMaximumBytes) + 1),
              bytes.count <= LogFileWriter.scheduledRunMaximumBytes else { return nil }
        return bytes
    }
}
