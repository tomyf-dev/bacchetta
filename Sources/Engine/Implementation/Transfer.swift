import Bridge
import Darwin
import Foundation

// Hold the parent open for each exchange. A missing leaf is not an empty file.
// Neither a new link nor an identically named replacement inherits permission.
struct Original: Codable, Equatable, Sendable {
    struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let group: gid_t
        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            group = info.st_gid
        }
    }
    let parent: Identity
    let file: Identity?

    static func capture(_ root: String, _ path: String) throws -> (Original, String?) {
        let folder = try Folder(root, path)
        let (file, bytes) = try folder.read(folder.name)
        guard let bytes else { return (Original(parent: folder.identity, file: nil), nil) }
        guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.invalid }
        return (Original(parent: folder.identity, file: file), text)
    }

    func matches(_ material: Material, root: String) -> Bool {
        guard let (current, body) = try? Self.capture(root, material.path), self == current else { return false }
        if material.kind == .addition { return body == nil }
        return body?.utf8.elementsEqual(material.content.utf8) == true
    }
}

private final class Folder {
    let fd: Int32
    let identity: Original.Identity
    let name: String

    init(_ root: String, _ path: String) throws {
        try Material.validatePath(path)
        let parts = path.components(separatedBy: "/")
        name = parts.last!
        let directory = ([root] + parts.dropLast()).joined(separator: "/")
        let handle = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard handle >= 0 else { throw Failure("対象の親フォルダを確認できません。") }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_uid == geteuid() else {
            close(handle)
            throw Failure.permissions
        }
        fd = handle
        identity = Original.Identity(info)
    }
    deinit { close(fd) }

    func read(_ leaf: String, copyMetadataTo target: Int32? = nil) throws -> (Original.Identity?, Data?) {
        let handle = openat(fd, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if handle < 0 && errno == ENOENT { return (nil, nil) }
        guard handle >= 0 else { throw Failure.permissions }
        let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7000 == 0,
              info.st_size <= 131_072 else { throw Failure.permissions }
        let data = try file.read(upToCount: 131_073) ?? Data()
        guard data.count == info.st_size else { throw Failure.storage }
        if let target {
            guard info.st_mode & 0o200 != 0,
                  fcopyfile(handle, target, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0,
                  fchmod(target, info.st_mode & 0o777) == 0 else { throw Failure.permissions }
        }
        return (Original.Identity(info), data)
    }
}

// Stage every file before any destination is replaced. The displaced inode stays
// at a private sibling name until all exchanges and the SQLite commit succeed.
final class Transfer {
    private final class Entry {
        let folder: Folder
        let path: String
        let staging = ".bacchetta-" + UUID().uuidString
        let before: Original
        let old: Data?
        let new: Data
        private var staged: Original.Identity?
        private var exchanged = false

        init(_ root: String, _ path: String, _ original: Original, _ old: Data?, _ new: Data) throws {
            self.path = path
            before = original
            self.old = old
            self.new = new
            folder = try Folder(root, path)
            guard folder.identity == original.parent else { throw Failure.permissions }
            let fd = openat(folder.fd, staging, O_EXCL | O_CREAT | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.permissions }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try file.write(contentsOf: new)
                let (identity, data) = try folder.read(folder.name, copyMetadataTo: fd)
                guard identity == original.file, data == old else { throw Failure.permissions }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_nlink == 1,
                      original.file.map({ $0.group == info.st_gid && $0.mode == info.st_mode }) ?? true
                else { throw Failure.permissions }
                staged = Original.Identity(info)
                try file.synchronize()
                try file.close()
            } catch {
                try? file.close()
                unlinkat(folder.fd, staging, 0)
                throw error
            }
        }

        func exchange(_ root: String) throws {
            let dir = folder.fd, name = folder.name
            guard try Folder(root, path).identity == before.parent,
                  try folder.read(name) == (before.file, old),
                  try folder.read(staging) == (staged, new),
                  renameatx_np(dir, staging, dir, name, UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
            else { throw Failure.permissions }
            exchanged = true
            guard try folder.read(staging) == (before.file, old) else { throw Failure.permissions }
        }

        func verify(_ root: String) throws {
            guard try Folder(root, path).identity == before.parent,
                  try folder.read(folder.name) == (staged, new),
                  try folder.read(staging) == (before.file, old) else { throw Failure.permissions }
        }

        func finish(commit: Bool) throws {
            let dir = folder.fd, name = folder.name
            if exchanged && !commit {
                guard try folder.read(name) == (staged, new),
                      renameatx_np(dir, name, dir, staging, UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)) == 0
                else { throw Failure.permissions }
                exchanged = false
            }
            if exchanged && old == nil { return }
            let expected = exchanged ? (before.file, old) : (staged, Optional(new))
            guard try folder.read(staging) == expected, unlinkat(dir, staging, 0) == 0 else { throw Failure.permissions }
        }
    }

    private var entries = [Entry]()
    private var recoveryFailed = false
    static let uncertain = Failure("反映状態を確認できません。元のファイルの一部または全部が変更されている可能性があります。再実行せず、元のファイルと、同じ場所に残っている場合は .bacchetta- で始まる退避ファイルを確認してください。")

    func install(root: String, order: WorkOrder, materials: [Material], changes: ChangeSet,
                 beforeExchange: (Int) throws -> Void = { _ in }) throws -> [String] {
        func conflicts() -> [String] {
            materials.filter { order.originals[$0.path]?.matches($0, root: root) != true }.map(\.path)
        }
        let initial = conflicts()
        if !initial.isEmpty { return initial }
        do {
            for path in changes.changed {
                guard let before = order.originals[path], let source = materials.first(where: { $0.path == path }),
                      let new = changes.files[path] else { throw Failure.invalid }
                let old = source.kind == .addition ? nil : Data(source.content.utf8)
                entries.append(try Entry(root, path, before, old, new))
            }
            for (i, entry) in entries.enumerated() {
                try beforeExchange(i)
                try entry.exchange(root)
            }
            for entry in entries { try entry.verify(root) }
            // A concurrent edit to an input or the test also invalidates this result.
            for input in materials where !changes.changed.contains(input.path) {
                guard order.originals[input.path]?.matches(input, root: root) == true else { throw Failure.permissions }
            }
            return []
        } catch {
            // Recheck after undoing our own exchanges, never compare against our own writes.
            try finish(commit: false)
            let late = conflicts()
            if late.isEmpty { throw error }
            return late
        }
    }

    func finish(commit: Bool) throws {
        guard !recoveryFailed else { throw Self.uncertain }
        var failed = false
        for entry in entries.reversed() {
            do { try entry.finish(commit: commit) } catch { failed = true }
        }
        entries.removeAll()
        recoveryFailed = failed
        if failed { throw Self.uncertain }
    }
}
