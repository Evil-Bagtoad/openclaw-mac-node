import Foundation
import Darwin
import Synchronization

final class FilePermit: Sendable {
    private let revoked = Atomic(false)
    private let lock = NSLock()
    private let deadline: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant

    init(until deadline: ContinuousClock.Instant, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.deadline = deadline; self.now = now
    }

    func beginRevocation() {
        revoked.store(true, ordering: .releasing)
    }

    var hasAdmittedOperation: Bool {
        guard lock.try() else { return true }
        lock.unlock()
        return false
    }

    func run<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard !revoked.load(ordering: .acquiring), !Task.isCancelled, now() < deadline else { throw CancellationError() }
            return try operation()
        }
    }
}

// The picker grants this open directory, not whatever might later replace its path.
final class SelectedFolder: Sendable {
    let path: String
    private let fd: Int32
    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    init(_ url: URL) throws {
        guard url.isFileURL else { throw POSIXError(.EINVAL) }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard canonical != "/", canonical != home, canonical != home + "/Library", !canonical.hasPrefix(home + "/Library/"),
              !canonical.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { throw POSIXError(.EPERM) }
        let directory = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw Self.failure }
        path = canonical; fd = directory
    }
    deinit { close(fd) }

    @concurrent func perform(_ request: LocalAction, permit: FilePermit, beforeStep: @Sendable () -> Void = {},
                             afterStep: @Sendable () -> Void = {}) async throws -> String {
        func step<T>(_ operation: () throws -> T) throws -> T {
            beforeStep()
            return try permit.run {
                let value = try operation()
                afterStep()
                return value
            }
        }
        guard request.scope.folder == path, let name = request.fields["name"] else { throw POSIXError(.EINVAL) }
        var saved = stat(), current = stat()
        guard try step({ fstat(fd, &saved) }) == 0 else { throw Self.failure }
        guard try step({ lstat(path, &current) }) == 0,
              saved.st_ino == current.st_ino, saved.st_dev == current.st_dev else { throw POSIXError(.ESTALE) }
        if request.scope.action == .write, let text = request.fields["text"] {
            let temp = ".clawlink-" + UUID().uuidString
            let created = try step { openat(fd, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600) }
            guard created >= 0 else { throw Self.failure }
            let file = FileHandle(fileDescriptor: created, closeOnDealloc: true)
            do {
                try step { try file.write(contentsOf: Data(text.utf8)) }
                try file.close()
                if try step({ renameat(fd, temp, fd, name) }) != 0 { throw Self.failure }
            } catch {
                unlinkat(fd, temp, 0); throw error
            }
            return "{}"
        }
        let opened = try step { openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
        guard opened >= 0 else { throw Self.failure }
        let file = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
        var info = stat()
        guard try step({ fstat(opened, &info) }) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw POSIXError(.EPERM)
        }
        if request.scope.action == .delete {
            try file.close()
            guard try step({ unlinkat(fd, name, 0) }) == 0 else { throw Self.failure }
            return "{}"
        }
        guard request.scope.action == .read, info.st_size <= 65536 else { throw POSIXError(.EFBIG) }
        let data = try step { try file.read(upToCount: 65537) } ?? Data()
        try file.close()
        guard data.count <= 65536, let text = String(data: data, encoding: .utf8) else { throw POSIXError(.EINVAL) }
        return String(decoding: try JSONEncoder().encode(["text": text]), as: UTF8.self)
    }
}
