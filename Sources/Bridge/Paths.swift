import Darwin
import Foundation

package struct Paths: Sendable {
    package let directory: String
    package var database: String { directory + "/history.sqlite" }
    var endpoint: String { directory + "/app.sock" }
    var lock: String { directory + "/app.lock" }

    package init(directory: String? = ProcessInfo.processInfo.environment["BACCHETTA_HOME"]) throws {
        let path = directory ?? NSHomeDirectory() + "/.bacchetta"
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.hasSuffix("/"),
              !path.split(separator: "/").contains(".."),
              (path + "/app.sock").utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        else { throw Failure("保存先には短い絶対パスを指定してください。") }
        self.directory = path
    }

    package func prepare() throws {
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw Failure.permissions }
        try checkDirectory()
        let fd = open(database, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 { close(fd) }
        else if errno != EEXIST { throw Failure.permissions }
        for suffix in ["", "-journal", "-wal", "-shm"] {
            _ = try inspect(database + suffix, kind: S_IFREG, mode: 0o600)
        }
    }

    func checkDirectory() throws {
        guard try inspect(directory, kind: S_IFDIR, mode: 0o700) != nil else { throw Failure.offline }
    }

    func checkSocket() throws -> ino_t? {
        try inspect(endpoint, kind: S_IFSOCK, mode: 0o600)
    }

    private func inspect(_ path: String, kind: mode_t, mode: mode_t) throws -> ino_t? {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.permissions
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == kind,
              info.st_mode & 0o7777 == mode, kind == S_IFDIR || info.st_nlink == 1
        else { throw Failure.permissions }
        return info.st_ino
    }

    func acquireLock() throws -> Int32 {
        let fd = open(lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.permissions }
        do {
            guard try inspect(lock, kind: S_IFREG, mode: 0o600) != nil else { throw Failure.permissions }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw Failure("この保存先ではすでに Bacchetta が起動しています。")
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
