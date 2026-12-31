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

    func check() throws {
        guard !revoked.load(ordering: .acquiring), !Task.isCancelled, now() < deadline else { throw CancellationError() }
    }

    func run<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            try check()
            return try operation()
        }
    }
}

// The picker grants this open directory, not whatever might later replace its path.
final class SelectedFolder: Sendable {
    let path: String
    private let fd: Int32
    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func location(_ descriptor: Int32) throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return try bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, fcntl(descriptor, F_GETPATH, base) == 0,
                  let path = String(validatingCString: base) else { throw POSIXError(.ESTALE) }
            return path
        }
    }

    init(_ url: URL) throws {
        guard url.isFileURL else { throw POSIXError(.EINVAL) }
        let selected = url.resolvingSymlinksInPath().standardizedFileURL.path
        let directory = open(selected, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw Self.failure }
        var retained = false
        defer { if !retained { close(directory) } }
        let canonical = try Self.location(directory)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let normalized = canonical.lowercased(), user = home.lowercased()
        guard canonical != "/", normalized != user, !user.hasPrefix(normalized + "/"),
              normalized != user + "/library", !normalized.hasPrefix(user + "/library/"),
              !canonical.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { throw POSIXError(.EPERM) }
        path = canonical; fd = directory; retained = true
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
        let policy = request.folderPolicy, action = request.scope.action
        let browsing = action == .browse
        guard request.scope.folder == path, let relative = request.fields["name"],
              policy.permits(relative, action: action, directory: browsing),
              var parts = FolderPolicy.components(relative, root: browsing) else { throw POSIXError(.EPERM) }
        let name = browsing ? "" : parts.removeLast()
        var saved = stat(), current = stat()
        guard try step({ fstat(fd, &saved) }) == 0 else { throw Self.failure }
        guard try step({ lstat(path, &current) }) == 0,
              saved.st_ino == current.st_ino, saved.st_dev == current.st_dev else { throw POSIXError(.ESTALE) }
        var parent = fd, expected = path
        defer { if parent != fd { close(parent) } }
        func verifyLocation(_ descriptor: Int32, _ target: String) throws {
            guard try Self.location(descriptor) == target else { throw POSIXError(.ESTALE) }
            try permit.check()
        }
        for part in parts {
            let next = try step {
                try verifyLocation(parent, expected)
                return openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { throw Self.failure }
            if parent != fd { close(parent) }
            parent = next
            expected += "/" + part
            var info = stat()
            guard try step({ fstat(parent, &info) }) == 0, info.st_dev == saved.st_dev else { throw POSIXError(.EXDEV) }
            try step { try verifyLocation(parent, expected) }
        }
        func checked<T>(_ operation: () throws -> T) throws -> T {
            try step {
                try verifyLocation(parent, expected)
                return try operation()
            }
        }
        if browsing {
            // A fresh directory description gives each listing an independent cursor.
            let copy = try checked { openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard copy >= 0 else { throw Self.failure }
            guard let stream = fdopendir(copy) else { let error = Self.failure; close(copy); throw error }
            defer { closedir(stream) }
            var entries = [[String: String]](), scanned = 0
            while true {
                let next = try checked { () throws -> UnsafeMutablePointer<dirent>? in
                    errno = 0
                    let item = readdir(stream)
                    if item == nil && errno != 0 { throw Self.failure }
                    return item
                }
                guard let item = next else { break }
                scanned += 1
                guard scanned <= 4096 else { throw POSIXError(.EOVERFLOW) }
                let length = Int(item.pointee.d_namlen)
                guard let child = withUnsafeBytes(of: item.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }) else { continue }
                let candidate = relative.isEmpty ? child : relative + "/" + child
                guard policy.permits(candidate, action: .browse) else { continue }
                var info = stat()
                guard try checked({ fstatat(parent, child, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
                      info.st_dev == saved.st_dev else { continue }
                let directory = (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
                if directory {
                    guard policy.permits(candidate, action: .browse, directory: true) else { continue }
                } else if (info.st_mode & mode_t(S_IFMT)) != mode_t(S_IFREG) || info.st_nlink != 1 { continue }
                guard entries.count < 256 else { throw POSIXError(.EOVERFLOW) }
                entries.append(["name": child, "type": directory ? "folder" : "file"])
            }
            entries.sort { ($0["name"] ?? "") < ($1["name"] ?? "") }
            return String(decoding: try JSONEncoder().encode(["entries": entries]), as: UTF8.self)
        }
        if action == .write, let text = request.fields["text"] {
            let temp = ".clawlink-" + UUID().uuidString
            let created = try checked { openat(parent, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600) }
            guard created >= 0 else { throw Self.failure }
            let file = FileHandle(fileDescriptor: created, closeOnDealloc: true)
            do {
                try checked { try file.write(contentsOf: Data(text.utf8)) }
                try checked {
                    var existing = stat()
                    if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                        guard (existing.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), existing.st_nlink == 1,
                              existing.st_dev == saved.st_dev else { throw POSIXError(.EPERM) }
                        try permit.check()
                        guard fchmod(created, existing.st_mode & 0o700) == 0 else { throw Self.failure }
                    } else if errno != ENOENT { throw Self.failure }
                    try file.close()
                    try verifyLocation(parent, expected)
                    guard renameat(parent, temp, parent, name) == 0 else { throw Self.failure }
                }
            } catch {
                unlinkat(parent, temp, 0); throw error
            }
            return "{}"
        }
        let opened = try checked { openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
        guard opened >= 0 else { throw Self.failure }
        let file = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
        var info = stat()
        guard try checked({ fstat(opened, &info) }) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_dev == saved.st_dev, info.st_nlink == 1 else {
            throw POSIXError(.EPERM)
        }
        if request.scope.action == .delete {
            try file.close()
            try checked {
                var target = stat()
                guard fstatat(parent, name, &target, AT_SYMLINK_NOFOLLOW) == 0,
                      target.st_ino == info.st_ino, target.st_dev == info.st_dev, target.st_nlink == 1 else { throw POSIXError(.ESTALE) }
                try verifyLocation(parent, expected)
                guard unlinkat(parent, name, 0) == 0 else { throw Self.failure }
            }
            return "{}"
        }
        guard request.scope.action == .read, info.st_size <= 65536 else { throw POSIXError(.EFBIG) }
        let data = try checked {
            try verifyLocation(opened, expected + "/" + name)
            return try file.read(upToCount: 65537)
        } ?? Data()
        try file.close()
        guard data.count <= 65536, let text = String(data: data, encoding: .utf8) else { throw POSIXError(.EINVAL) }
        return String(decoding: try JSONEncoder().encode(["text": text]), as: UTF8.self)
    }
}
