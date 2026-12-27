@preconcurrency import Combine
import Foundation
import BearCore

/// Bounded live tail. Long logical lines occupy several fragments without
/// inserting newlines into the display or retaining the entire input chunk.
public struct LineBuffer: Sendable {
    /// Cap on retained lines. Beyond `maxLines + trimChunk`, drop oldest
    /// `trimChunk` lines. The batched trim is what keeps append amortized O(1).
    let maxLines: Int
    let trimChunk: Int
    /// Cap on the pending incomplete line. Without this, a script emitting
    /// long lines without newlines (e.g. `printf` progress) could grow
    /// `pending` unbounded.
    let maxPendingBytes: Int

    struct Fragment: Sendable {
        let text: String
        let terminated: Bool
    }

    private(set) var lines: [Fragment] = []
    private var startsMidLine = false
    private(set) var pending: String = ""
    private var pendingCarriageReturn = false

    public init(maxLines: Int = 5000, trimChunk: Int = 1000, maxPendingBytes: Int = 8 * 1024) {
        self.maxLines = max(1, maxLines)
        self.trimChunk = max(0, trimChunk)
        self.maxPendingBytes = max(1, maxPendingBytes)
    }

    /// Append a chunk. The chunk may contain zero or more newlines.
    public mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        // Scan scalar boundaries so CRLF is handled identically whether its
        // bytes arrive together or separately. A CR moves the write position;
        // it does not erase the visible line until replacement text arrives.
        var segmentStart = chunk.startIndex
        for index in chunk.unicodeScalars.indices {
            let scalar = chunk.unicodeScalars[index]
            guard scalar == "\r" || scalar == "\n" else { continue }
            appendSegment(chunk[segmentStart..<index])
            if scalar == "\n" {
                lines.append(Fragment(text: pending, terminated: true))
                pending = ""
                pendingCarriageReturn = false
            } else {
                pendingCarriageReturn = true
            }
            segmentStart = chunk.unicodeScalars.index(after: index)
        }
        appendSegment(chunk[segmentStart...])
        // Amortized trim: drop a batch of oldest lines when significantly
        // over cap. This keeps append amortized O(1).
        if lines.count > maxLines + trimChunk {
            startsMidLine = !lines[lines.count - maxLines - 1].terminated
            lines.removeFirst(lines.count - maxLines)
        }
    }

    private mutating func appendSegment(_ segment: Substring) {
        guard !segment.isEmpty else { return }
        if pendingCarriageReturn {
            while lines.last?.terminated == false { lines.removeLast() }
            if lines.isEmpty { startsMidLine = false }
            pending = ""
            pendingCarriageReturn = false
        }
        pending.append(contentsOf: segment)
        guard pending.utf8.count > maxPendingBytes else { return }
        let bytes = pending.utf8
        var start = bytes.startIndex
        while let limit = bytes.index(start, offsetBy: maxPendingBytes, limitedBy: bytes.endIndex),
              limit < bytes.endIndex {
            var split = limit
            while split > start && bytes[split] & 0xc0 == 0x80 {
                split = bytes.index(before: split)
            }
            // A test or custom limit can be smaller than one scalar.
            if split == start { split = pending.unicodeScalars.index(after: start) }
            lines.append(Fragment(text: String(decoding: bytes[start..<split], as: UTF8.self),
                                  terminated: false))
            start = split
        }
        pending = String(decoding: bytes[start...], as: UTF8.self)
    }

    /// Build a single string for display. O(N) but called only from UI
    /// (~10 Hz at most), not on every chunk arrival.
    public func materialize() -> String {
        var text = startsMidLine ? "…" : ""
        var newline = false
        for fragment in lines {
            if newline { text.append("\n") }
            text.append(fragment.text)
            newline = fragment.terminated
        }
        if !pending.isEmpty {
            if newline { text.append("\n") }
            text.append(pending)
        }
        return text
    }

    public var isEmpty: Bool {
        lines.isEmpty && pending.isEmpty
    }
}

@MainActor
final class LiveOutputManager: ObservableObject {
    static let shared = LiveOutputManager()

    /// Only change counters are published. The bounded output is maintained by
    /// the worker that reads the pipe and materialized only when a view asks.
    @Published private(set) var tick: [UUID: Int] = [:]

    private var trackingIDs: Set<UUID> = []
    private var buffers: [UUID: IOBatcher] = [:]
    private var waitingForRegistration: Set<UUID> = []

    func startTracking(taskId: UUID, waitForRegistration: Bool = false) {
        buffers[taskId] = IOBatcher(taskId: taskId)
        trackingIDs.insert(taskId)
        if waitForRegistration { waitingForRegistration.insert(taskId) }
        tick[taskId, default: 0] += 1
    }

    func processRegistered(taskId: UUID) {
        if waitingForRegistration.remove(taskId) != nil {
            tick[taskId, default: 0] += 1
        }
    }

    func stopTracking(taskId: UUID, preservingOutput: Bool = false) {
        waitingForRegistration.remove(taskId)
        trackingIDs.remove(taskId)
        if preservingOutput {
            tick[taskId, default: 0] += 1
        } else {
            buffers.removeValue(forKey: taskId)
            tick.removeValue(forKey: taskId)
        }
    }

    /// The executor has drained. Restored tasks may reuse the very same UUIDs.
    func resetAfterRestore() {
        waitingForRegistration.removeAll()
        trackingIDs.removeAll()
        buffers.removeAll()
        tick.removeAll()
    }

    func outputBuffer(for taskId: UUID) -> IOBatcher? {
        buffers[taskId]
    }

    func outputChanged(taskId: UUID, buffer: IOBatcher) {
        guard buffers[taskId] === buffer, trackingIDs.contains(taskId),
              !waitingForRegistration.contains(taskId) else { return }
        tick[taskId, default: 0] += 1
    }

    func clear(taskId: UUID) {
        buffers[taskId]?.clear()
        if buffers[taskId] != nil { tick[taskId, default: 0] += 1 }
    }

    func appendStdout(taskId: UUID, data: Data) {
        buffers[taskId]?.appendStdout(data)
    }

    func appendStderr(taskId: UUID, data: Data) {
        buffers[taskId]?.appendStderr(data)
    }

    func stdout(for taskId: UUID) -> String? {
        guard !waitingForRegistration.contains(taskId) else { return nil }
        return buffers[taskId]?.stdout()
    }

    func stderr(for taskId: UUID) -> String? {
        guard !waitingForRegistration.contains(taskId) else { return nil }
        return buffers[taskId]?.stderr()
    }

    func isTracking(_ taskId: UUID) -> Bool {
        trackingIDs.contains(taskId)
    }
}
