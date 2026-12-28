import Darwin
import Foundation

struct AccessLog: Sendable {
    static let local = AccessLog(file: URL.applicationSupportDirectory.appending(path: "ClawLink/Logs/access.txt"))
    static let previewCount = 10
    let file: URL

    struct Event: Identifiable, Sendable {
        let id = UUID()
        let time: Date
        let allowed: Bool
        let count: Int
        var action: String = "Executable lookup"

        var line: String {
            let outcome = allowed ? "Allowed" : "Denied"
            return "\(time.ISO8601Format()) | \(action) | \(outcome) | Names: \(count)\n"
        }
    }

    func prepare() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func handle(writing: Bool) throws -> FileHandle {
        let flags = writing ? O_WRONLY | O_CREAT | O_APPEND : O_RDONLY
        let fd = open(file.path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(), info.st_nlink == 1 else {
            close(fd); throw POSIXError(.EPERM)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func append(_ event: Event) throws {
        try prepare()
        let writer = try handle(writing: true)
        try writer.write(contentsOf: Data(event.line.utf8))
        try writer.close()
    }

    func latest() throws -> [Event] {
        let reader: FileHandle
        do { reader = try handle(writing: false) }
        catch let error as POSIXError where error.code == .ENOENT { return [] }
        let size = try reader.seekToEnd()
        // Each generated line is under 128 bytes. Read only the tail of the archive.
        try reader.seek(toOffset: size - min(size, UInt64(Self.previewCount * 128)))
        let data = try reader.read(upToCount: Self.previewCount * 128) ?? Data()
        try reader.close()
        return try String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(Self.previewCount).reversed().map { line in
            let fields = String(line).components(separatedBy: " | ")
            guard fields.count == 4, ["Executable lookup", "Unknown request"].contains(fields[1]) || Capability.allCases.contains(where: { $0.title == fields[1] }),
                  ["Allowed", "Denied"].contains(fields[2]),
                  fields[3].hasPrefix("Names: "), let count = Int(fields[3].dropFirst(7)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Event(time: try Date(fields[0], strategy: .iso8601), allowed: fields[2] == "Allowed", count: count, action: fields[1])
        }
    }

    @concurrent func export(to destination: URL) async throws {
        let fm = FileManager.default
        guard file.resolvingSymlinksInPath().path.lowercased() != destination.resolvingSymlinksInPath().path.lowercased()
            else { throw CocoaError(.fileWriteFileExists) }
        let reader = try handle(writing: false)
        var remaining = try reader.seekToEnd()
        try reader.seek(toOffset: 0)
        let staging = destination.deletingLastPathComponent().appending(path: ".clawlink-\(UUID().uuidString)")
        do {
            try Data().write(to: staging, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
            let writer = try FileHandle(forWritingTo: staging)
            while remaining > 0 {
                guard let chunk = try reader.read(upToCount: Int(min(remaining, 65536))), !chunk.isEmpty
                    else { throw CocoaError(.fileReadCorruptFile) }
                try writer.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            try reader.close(); try writer.close()
            if rename(staging.path, destination.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            throw error
        }
    }
}
