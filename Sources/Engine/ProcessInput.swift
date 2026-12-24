import Foundation
import Darwin

/// An anonymous temporary file avoids blocking or SIGPIPE if a child stops
/// reading early. The process receives only the descriptor, never a path.
enum ProcessInput {
    static func file(_ text: String) throws -> FileHandle {
        guard let temporary = tmpfile() else { throw CocoaError(.fileWriteUnknown) }
        defer { fclose(temporary) }
        let fd = dup(fileno(temporary))
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data(text.utf8))
        try file.seek(toOffset: 0)
        return file
    }
}
