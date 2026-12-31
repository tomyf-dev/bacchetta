import Bridge
import Darwin
import Foundation

// One reader per child. Discard diagnostics: they can contain paths and account data.
final class Child: @unchecked Sendable {
    private let process = Process()
    private let cleanup: (@Sendable () -> Void)?
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let writer = NSLock()
    private var inputClosed = false
    private let stopped = NSLock()
    private var terminated = false
    private static let failed = Failure("子プロセスとの通信が途切れました。")

    init(_ executable: String, _ arguments: [String], at directory: String,
         environment: [String: String], cleanup: (@Sendable () -> Void)? = nil) throws {
        self.cleanup = cleanup
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Child.failed }
        let fd = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    }

    deinit { stop(); cleanup?() }

    func stop() {
        stopped.withLock {
            guard !terminated else { return }
            terminated = true
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func finish() {
        writer.withLock {
            inputClosed = true
            try? input.fileHandleForWriting.close()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && .now < deadline { usleep(10_000) }
        stop()
    }

    func send(_ object: [String: Any]) throws {
        writer.lock()
        defer { writer.unlock() }
        guard !inputClosed, !stopped.withLock({ terminated }) else { throw Child.failed }
        var bytes = try JSONSerialization.data(withJSONObject: object)
        bytes.append(10)
        let fd = input.fileHandleForWriting.fileDescriptor
        let deadline = ContinuousClock.now + .seconds(5)
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < bytes.count {
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard .now < deadline, poll(&p, 1, 5000) > 0 else { throw Child.failed }
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard n > 0 else { throw Child.failed }
                offset += n
            }
        }
    }

    private func chunk(until deadline: ContinuousClock.Instant, limit: Int) throws -> Bool {
        let fd = output.fileHandleForReading.fileDescriptor
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while .now < deadline {
            let ready = poll(&p, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            var bytes = [UInt8](repeating: 0, count: 16384)
            let count = read(fd, &bytes, bytes.count)
            guard ready > 0, count > 0 else { return false }
            guard buffer.count + count <= limit else { throw Child.failed }
            buffer.append(contentsOf: bytes.prefix(count))
            return true
        }
        throw Failure("応答がタイムアウトしました。")
    }

    func event(until deadline: ContinuousClock.Instant) throws -> [String: Any] {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: end)
                buffer.removeSubrange(...end)
                guard let value = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                else { throw Child.failed }
                return value
            }
            guard try chunk(until: deadline, limit: 2_097_152) else { throw Child.failed }
        }
    }

    func checkExit() throws -> Int32 {
        _ = try collect(limit: 65_536, seconds: 30, allow: Array(0...255))
        return process.terminationStatus
    }

    func collect(limit: Int = 131_072, seconds: Int = 10, allow: [Int32] = [0]) throws -> Data {
        try input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try chunk(until: deadline, limit: limit) {}
        while process.isRunning && .now < deadline { usleep(5_000) }
        guard !process.isRunning, process.terminationReason == .exit,
              allow.contains(process.terminationStatus) else { throw Child.failed }
        return buffer
    }
}
