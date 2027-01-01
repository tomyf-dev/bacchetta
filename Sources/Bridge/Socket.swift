import Darwin
import Foundation

// One length-prefixed request and one reply per connection. No reconnect on failure.
private enum Wire {
    static func socketFD() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.offline }
        return fd
    }

    static func address(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let length = socklen_t(addr.sun_len)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var flag: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0
        else { throw Failure.permissions }
    }

    static func write(_ value: some Encodable, to fd: Int32) throws {
        let payload = try JSONEncoder().encode(value)
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = send(fd, bytes.baseAddress! + offset, bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.unknown }
                offset += n
            }
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from fd: Int32, limit: Int) throws -> T {
        func receive(_ count: Int) throws -> Data {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < count {
                    let n = recv(fd, bytes.baseAddress! + offset, count - offset, 0)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Failure.unknown }
                    offset += n
                }
            }
            return data
        }
        let length = try receive(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard (1...limit).contains(length) else { throw Failure.unknown }
        return try JSONDecoder().decode(type, from: receive(length))
    }
}

// One exchange per input. Shared context advances only after the CLI has
// written the entire output. A closed socket leaves the delta available.
package final class Exchange {
    private var awaitingOutput: Int32?
    package init() {}

    deinit { if let fd = awaitingOutput { close(fd) } }

    package func send(_ call: Call, to paths: Paths) throws -> Reply {
        guard awaitingOutput == nil else { throw Failure.invalid }
        try paths.checkDirectory()
        guard let inode = try paths.checkSocket() else { throw Failure.offline }
        let fd = try Wire.socketFD()
        defer { if awaitingOutput == nil { close(fd) } }
        guard Wire.address(paths.endpoint, { connect(fd, $0, $1) }) == 0 else { throw Failure.offline }
        try Wire.verifyPeer(fd)
        guard try paths.checkSocket() == inode else { throw Failure.permissions }
        do {
            try Wire.write(call, to: fd)
            let reply = try Wire.read(Reply.self, from: fd, limit: 2_097_152)
            if call.tool.sharesContext && !reply.isError { awaitingOutput = fd }
            return reply
        } catch {
            throw Failure.unknown
        }
    }

    package func didWriteOutput() {
        guard let fd = awaitingOutput else { return }
        defer { awaitingOutput = nil; close(fd) }
        // Never repeat output on an uncertain acknowledgement. Wait for
        // the commit before the next read_skill can use the new version.
        try? Wire.write(true, to: fd)
        _ = try? Wire.read(Bool.self, from: fd, limit: 8)
    }
}

package final class Listener: Sendable {
    private let paths: Paths
    private let fd: Int32
    private let lock: Int32
    private let inode: ino_t

    package init(_ paths: Paths) throws {
        try paths.prepare()
        self.paths = paths
        lock = try paths.acquireLock()
        do {
            fd = try Wire.socketFD()
            do {
                if let old = try paths.checkSocket() {
                    let probe = try Wire.socketFD()
                    defer { close(probe) }
                    guard Wire.address(paths.endpoint, { connect(probe, $0, $1) }) != 0,
                          errno == ECONNREFUSED, try paths.checkSocket() == old,
                          unlink(paths.endpoint) == 0 else { throw Failure.permissions }
                }
                let server = fd
                guard Wire.address(paths.endpoint, { Darwin.bind(server, $0, $1) }) == 0,
                      chmod(paths.endpoint, 0o600) == 0,
                      let bound = try paths.checkSocket(), listen(fd, 16) == 0
                else { throw Failure.offline }
                inode = bound
            } catch {
                close(fd)
                throw error
            }
        } catch {
            close(lock)
            throw error
        }
    }

    package func cleanUp() {
        if (try? paths.checkSocket()) == inode { unlink(paths.endpoint) }
    }

    deinit {
        cleanUp()
        close(fd)
        close(lock)
    }

    package func start(share: @escaping @Sendable (Call, (Reply) throws -> Void) throws -> Void,
                       handle: @escaping @Sendable (Call) -> Reply) {
        let slots = DispatchSemaphore(value: 12)
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                slots.wait()
                let client = accept(fd, nil, nil)
                guard client >= 0 else {
                    slots.signal()
                    if errno != EINTR { usleep(100_000) }
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    defer {
                        close(client)
                        slots.signal()
                    }
                    do {
                        try Wire.verifyPeer(client)
                        try paths.checkDirectory()
                        guard try paths.checkSocket() == inode else { return }
                        let call = try Wire.read(Call.self, from: client, limit: 131_072)
                        if call.tool.sharesContext {
                            try share(call) { reply in
                                try Wire.write(reply, to: client)
                                if !reply.isError, try !Wire.read(Bool.self, from: client, limit: 8) {
                                    throw Failure.unknown
                                }
                            }
                            try Wire.write(true, to: client)
                        } else {
                            try Wire.write(handle(call), to: client)
                        }
                    } catch {
                        // Invalid or interrupted connection. Never log payloads or replay writes.
                    }
                }
            }
        }
    }
}
