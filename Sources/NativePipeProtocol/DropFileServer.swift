import CNativePipeFileRPC
import Foundation
import Darwin

/// Host side of the guest drop filesystem (`common/file_rpc/np_drop_fs.c`).
/// Each dropped file gets a random token; the guest sees it as
/// `<mount>/<token>/<name>`. The host opens the dropped path on demand, as any
/// second Mac app with that file open would: identity is the path, every lookup
/// and open sees the current file, and an open handle keeps the file it opened.
///
/// Writing follows plain POSIX semantics, not any particular save strategy.
/// Other files a guest app creates in a drop's directory (temporary files,
/// backups) live in a private staging directory; renaming one onto the dropped
/// name replaces the Mac file, and unlinking the dropped name only removes it
/// from the guest. Locks the guest takes are taken on the Mac file too: POSIX
/// locks as open-file-description locks per guest lock owner, flock(2) locks on
/// the open file, so Mac and Linux programs that lock exclude each other.
public final class DropFileServer: @unchecked Sendable {
    public enum Opcode {
        public static let lookup: UInt16 = 1, list: UInt16 = 2, open: UInt16 = 3
        public static let read: UInt16 = 4, release: UInt16 = 5, write: UInt16 = 6
        public static let setattr: UInt16 = 7, create: UInt16 = 8, unlink: UInt16 = 9
        public static let rename: UInt16 = 10, fsync: UInt16 = 11, flush: UInt16 = 12
        public static let getlk: UInt16 = 13, setlk: UInt16 = 14
        public static let rmdir: UInt16 = 15, mkdir: UInt16 = 16, symlink: UInt16 = 17, readlink: UInt16 = 18
    }
    public enum Notification { public static let mounted: UInt16 = 1 }
    public static let tokenLength = 36
    public static let attributeSize = 40
    public static let readMaximum = 1024 * 1024
    public static let nameMaximum = 255
    public static let pathMaximum = 4095
    /// One LIST answer; the guest asks again from where it stopped.
    static let listPage = 2048
    public static let setattrSize = 48
    public static let lockSize = 40
    /// FUSE FATTR_* bits carried by SETATTR.
    public enum Set {
        public static let mode: UInt32 = 1, uid: UInt32 = 2, gid: UInt32 = 4, size: UInt32 = 8
        public static let atime: UInt32 = 16, mtime: UInt32 = 32, handle: UInt32 = 64
        public static let atimeNow: UInt32 = 128, mtimeNow: UInt32 = 256
    }
    public enum LockFlag { public static let flock: UInt32 = 1, wait: UInt32 = 2 }
    public enum RenameFlag { public static let noReplace: UInt32 = 1, exchange: UInt32 = 2 }
    /// Linux values on the wire.
    enum LinuxOpen {
        static let accessMode: UInt32 = 0o3, create: UInt32 = 0o100, exclusive: UInt32 = 0o200
        static let truncate: UInt32 = 0o1000, append: UInt32 = 0o2000
    }
    enum LinuxLock { static let read: UInt32 = 0, write: UInt32 = 1, unlock: UInt32 = 2 }
    static let lockToEnd = UInt64(Int64.max)

    /// What a drop exposes: the kind, permission bits, size, modification
    /// time and file identity, in the wire's 40-byte layout.
    public struct Attributes: Equatable, Sendable {
        public enum Kind: UInt8, Sendable { case directory = 1, file = 2, link = 3 }
        public var kind: Kind
        public var mode: UInt32
        public var size: UInt64
        public var modified: timespec
        public var fileID: UInt64

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind == rhs.kind && lhs.mode == rhs.mode && lhs.size == rhs.size &&
                lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
                lhs.fileID == rhs.fileID
        }

        public func encoded() -> Data {
            var data = Data(count: DropFileServer.attributeSize)
            data[0] = kind.rawValue
            data.replaceSubrange(4..<8, with: FileSession.encode(mode & 0o7777))
            data.replaceSubrange(8..<16, with: Self.encode64(size))
            data.replaceSubrange(16..<24, with: Self.encode64(UInt64(bitPattern: Int64(modified.tv_sec))))
            data.replaceSubrange(24..<28, with: FileSession.encode(UInt32(modified.tv_nsec)))
            data.replaceSubrange(32..<40, with: Self.encode64(fileID))
            return data
        }

        public static func decode(_ data: Data) -> Attributes? {
            guard data.count >= DropFileServer.attributeSize else { return nil }
            let bytes = Data(data)
            guard let kind = Kind(rawValue: bytes[0]) else { return nil }
            let nanoseconds = FileSession.decode32(bytes, at: 24)
            guard nanoseconds < 1_000_000_000 else { return nil }
            return Attributes(kind: kind, mode: FileSession.decode32(bytes, at: 4) & 0o7777, size: u64(bytes, 8),
                              modified: timespec(tv_sec: Int(Int64(bitPattern: u64(bytes, 16))), tv_nsec: Int(nanoseconds)),
                              fileID: u64(bytes, 32))
        }

        static func encode64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    }

    private final class Drop {
        let url: URL
        let name: String
        /// A dropped folder is served as itself, read and written in place;
        /// paths below it resolve beneath `root` without following any link.
        let isDirectory: Bool
        let root: String
        let created: timespec
        let scoped: Bool
        // A missing or moved bookmark is never replaced with a grant by path.
        // Keep the record for inventory, stale handles and a later suspension.
        var unavailableBookmark: Data?
        let staging: URL
        /// The guest unlinked or renamed away the dropped name; the Mac file stays.
        var hidden = false
        /// Guest handles open on this drop's files, and when one last opened or
        /// closed; reclamation only considers drops nothing has open.
        var openFiles = 0
        var lastUsed = Date()
        init(url: URL, name: String, isDirectory: Bool, root: String, created: timespec, scoped: Bool, staging: URL) {
            self.url = url; self.name = name; self.isDirectory = isDirectory; self.root = root
            self.created = created; self.scoped = scoped; self.staging = staging
        }
    }
    /// A name inside a drop's directory, resolved for one request.
    private enum Target {
        case directory(Drop)
        case original(Drop)
        case staged(Drop, URL)
        /// A path in a dropped folder; `top` is the folder itself.
        case inside(Drop, String, top: Bool)
        var drop: Drop {
            switch self {
            case .directory(let drop), .original(let drop), .staged(let drop, _), .inside(let drop, _, _): return drop
            }
        }
        var path: String? {
            switch self {
            case .directory: return nil
            case .original(let drop): return drop.url.path
            case .staged(_, let url): return url.path
            case .inside(_, let path, _): return path
            }
        }
    }
    /// Closed only once released and no request still uses it: a descriptor
    /// number must never be reused while a request could still reach it.
    private final class OpenFile {
        /// -1 while the VM is paused, and once the handle went stale.
        var descriptor: Int32
        var path: String
        let accessMode: Int32
        /// How to open `path` again after a pause: the original flags without
        /// creating or truncating anything.
        let reopenFlags: Int32
        /// The file this handle opened; after a pause only that file will do.
        let device: Int32, inode: UInt64
        let drop: Drop
        var users = 0
        var released = false
        /// The handle could not get its file or its locks back after a pause:
        /// every request but RELEASE fails with ESTALE.
        var stale = false
        /// The flock(2) lock held on this open file (LOCK_SH, LOCK_EX or 0).
        var flockMode: Int32 = 0
        /// Lock owners whose POSIX locks were taken through this handle.
        var owners: Swift.Set<UInt64> = []
        var lockKeys: [LockKey] { owners.map { LockKey(device: device, inode: inode, owner: $0) } }
        init(_ descriptor: Int32, path: String, flags: Int32, device: Int32, inode: UInt64, drop: Drop) {
            self.descriptor = descriptor; self.path = path; self.accessMode = flags & O_ACCMODE
            self.reopenFlags = flags & ~(O_CREAT | O_EXCL | O_TRUNC)
            self.device = device; self.inode = inode; self.drop = drop
        }
    }
    /// A guest lock owner's POSIX locks on one file, as OFD locks on one descriptor.
    private struct LockKey: Hashable, Codable { let device: Int32; let inode: UInt64; let owner: UInt64 }
    private struct LockRange: Codable, Equatable { var start: UInt64, end: UInt64, type: UInt32 }
    /// One owner's descriptor and the ranges it holds, kept so the locks can be
    /// taken again after a pause. `serial` keeps the ranges in step with the kernel.
    private final class OwnerLocks {
        var descriptor: Int32
        var path: String
        let flags: Int32
        var ranges: [LockRange] = []
        let serial = NSLock()
        func retire() {
            serial.withLock {
                guard descriptor >= 0 else { return }
                DropFileServer.unlockAndClose(descriptor)
                descriptor = -1
            }
        }
        init(_ descriptor: Int32, path: String, flags: Int32) { self.descriptor = descriptor; self.path = path; self.flags = flags }
    }

    private let lock = NSLock()
    private let stagingRoot: URL
    private var drops: [String: Drop] = [:]
    private var handles: [UInt64: OpenFile] = [:]
    private var lockFiles: [LockKey: OwnerLocks] = [:]
    // A legacy image may still have live low-numbered FUSE handles but no
    // saved counter. Fresh servers start in independent high ranges.
    private let firstHandle: UInt64
    private var nextHandle: UInt64
    private var session: FileSession?
    private var mount: String?
    private var lastMount: String?
    /// A restored FUSE mount already has these handles. Only its first
    /// connection inherits them, and only after announcing the same mount.
    private var restoringMount: String?
    private var stopped = false
    /// Between `pause` and `resume`: requests on handles wait.
    private var paused = false
    private var changingPaths = 0

    /// Files a guest creates next to a drop are kept under `stagingDirectory`
    /// (one directory per drop, removed with it).
    public init(stagingDirectory: URL? = nil) {
        firstHandle = UInt64.random(in: (1 << 62)..<(1 << 63))
        nextHandle = firstHandle
        stagingRoot = stagingDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("nativepipe-drops-" + UUID().uuidString, isDirectory: true)
    }

    deinit { stop() }

    /// End this server's ownership exactly once. A suspended VM (including
    /// one whose restore failed) still owns the files beside each drop.
    public func stop(preservingStaging: Bool = false) {
        let end = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard end else { return }
        detach()
        forgetAll(preservingStaging: preservingStaging)
    }

    /// The guest's mount path, known once a session announced it.
    public var mountPath: String? { lock.withLock { mount } }
    public var isReady: Bool { lock.withLock { session != nil && mount != nil } }
    public var tokens: [String] { lock.withLock { Array(drops.keys) } }

    /// Serves a guest connection. Only a suspended mount can inherit handles.
    /// `onClose` runs when this session ends, unless a newer one replaced it.
    public func attach(_ connection: SocketConnection, onClose: (@Sendable (Error) -> Void)? = nil) {
        let current = SessionBox()
        let session = FileSession(
            connection: connection, role: .host,
            onRequest: { [weak self] stream, opcode, body in
                guard let self, let session = current.session,
                      self.lock.withLock({ self.session === session && self.restoringMount == nil }) else {
                    stream.cancel(); return
                }
                Task { await self.serve(stream, opcode, body, session: session) }
            },
            onNotification: { [weak self] opcode, body in
                if let session = current.session { self?.notified(opcode, body, session: session) }
            },
            onClose: { [weak self] error in
                guard let self, let session = current.session,
                      self.replaceSession(with: nil, ending: session) else { return }
                onClose?(error)
            })
        current.session = session
        guard replaceSession(with: session) else { session.close(); return }
        session.start()
    }

    public func detach() {
        _ = replaceSession(with: nil)
    }

    /// End a failed dial without consuming a pending restored mount. If
    /// MOUNTED won the race with the timeout, leave the live session alone.
    public func detachIfUnmounted() -> Bool {
        replaceSession(with: nil, onlyIfUnmounted: true)
    }

    // MARK: Pausing

    /// The VM is about to stay frozen: let go of every Mac file and lock it
    /// holds, as if the guest had closed them, so Mac programs are never kept
    /// waiting on a guest that cannot run. Each handle remembers its file, its
    /// flock and its owners' POSIX locks for `resume`. Requests already running
    /// finish first; requests arriving meanwhile wait for `resume`.
    public func pause() async {
        lock.withLock { paused = true }
        while lock.withLock({ paused && (changingPaths > 0 || handles.values.contains { $0.users > 0 }) }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let (files, owners): ([Int32], [Int32]) = lock.withLock {
            guard paused else { return ([], []) }
            let files = handles.values.compactMap { file -> Int32? in
                defer { file.descriptor = -1 }
                return file.descriptor >= 0 ? file.descriptor : nil
            }
            let owners = lockFiles.values.compactMap { owner -> Int32? in
                defer { owner.descriptor = -1 }
                return owner.descriptor >= 0 ? owner.descriptor : nil
            }
            return (files, owners)
        }
        _ = try? await FileTransferLocalIO.perform {
            owners.forEach(Self.unlockAndClose)
            files.forEach { Darwin.close($0) }
        }
    }

    /// The VM runs again: every handle opens its path again and takes its
    /// locks back without waiting. A handle whose path is now another file,
    /// or whose lock a Mac program took meanwhile, goes stale: its requests
    /// fail with ESTALE until the guest releases it, so a Linux app never
    /// carries on as if it still had a file or lock it lost.
    public func resume() async {
        let (files, owners): ([OpenFile], [(LockKey, OwnerLocks)]) = lock.withLock {
            (handles.values.filter { $0.descriptor < 0 && !$0.stale }, lockFiles.map { ($0.key, $0.value) })
        }
        _ = try? await FileTransferLocalIO.perform { [self] in
            var lost: [LockKey] = []
            for (key, owner) in owners where owner.descriptor < 0 {
                let descriptor = Self.reopen(owner.path, owner.flags, device: key.device, inode: key.inode)
                if descriptor >= 0, owner.ranges.allSatisfy({ range in
                    var request = Self.flock(range.start, range.end, range.type)
                    return fcntl(descriptor, F_OFD_SETLK, &request) == 0
                }) {
                    let keep = lock.withLock {
                        guard lockFiles[key] === owner else { return false }
                        owner.descriptor = descriptor
                        return true
                    }
                    if !keep { Self.unlockAndClose(descriptor) }
                } else {
                    if descriptor >= 0 { Self.unlockAndClose(descriptor) }
                    lost.append(key)
                }
            }
            for file in files {
                var descriptor = Self.reopen(file.path, file.reopenFlags, device: file.device, inode: file.inode)
                if descriptor >= 0, file.flockMode != 0, np_drop_flock(descriptor, file.flockMode | LOCK_NB) != 0 {
                    Darwin.close(descriptor); descriptor = -1
                }
                let keep: Bool = lock.withLock {
                    let ownerLost = lost.contains { $0.device == file.device && $0.inode == file.inode && file.owners.contains($0.owner) }
                    guard descriptor >= 0, !ownerLost, !file.released else {
                        file.stale = descriptor < 0 || ownerLost
                        return false
                    }
                    file.descriptor = descriptor
                    return true
                }
                if !keep, descriptor >= 0 { Darwin.close(descriptor) }
            }
            lock.withLock { for key in lost { lockFiles[key] = nil } }
        }
        lock.withLock { paused = false }
    }

    /// `path` opened again, only if it is still the file with this identity.
    private static func reopen(_ path: String, _ flags: Int32, device: Int32, inode: UInt64) -> Int32 {
        let descriptor = Darwin.open(path, flags | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return -1 }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == device, info.st_ino == inode else { Darwin.close(descriptor); return -1 }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
        return descriptor
    }

    /// O_NOFOLLOW_ANY needs the actual directory path. Foundation may
    /// shorten /private/var to /var, which itself is a symlink.
    private static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Makes a regular file or a folder available to the guest. Returns its
    /// guest URL, or nil when no guest mount is ready or the item is neither.
    public func share(_ url: URL) -> URL? {
        guard url.isFileURL, let mount = mountPath else { return nil }
        let name = url.lastPathComponent
        guard Self.validName(name) else { return nil }
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        guard isDirectory || info.st_mode & S_IFMT == S_IFREG else { return nil }
        // Everything below a folder resolves beneath its real path; nothing
        // inside it is followed out through a symbolic link.
        guard let root = isDirectory ? Self.realPath(url) : url.path else { return nil }
        let token = UUID().uuidString
        let scoped = url.startAccessingSecurityScopedResource()
        let drop = Drop(url: url, name: name, isDirectory: isDirectory, root: root, created: Self.now(), scoped: scoped,
                        staging: stagingRoot.appendingPathComponent(token, isDirectory: true))
        let shared = lock.withLock {
            guard !paused, !stopped, self.mount == mount else { return false }
            drops[token] = drop
            return true
        }
        guard shared else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        return try? RemoteFileURL.make(mount + "/" + token + "/" + name, isDirectory: isDirectory)
    }

    /// Forgets a drop and deletes the files the guest created beside it.
    public func remove(token: String) {
        let removed: (Drop, [OpenFile], [OwnerLocks])? = lock.withLock {
            guard let drop = drops.removeValue(forKey: token) else { return nil }
            let revoked = handles.filter { $0.value.drop === drop }
            for (id, file) in revoked {
                handles[id] = nil
                file.released = true
            }
            // The same inode can also be open through a different grant.
            var keys = Swift.Set(revoked.values.flatMap(\.lockKeys))
            for file in handles.values { keys.subtract(file.lockKeys) }
            return (drop, Array(revoked.values), keys.compactMap { lockFiles.removeValue(forKey: $0) })
        }
        guard let (drop, files, owners) = removed else { return }
        owners.forEach { $0.retire() }
        files.forEach(releaseFile)
        forget(drop)
    }

    public func removeAll() {
        forgetAll(preservingStaging: false)
    }

    private func forgetAll(preservingStaging: Bool) {
        let all: [Drop] = lock.withLock {
            defer { drops.removeAll() }
            return Array(drops.values)
        }
        for drop in all where drop.scoped { drop.url.stopAccessingSecurityScopedResource() }
        if !preservingStaging { try? FileManager.default.removeItem(at: stagingRoot) }
    }

    // MARK: Inventory and reclamation

    /// One drop, as the Storage page lists it.
    public struct DropInfo: Sendable, Equatable {
        public var token: String
        public var name: String
        public var source: URL
        /// Guest handles currently open on the drop's files.
        public var openFiles: Int
        /// When a guest handle last opened or closed (or the drop was made).
        public var lastUsed: Date
        /// Space used by files Linux apps created beside the drop.
        public var stagedBytes: UInt64
    }

    public func inventory() -> [DropInfo] {
        let all: [(String, Drop, Int, Date)] = lock.withLock {
            drops.map { ($0.key, $0.value, $0.value.openFiles, $0.value.lastUsed) }
        }
        return all.map { token, drop, open, used in
            DropInfo(token: token, name: drop.name, source: drop.url, openFiles: open, lastUsed: used,
                     stagedBytes: Self.allocatedBytes(drop.staging))
        }.sorted { $0.lastUsed > $1.lastUsed }
    }

    /// Removes drops nothing has had open for `idleLimit`, then, while files
    /// created beside drops use more than `stagedLimit`, the least recently
    /// used idle ones. A drop a guest program has open is never removed.
    /// Returns the removed tokens.
    @discardableResult
    public func reclaim(idleLimit: TimeInterval, stagedLimit: UInt64, now: Date = Date()) -> [String] {
        var removed: [String] = []
        let items = inventory()
        var staged = items.reduce(UInt64(0)) { $0 + $1.stagedBytes }
        for item in items.sorted(by: { $0.lastUsed < $1.lastUsed }) where item.openFiles == 0 {
            let expired = now.timeIntervalSince(item.lastUsed) >= idleLimit
            guard expired || staged > stagedLimit else { continue }
            if removeIfIdle(item.token, reclaiming: true) {
                removed.append(item.token)
                staged -= min(staged, item.stagedBytes)
            }
        }
        return removed
    }

    /// Removes every drop nothing has open (the Storage page's "Clear").
    @discardableResult
    public func removeIdle() -> [String] {
        inventory().filter { $0.openFiles == 0 }.compactMap { removeIfIdle($0.token) ? $0.token : nil }
    }

    private func removeIfIdle(_ token: String, reclaiming: Bool = false) -> Bool {
        guard let drop: Drop = lock.withLock({
            guard !stopped, !(reclaiming && paused) else { return nil }
            guard let drop = drops[token], drop.openFiles == 0 else { return nil }
            // A draft may be the only remaining copy after losing the Mac
            // grant. Only an explicit removal can discard it.
            if reclaiming, drop.unavailableBookmark != nil, !drop.isDirectory,
               FileManager.default.fileExists(atPath: drop.staging.path) { return nil }
            drops[token] = nil
            return drop
        }) else { return false }
        forget(drop)
        return true
    }

    private static func allocatedBytes(_ directory: URL) -> UInt64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.reduce(UInt64(0)) { total, name in
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0 else { return total }
            return total + UInt64(max(info.st_blocks, 0)) * 512
        }
    }

    private func forget(_ drop: Drop) {
        if drop.scoped { drop.url.stopAccessingSecurityScopedResource() }
        try? FileManager.default.removeItem(at: drop.staging)
    }

    // MARK: Requests

    private func notified(_ opcode: UInt16, _ body: Data, session: FileSession) {
        guard opcode == Notification.mounted, let path = String(data: body, encoding: .utf8),
              path.hasPrefix("/"), !path.contains("\0"), path.utf8.count < 256 else { return }
        let mismatch = lock.withLock {
            guard self.session === session else { return false }
            if let restoringMount, restoringMount != path { return true }
            restoringMount = nil
            mount = path
            lastMount = path
            return false
        }
        // A different Linux user must not inherit the saved grants.
        if mismatch { session.close() }
    }

    private func serve(_ stream: FileSessionStream, _ opcode: UInt16, _ body: Data, session: FileSession) async {
        // Handle I/O already waits in acquire(). Also drain operations that
        // can publish a new handle, change a name or drop a handle. Do not
        // wait for a blocked SETLKW or for DATA from a frozen guest.
        let changesPaths = [Opcode.open, Opcode.create, Opcode.release, Opcode.unlink, Opcode.rename,
                            Opcode.rmdir, Opcode.mkdir, Opcode.symlink].contains(opcode) ||
            (opcode == Opcode.setattr && body.count >= Self.setattrSize &&
                FileSession.decode32(body, at: 0) & Set.handle == 0)
        if changesPaths {
            while !lock.withLock({
                guard !paused else { return false }
                changingPaths += 1
                return true
            }) {
                if stream.isCancelled { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let reply: Reply
        do {
            // Never wait for a frozen guest to drain the response socket.
            defer { if changesPaths { lock.withLock { changingPaths -= 1 } } }
            guard lock.withLock({ self.session === session }) else { return }
            let body = Data(body)
            switch opcode {
            case Opcode.lookup: reply = await lookup(body)
            case Opcode.list: reply = await list(body)
            case Opcode.open: reply = await open(body, session: session)
            case Opcode.read: reply = await read(body)
            case Opcode.release: reply = release(body)
            case Opcode.write: reply = await write(body, stream)
            case Opcode.setattr: reply = await setattr(body)
            case Opcode.create: reply = await create(body, session: session)
            case Opcode.unlink: reply = await unlink(body)
            case Opcode.rename: reply = await rename(body)
            case Opcode.fsync: reply = await fsync(body)
            case Opcode.flush: reply = await flush(body)
            case Opcode.getlk: reply = await getlk(body)
            case Opcode.setlk: reply = await setlk(body, stream)
            case Opcode.rmdir: reply = await removeDirectory(body)
            case Opcode.mkdir: reply = await makeDirectory(body)
            case Opcode.symlink: reply = await makeLink(body)
            case Opcode.readlink: reply = await readLink(body)
            default: reply = .status(Status.einval)
            }
        }
        do {
            switch reply {
            case .status(let status): try await stream.respond(status: status, end: true)
            case .body(let data): try await stream.respond(body: data, end: true)
            case .data(let data):
                try await stream.respond()
                try await stream.send(data, end: true)
            }
        } catch {
            stream.cancel()
        }
    }

    private enum Reply { case status(UInt32), body(Data), data(Data) }
    private struct StatusError: Error { let status: UInt32; init(_ status: UInt32) { self.status = status } }

    /// Runs file system calls off the cooperative pool; errno becomes a status.
    private static func io(_ work: @escaping @Sendable () throws -> Reply) async -> Reply {
        do { return try await FileTransferLocalIO.perform(work) }
        catch let error as StatusError { return .status(error.status) }
        catch { return .status(Status.eio) }
    }
    private static func check(_ result: Int32) throws {
        if result < 0 { throw StatusError(Status.from(errno)) }
    }

    private func resolve(_ token: String, _ name: String) -> Target? {
        guard let drop = lock.withLock({ drops[token] }) else { return nil }
        if drop.unavailableBookmark != nil && (drop.isDirectory || name == drop.name) { return nil }
        if name.isEmpty { return .directory(drop) }
        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        if drop.isDirectory {
            guard components[0] == drop.name else { return nil }
            let rest = components.dropFirst().joined(separator: "/")
            return .inside(drop, rest.isEmpty ? drop.root : drop.root + "/" + rest, top: rest.isEmpty)
        }
        guard components.count == 1 else { return nil }
        if name == drop.name { return lock.withLock({ drop.hidden }) ? nil : .original(drop) }
        let url = drop.staging.appendingPathComponent(name)
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? .staged(drop, url) : nil
    }

    private func lookup(_ body: Data) async -> Reply {
        guard let (token, name) = Self.path(body), let target = resolve(token, name) else { return .status(Status.enoent) }
        guard let path = target.path else { return .body(directoryAttributes(target.drop).encoded()) }
        if case .inside = target { return await Self.io { .body(try Self.anyAttributes(path).encoded()) } }
        return await Self.io { .body(try Self.attributes(path).encoded()) }
    }

    private func list(_ body: Data) async -> Reply {
        guard body.count >= 4 else { return .status(Status.einval) }
        let start = Int(FileSession.decode32(body, at: 0))
        let rest = Data(body.dropFirst(4))
        if rest.isEmpty {
            let all = lock.withLock { drops }.sorted { $0.key < $1.key }
            return .data(all.dropFirst(start).prefix(Self.listPage).reduce(into: Data()) {
                $0.append(Self.entry($1.key, directoryAttributes($1.value)))
            })
        }
        guard let (token, path) = Self.path(rest), let target = resolve(token, path) else { return .status(Status.enoent) }
        let drop = target.drop, hidden = lock.withLock { drop.hidden }
        switch target {
        case .directory where drop.isDirectory:
            guard start == 0, let attributes = try? Self.anyAttributes(drop.root) else { return .data(Data()) }
            return .data(Self.entry(drop.name, attributes))
        case .directory:
            return await Self.io {
                var entries: [Data] = []
                if !hidden, drop.unavailableBookmark == nil, let attributes = try? Self.attributes(drop.url.path) {
                    entries.append(Self.entry(drop.name, attributes))
                }
                let staged = (try? FileManager.default.contentsOfDirectory(atPath: drop.staging.path)) ?? []
                for name in staged.sorted() where Self.validName(name) && name != drop.name {
                    if let attributes = try? Self.attributes(drop.staging.appendingPathComponent(name).path, follow: false) {
                        entries.append(Self.entry(name, attributes))
                    }
                }
                return .data(entries.dropFirst(start).prefix(Self.listPage).reduce(into: Data()) { $0.append($1) })
            }
        case .inside(_, let directory, _):
            return await Self.io { .data(try Self.listDirectory(directory, from: start)) }
        default:
            return .status(20) // ENOTDIR
        }
    }

    /// Entries of a directory in a dropped folder, from position `start`, in
    /// the directory's own order so positions stay stable between pages.
    private static func listDirectory(_ path: String, from start: Int) throws -> Data {
        let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        try check(descriptor)
        guard let directory = fdopendir(descriptor) else { Darwin.close(descriptor); throw StatusError(Status.from(errno)) }
        defer { closedir(directory) }
        var entries = Data(), position = 0, count = 0
        while count < listPage, let item = readdir(directory) {
            let name = withUnsafeBytes(of: item.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != "..", validName(name) else { continue }
            defer { position += 1 }
            guard position >= start else { continue }
            var info = stat()
            guard fstatat(dirfd(directory), name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  let attributes = anyAttributes(info) else { continue }
            entries.append(entry(name, attributes))
            count += 1
        }
        return entries
    }

    private func open(_ body: Data, session: FileSession) async -> Reply {
        guard body.count >= 4, let (token, name) = Self.path(body.dropFirst(4)) else { return .status(Status.einval) }
        guard let target = resolve(token, name) else { return .status(Status.enoent) }
        guard let path = target.path else { return .status(Status.eisdir) }
        var flags = Self.openFlags(FileSession.decode32(body, at: 0))
        if case .inside = target { flags |= O_NOFOLLOW_ANY }
        if case .staged = target { flags |= O_NOFOLLOW }
        return await openFile(path, flags: flags, mode: 0, drop: target.drop, session: session)
    }

    private func create(_ body: Data, session: FileSession) async -> Reply {
        guard body.count >= 8, let (token, name) = Self.path(body.dropFirst(8)), !name.isEmpty else {
            return .status(Status.einval)
        }
        guard let drop = lock.withLock({ drops[token] }) else { return .status(Status.enoent) }
        if drop.unavailableBookmark != nil && (drop.isDirectory || name == drop.name) { return .status(Status.enoent) }
        let linux = FileSession.decode32(body, at: 0)
        let mode = mode_t(FileSession.decode32(body, at: 4) & 0o7777)
        var flags = Self.openFlags(linux) | O_CREAT
        if linux & LinuxOpen.exclusive != 0 { flags |= O_EXCL }
        if drop.isDirectory {
            // Inside a dropped folder, files are created in the Mac folder itself.
            guard case .inside(_, let path, let top)? = resolve(token, name) else { return .status(Status.eperm) }
            if top { return .status(Status.eexist) }
            return await openFile(path, flags: flags | O_NOFOLLOW_ANY, mode: mode, drop: drop, session: session)
        }
        if name == drop.name {
            // The dropped name is the Mac file. While the guest sees it, this is
            // an open; after the guest removed it, the name starts out empty again.
            let hidden = lock.withLock { drop.hidden }
            if hidden { flags = (flags & ~O_EXCL) | O_TRUNC }
            let reply = await openFile(drop.url.path, flags: flags, mode: mode, drop: drop, session: session)
            if case .body = reply { lock.withLock { drop.hidden = false } }
            return reply
        }
        guard Self.validName(name) else { return .status(Status.einval) }
        do { try FileManager.default.createDirectory(at: drop.staging, withIntermediateDirectories: true) }
        catch { return .status(Status.eio) }
        return await openFile(drop.staging.appendingPathComponent(name).path, flags: flags | O_NOFOLLOW, mode: mode, drop: drop, session: session)
    }

    private func openFile(_ path: String, flags: Int32, mode: mode_t, drop: Drop, session: FileSession) async -> Reply {
        let opened: Reply = await Self.io {
            let descriptor = Darwin.open(path, flags | O_CLOEXEC | O_NONBLOCK, mode)
            try Self.check(descriptor)
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                Darwin.close(descriptor); throw StatusError(Status.enoent)
            }
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
            var reply = Attributes.encode64(UInt64(descriptor))
            reply.append(Self.attributes(info).encoded())
            return .body(reply)
        }
        guard case .body(var reply) = opened else { return opened }
        let descriptor = Int32(truncatingIfNeeded: u64(reply, 0))
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { Darwin.close(descriptor); return .status(Status.eio) }
        let handle: UInt64? = lock.withLock {
            // A handle belongs to the session that opened it.
            guard self.session === session, drops[drop.staging.lastPathComponent] === drop,
                  nextHandle < UInt64.max else { return nil }
            let handle = nextHandle; nextHandle += 1
            handles[handle] = OpenFile(descriptor, path: path, flags: flags, device: info.st_dev, inode: info.st_ino, drop: drop)
            drop.openFiles += 1; drop.lastUsed = Date()
            return handle
        }
        guard let handle else { Darwin.close(descriptor); return .status(Status.eio) }
        reply.replaceSubrange(0..<8, with: Attributes.encode64(handle))
        return .body(reply)
    }

    private func read(_ body: Data) async -> Reply {
        guard body.count == 20 else { return .status(Status.einval) }
        let offset = u64(body, 8), length = Int(FileSession.decode32(body, at: 16))
        guard length <= Self.readMaximum, offset <= Self.lockToEnd - UInt64(length) else { return .status(Status.einval) }
        return await using(u64(body, 0)) { file in
            var data = Data(count: length)
            var total = 0
            while total < length {
                let count = data.withUnsafeMutableBytes {
                    pread(file.descriptor, $0.baseAddress! + total, length - total, off_t(offset) + off_t(total))
                }
                if count < 0 { if errno == EINTR { continue }; throw StatusError(Status.from(errno)) }
                if count == 0 { break }
                total += count
            }
            data.count = total
            return .data(data)
        }
    }

    private func write(_ body: Data, _ stream: FileSessionStream) async -> Reply {
        guard body.count == 16 else { return .status(Status.einval) }
        var bytes = Data()
        do {
            while let message = try await stream.receive() {
                bytes.append(message.body)
                guard bytes.count <= Self.readMaximum else { return .status(Status.einval) }
            }
        } catch { return .status(Status.eio) }
        let offset = u64(body, 8), payload = bytes
        guard offset <= Self.lockToEnd - UInt64(payload.count) else { return .status(Status.einval) }
        return await using(u64(body, 0)) { file in
            var total = 0
            while total < payload.count {
                let count = payload.withUnsafeBytes {
                    pwrite(file.descriptor, $0.baseAddress! + total, payload.count - total, off_t(offset) + off_t(total))
                }
                if count < 0 { if errno == EINTR { continue }; throw StatusError(Status.from(errno)) }
                total += count
            }
            return .body(FileSession.encode(UInt32(total)))
        }
    }

    private func setattr(_ body: Data) async -> Reply {
        guard body.count >= Self.setattrSize, let (token, name) = Self.path(body.dropFirst(Self.setattrSize)),
              !name.isEmpty else { return .status(Status.einval) }
        let valid = FileSession.decode32(body, at: 0)
        guard valid & (Set.uid | Set.gid) == 0 else { return .status(Status.eperm) }
        let mode = mode_t(FileSession.decode32(body, at: 4) & 0o7777), size = u64(body, 8)
        let atime = timespec(tv_sec: Int(Int64(bitPattern: u64(body, 16))), tv_nsec: Int(FileSession.decode32(body, at: 24)))
        let mtime = timespec(tv_sec: Int(Int64(bitPattern: u64(body, 28))), tv_nsec: Int(FileSession.decode32(body, at: 36)))
        @Sendable func apply(_ descriptor: Int32) throws -> Reply {
            if valid & Set.size != 0 {
                guard size <= Self.lockToEnd else { throw StatusError(Status.einval) }
                try Self.check(ftruncate(descriptor, off_t(size)))
            }
            if valid & Set.mode != 0 { try Self.check(fchmod(descriptor, mode)) }
            if valid & (Set.atime | Set.mtime | Set.atimeNow | Set.mtimeNow) != 0 {
                func time(_ set: UInt32, _ now: UInt32, _ value: timespec) -> timespec {
                    valid & now != 0 ? timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))
                        : valid & set != 0 ? value : timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
                }
                var times = [time(Set.atime, Set.atimeNow, atime), time(Set.mtime, Set.mtimeNow, mtime)]
                try Self.check(futimens(descriptor, &times))
            }
            var info = stat()
            try Self.check(fstat(descriptor, &info))
            return .body(Self.attributes(info).encoded())
        }
        if valid & Set.handle != 0 { return await using(u64(body, 40)) { try apply($0.descriptor) } }
        guard let target = resolve(token, name), let path = target.path else { return .status(Status.enoent) }
        var noFollow: Int32 = 0
        if case .inside = target { noFollow = O_NOFOLLOW_ANY }
        let options = noFollow
        return await Self.io {
            // Only a size change needs write access; times and mode follow ownership.
            let descriptor = Darwin.open(path, (valid & Set.size != 0 ? O_WRONLY : O_RDONLY) | O_CLOEXEC | O_NONBLOCK | options)
            try Self.check(descriptor)
            defer { Darwin.close(descriptor) }
            return try apply(descriptor)
        }
    }

    private func unlink(_ body: Data) async -> Reply {
        guard let (token, name) = Self.path(body), !name.isEmpty, let target = resolve(token, name) else {
            return .status(Status.enoent)
        }
        switch target {
        case .directory: return .status(Status.eisdir)
        case .inside(_, _, top: true): return .status(Status.ebusy)
        case .inside(_, let path, _):
            return await Self.io { try Self.atParent(path) { try Self.check(unlinkat($0, $1, 0)) }; return .status(0) }
        case .original(let drop):
            // The guest can drop its name for the file, never the Mac file itself.
            lock.withLock { drop.hidden = true }
            return .status(0)
        case .staged(_, let url):
            let path = url.path
            return await Self.io { try Self.check(Darwin.unlink(path)); return .status(0) }
        }
    }

    /// Follow only renames we performed for this guest. Reopen still checks
    /// dev/inode, so a replacement at the destination cannot inherit an fd.
    private func recordRename(_ drop: Drop, from: String, to: String) {
        func renamed(_ path: String) -> String {
            if path == from { return to }
            if drop.isDirectory, path.hasPrefix(from + "/") { return to + path.dropFirst(from.count) }
            return path
        }
        lock.withLock {
            for file in handles.values where file.drop === drop {
                file.path = renamed(file.path)
                for key in file.lockKeys {
                    if let owner = lockFiles[key] { owner.path = renamed(owner.path) }
                }
            }
        }
    }

    private func rename(_ body: Data) async -> Reply {
        guard body.count >= 6 + Self.tokenLength else { return .status(Status.einval) }
        let flags = FileSession.decode32(body, at: 0)
        let oldLength = Int(body[4]) | Int(body[5]) << 8
        guard body.count >= 6 + Self.tokenLength + oldLength,
              let token = String(data: body.subdata(in: 6..<6 + Self.tokenLength), encoding: .ascii),
              let oldName = String(data: body.subdata(in: 6 + Self.tokenLength..<6 + Self.tokenLength + oldLength), encoding: .utf8),
              let newName = String(data: body.subdata(in: 6 + Self.tokenLength + oldLength..<body.count), encoding: .utf8),
              Self.validPath(oldName), Self.validPath(newName) else { return .status(Status.einval) }
        guard flags & RenameFlag.exchange == 0, flags & ~RenameFlag.noReplace == 0 else { return .status(Status.einval) }
        guard let drop = lock.withLock({ drops[token] }) else { return .status(Status.enoent) }
        if drop.isDirectory {
            guard case .inside(_, let from, let fromTop)? = resolve(token, oldName),
                  case .inside(_, let to, let toTop)? = resolve(token, newName) else { return .status(Status.eperm) }
            // The dropped folder itself stays where the Mac has it.
            if fromTop || toTop { return .status(Status.ebusy) }
            let exclusive = flags & RenameFlag.noReplace != 0
            let reply = await Self.io {
                try Self.atParent(from) { fromDirectory, fromName in
                    try Self.atParent(to) { toDirectory, toName in
                        try Self.check(renameatx_np(fromDirectory, fromName, toDirectory, toName,
                                                    exclusive ? UInt32(RENAME_EXCL) : 0))
                    }
                }
                return .status(0)
            }
            if case .status(0) = reply { recordRename(drop, from: from, to: to) }
            return reply
        }
        guard Self.validName(oldName), Self.validName(newName) else { return .status(Status.einval) }
        if newName == drop.name, drop.unavailableBookmark != nil { return .status(Status.enoent) }
        guard let source = resolve(token, oldName) else { return .status(Status.enoent) }
        if oldName == newName { return .status(0) }
        let replacing = resolve(token, newName) != nil
        if replacing && flags & RenameFlag.noReplace != 0 { return .status(Status.eexist) }
        switch source {
        case .directory, .inside: return .status(Status.einval)
        case .staged(_, let url) where newName == drop.name:
            // Saving over the dropped name replaces the Mac file, as a Mac app's
            // safe save would.
            let reply = await Self.io { try Self.replace(drop.url, with: url); return .status(0) }
            if case .status(0) = reply {
                recordRename(drop, from: url.path, to: drop.url.path)
                lock.withLock { drop.hidden = false }
            }
            return reply
        case .staged(_, let url):
            let destination = drop.staging.appendingPathComponent(newName).path, origin = url.path
            let reply = await Self.io { try Self.check(Darwin.rename(origin, destination)); return .status(0) }
            if case .status(0) = reply { recordRename(drop, from: origin, to: destination) }
            return reply
        case .original:
            // Moving the dropped name aside (a backup, say) keeps the Mac file
            // where it is: the guest's new name gets a copy, the old one is gone.
            let destination = drop.staging.appendingPathComponent(newName), origin = drop.url
            let reply = await Self.io {
                try FileManager.default.createDirectory(at: drop.staging, withIntermediateDirectories: true)
                try Self.copy(origin, to: destination)
                return .status(0)
            }
            if case .status(0) = reply { lock.withLock { drop.hidden = true } }
            return reply
        }
    }

    private func fsync(_ body: Data) async -> Reply {
        guard body.count == 8 else { return .status(Status.einval) }
        return await using(u64(body, 0)) { file in
            try Self.check(Darwin.fsync(file.descriptor)); return .status(0)
        }
    }

    private func flush(_ body: Data) async -> Reply {
        guard body.count == 16 else { return .status(Status.einval) }
        let owner = u64(body, 8)
        guard let file = await acquire(u64(body, 0)) else { return .status(Status.ebadf) }
        defer { relinquish(file) }
        let key = LockKey(device: file.device, inode: file.inode, owner: owner)
        // The owner's POSIX locks end, as with close(2), stale handle or not.
        // Unlock explicitly: the descriptor may share its open file with the handle.
        lock.withLock { lockFiles.removeValue(forKey: key) }?.retire()
        return .status(0)
    }

    // MARK: Folders

    /// A path strictly inside a dropped folder (not the folder itself).
    private func inside(_ body: Data) -> String? {
        guard let (token, path) = Self.path(body), case .inside(_, let absolute, top: false)? = resolve(token, path) else {
            return nil
        }
        return absolute
    }

    private func removeDirectory(_ body: Data) async -> Reply {
        if let (token, path) = Self.path(body), case .inside(_, _, top: true)? = resolve(token, path) { return .status(Status.ebusy) }
        guard let path = inside(body) else { return .status(Status.eperm) }
        return await Self.io { try Self.atParent(path) { try Self.check(unlinkat($0, $1, AT_REMOVEDIR)) }; return .status(0) }
    }

    private func makeDirectory(_ body: Data) async -> Reply {
        guard body.count > 4, let path = inside(body.dropFirst(4)) else { return .status(Status.eperm) }
        let mode = mode_t(FileSession.decode32(body, at: 0) & 0o7777)
        return await Self.io {
            try Self.atParent(path) { try Self.check(mkdirat($0, $1, mode)) }
            return .body(try Self.anyAttributes(path).encoded())
        }
    }

    private func makeLink(_ body: Data) async -> Reply {
        guard body.count > 2 else { return .status(Status.einval) }
        let length = Int(body[body.startIndex]) | Int(body[body.startIndex + 1]) << 8
        guard length > 0, length <= Self.pathMaximum, body.count > 2 + length,
              let target = String(data: body.subdata(in: body.startIndex + 2..<body.startIndex + 2 + length), encoding: .utf8),
              !target.contains("\0"), let path = inside(body.dropFirst(2 + length)) else { return .status(Status.eperm) }
        // The link is stored as given; the guest resolves it, the host never follows it.
        return await Self.io {
            try Self.atParent(path) { try Self.check(symlinkat(target, $0, $1)) }
            return .body(try Self.anyAttributes(path).encoded())
        }
    }

    private func readLink(_ body: Data) async -> Reply {
        guard let path = inside(body) else { return .status(Status.einval) }
        return await Self.io {
            var buffer = [CChar](repeating: 0, count: Self.pathMaximum + 1)
            var count = 0
            try Self.atParent(path) { directory, name in
                count = readlinkat(directory, name, &buffer, Self.pathMaximum)
                try Self.check(Int32(count < 0 ? -1 : 0))
            }
            return .data(Data(bytes: buffer, count: count))
        }
    }

    /// Runs `body` with the path's directory (opened without following any
    /// link) and its last component.
    private static func atParent(_ path: String, _ body: (Int32, String) throws -> Void) throws {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent, parent = url.deletingLastPathComponent().path
        let directory = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        try check(directory)
        defer { Darwin.close(directory) }
        try body(directory, name)
    }

    // MARK: Locks

    private struct LockRequest {
        let handle: UInt64, owner: UInt64, start: UInt64, end: UInt64, type: UInt32, flags: UInt32
        init?(_ body: Data) {
            guard body.count == DropFileServer.lockSize else { return nil }
            handle = DropFileServer.u64(body, 0); owner = DropFileServer.u64(body, 8)
            start = DropFileServer.u64(body, 16); end = DropFileServer.u64(body, 24)
            type = FileSession.decode32(body, at: 32); flags = FileSession.decode32(body, at: 36)
            guard type <= LinuxLock.unlock, start <= end, start <= DropFileServer.lockToEnd else { return nil }
        }
        var flock: flock { DropFileServer.flock(start, end, type) }
    }

    private static func flock(_ start: UInt64, _ end: UInt64, _ type: UInt32) -> Darwin.flock {
        Darwin.flock(l_start: off_t(start), l_len: end >= lockToEnd ? 0 : off_t(end - start + 1),
                     l_pid: 0, l_type: Int16(type == LinuxLock.read ? F_RDLCK : type == LinuxLock.write ? F_WRLCK : F_UNLCK),
                     l_whence: Int16(SEEK_SET))
    }

    /// `ranges` after setting `start...end` to `type`, as fcntl(2) does to an
    /// owner's locks: the range replaces whatever it overlaps.
    private static func applying(_ ranges: [LockRange], _ start: UInt64, _ end: UInt64, _ type: UInt32) -> [LockRange] {
        var result: [LockRange] = []
        for range in ranges {
            guard range.end >= start, range.start <= end else { result.append(range); continue }
            if range.start < start { result.append(LockRange(start: range.start, end: start - 1, type: range.type)) }
            if range.end > end { result.append(LockRange(start: end + 1, end: range.end, type: range.type)) }
        }
        if type != LinuxLock.unlock { result.append(LockRange(start: start, end: end, type: type)) }
        return result
    }

    private func getlk(_ body: Data) async -> Reply {
        guard let request = LockRequest(body) else { return .status(Status.einval) }
        // flock(2) has no query; FUSE never asks one, but answer "unlocked".
        if request.flags & LockFlag.flock != 0 { return .body(Self.lockReply(nil, request)) }
        return await using(request.handle) { file in
            let owner = try self.lockDescriptor(file, owner: request.owner, create: false)
            var query = request.flock
            if query.l_type == Int16(F_UNLCK) { query.l_type = Int16(F_WRLCK) }
            if let owner {
                try owner.serial.withLock { try Self.check(fcntl(owner.descriptor, F_OFD_GETLK, &query)) }
            } else {
                try Self.check(fcntl(file.descriptor, F_OFD_GETLK, &query))
            }
            return .body(Self.lockReply(query.l_type == Int16(F_UNLCK) ? nil : query, request))
        }
    }

    private func setlk(_ body: Data, _ stream: FileSessionStream) async -> Reply {
        guard let request = LockRequest(body) else { return .status(Status.einval) }
        let wait = request.flags & LockFlag.wait != 0
        while true {
            let reply = await using(request.handle) { file -> Reply in
                if request.flags & LockFlag.flock != 0 {
                    let operation = request.type == LinuxLock.unlock ? LOCK_UN
                        : (request.type == LinuxLock.read ? LOCK_SH : LOCK_EX) | LOCK_NB
                    try Self.check(np_drop_flock(file.descriptor, operation))
                    self.lock.withLock { file.flockMode = operation & ~LOCK_NB & ~LOCK_UN }
                    return .status(0)
                }
                guard let owner = try self.lockDescriptor(file, owner: request.owner,
                                                          create: request.type != LinuxLock.unlock) else {
                    return .status(0) // nothing locked by this owner
                }
                try owner.serial.withLock {
                    var lock = request.flock
                    try Self.check(fcntl(owner.descriptor, F_OFD_SETLK, &lock))
                    owner.ranges = Self.applying(owner.ranges, request.start, request.end, request.type)
                }
                return .status(0)
            }
            guard wait, case .status(let status) = reply, status == Status.eagain else { return reply }
            // Waiting for a Mac program (or another guest owner) to unlock; the
            // guest cancels the stream if its caller is interrupted.
            if stream.isCancelled { return .status(Status.eintr) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// The owner's own descriptor for `file`'s inode: OFD locks then follow
    /// POSIX ownership (one owner, any number of opens) instead of per-open.
    private func lockDescriptor(_ file: OpenFile, owner: UInt64, create: Bool) throws -> OwnerLocks? {
        let key = LockKey(device: file.device, inode: file.inode, owner: owner)
        if let existing = lock.withLock({ () -> OwnerLocks? in
            guard !file.released, let existing = lockFiles[key] else { return nil }
            if create { file.owners.insert(owner) }
            return existing
        }) { return existing }
        guard create else { return nil }
        // Reopen by path when that is still the same file; otherwise the open
        // file itself (renamed or replaced since) carries the owner's locks.
        let flags = file.accessMode | O_NOFOLLOW
        let path = lock.withLock { file.path }
        var descriptor = Self.reopen(path, flags, device: file.device, inode: file.inode)
        if descriptor < 0 { descriptor = fcntl(file.descriptor, F_DUPFD_CLOEXEC, 0) }
        try Self.check(descriptor)
        let created = OwnerLocks(descriptor, path: path, flags: flags)
        let stored: OwnerLocks? = lock.withLock {
            guard !file.released else { return nil }
            file.owners.insert(owner)
            created.path = file.path
            if let raced = lockFiles[key] { return raced }
            lockFiles[key] = created
            return created
        }
        if stored !== created { Darwin.close(descriptor) }
        guard let stored else { throw StatusError(Status.ebadf) }
        return stored
    }

    private static func lockReply(_ conflict: Darwin.flock?, _ request: LockRequest) -> Data {
        guard let conflict else {
            return encode64(request.start) + encode64(request.end) + FileSession.encode(LinuxLock.unlock) + FileSession.encode(0)
        }
        let start = UInt64(max(conflict.l_start, 0))
        let end = conflict.l_len == 0 ? lockToEnd : start + UInt64(conflict.l_len) - 1
        let type = conflict.l_type == Int16(F_RDLCK) ? LinuxLock.read : LinuxLock.write
        return encode64(start) + encode64(end) + FileSession.encode(type) + FileSession.encode(0)
    }

    // MARK: Handles

    /// The handle's open file, once the VM is not paused.
    private func acquire(_ handle: UInt64) async -> OpenFile? {
        while true {
            let (file, wait): (OpenFile?, Bool) = lock.withLock {
                guard let file = handles[handle] else { return (nil, false) }
                if paused { return (nil, true) }
                file.users += 1
                return (file, false)
            }
            if !wait { return file }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    private func relinquish(_ file: OpenFile) {
        let descriptor: Int32 = lock.withLock {
            file.users -= 1
            return file.released && file.users == 0 ? takeDescriptor(file) : -1
        }
        if descriptor >= 0 { Darwin.close(descriptor) }
    }
    /// The descriptor to close, now owned by the caller. Under `lock`.
    private func takeDescriptor(_ file: OpenFile) -> Int32 {
        defer { file.descriptor = -1 }
        return file.descriptor
    }
    private func using(_ handle: UInt64, _ work: @escaping @Sendable (OpenFile) throws -> Reply) async -> Reply {
        guard let file = await acquire(handle) else { return .status(Status.ebadf) }
        defer { relinquish(file) }
        if lock.withLock({ file.stale }) { return .status(Status.estale) }
        return await Self.io { try work(file) }
    }

    private func release(_ body: Data) -> Reply {
        guard body.count == 8 else { return .status(Status.einval) }
        guard let file: OpenFile = lock.withLock({
            let file = handles.removeValue(forKey: u64(body, 0))
            if let file { file.drop.openFiles -= 1; file.drop.lastUsed = Date() }
            return file
        }) else { return .status(Status.ebadf) }
        releaseFile(file)
        return .status(0)
    }

    private func releaseFile(_ file: OpenFile) {
        let descriptor: Int32 = lock.withLock {
            file.released = true
            return file.users == 0 ? takeDescriptor(file) : -1
        }
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    /// Retire the session and its handles under one lock. A late close
    /// callback must never close files opened on a replacement connection.
    private func replaceSession(with next: FileSession?, ending expected: FileSession? = nil,
                                onlyIfUnmounted: Bool = false) -> Bool {
        let retired: (FileSession?, [OpenFile], [OwnerLocks])? = lock.withLock {
            if onlyIfUnmounted, mount != nil { return nil }
            if let expected, session !== expected { return nil }
            if stopped, next != nil { return nil }
            let previous = session
            session = next
            mount = nil
            // Dial attempts before MOUNTED do not own the saved handles.
            // An explicit detach still releases them. The VM's pause state
            // is independent of whether there is a live socket.
            if restoringMount != nil && (next != nil || expected != nil || onlyIfUnmounted) { return (previous, [], []) }
            defer { handles.removeAll(); lockFiles.removeAll() }
            let now = Date()
            for file in handles.values {
                file.released = true
                file.drop.openFiles -= 1
                file.drop.lastUsed = now
            }
            return (previous, Array(handles.values), Array(lockFiles.values))
        }
        guard let (previous, files, locks) = retired else { return false }
        if expected == nil { previous?.close() }
        locks.forEach { $0.retire() }
        files.forEach(releaseFile)
        return true
    }

    private static func unlockAndClose(_ descriptor: Int32) {
        var everything = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_UNLCK), l_whence: Int16(SEEK_SET))
        _ = fcntl(descriptor, F_OFD_SETLK, &everything)
        Darwin.close(descriptor)
    }

    // MARK: Helpers

    private func directoryAttributes(_ drop: Drop) -> Attributes {
        Attributes(kind: .directory, mode: 0o755, size: 0, modified: drop.created, fileID: 0)
    }

    private static func attributes(_ path: String, follow: Bool = true) throws -> Attributes {
        var info = stat()
        try check(follow ? stat(path, &info) : lstat(path, &info))
        guard info.st_mode & S_IFMT == S_IFREG else { throw StatusError(Status.enoent) }
        return attributes(info)
    }

    /// Any kind of item inside a dropped folder, never following a link.
    private static func anyAttributes(_ path: String) throws -> Attributes {
        var info = stat()
        try check(fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY))
        guard let attributes = anyAttributes(info) else { throw StatusError(Status.enoent) }
        return attributes
    }
    private static func anyAttributes(_ info: stat) -> Attributes? {
        let kind: Attributes.Kind
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .link
        default: return nil // devices, sockets and pipes are not shared
        }
        return Attributes(kind: kind, mode: UInt32(info.st_mode) & 0o7777, size: UInt64(max(info.st_size, 0)),
                          modified: info.st_mtimespec, fileID: UInt64(info.st_ino))
    }

    private static func attributes(_ info: stat) -> Attributes {
        Attributes(kind: .file, mode: UInt32(info.st_mode) & 0o7777, size: UInt64(max(info.st_size, 0)),
                   modified: info.st_mtimespec, fileID: UInt64(info.st_ino))
    }

    /// Replaces the Mac file's contents by `staged`, keeping the Mac file's
    /// name and attributes the way a Mac app's safe save does.
    private static func replace(_ original: URL, with staged: URL) throws {
        var info = stat()
        if stat(original.path, &info) != 0 && errno == ENOENT {
            // Deleted on the Mac meanwhile: the save recreates it.
            try check(Darwin.rename(staged.path, original.path))
            return
        }
        do {
            _ = try FileManager.default.replaceItemAt(original, withItemAt: staged, options: [])
        } catch {
            // Without permission to replace the item, write it in place.
            let input = Darwin.open(staged.path, O_RDONLY | O_CLOEXEC)
            try check(input)
            defer { Darwin.close(input) }
            let output = Darwin.open(original.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
            try check(output)
            defer { Darwin.close(output) }
            try check(fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)))
            _ = Darwin.unlink(staged.path)
        }
    }

    private static func copy(_ source: URL, to destination: URL) throws {
        _ = Darwin.unlink(destination.path)
        if copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA | COPYFILE_STAT)) != 0 {
            throw StatusError(Status.from(errno))
        }
    }

    private static func openFlags(_ linux: UInt32) -> Int32 {
        var flags: Int32
        switch linux & LinuxOpen.accessMode {
        case 1: flags = O_WRONLY
        case 2: flags = O_RDWR
        default: flags = O_RDONLY
        }
        if linux & LinuxOpen.truncate != 0 { flags |= O_TRUNC }
        if linux & LinuxOpen.append != 0 { flags |= O_APPEND }
        return flags
    }

    private static func entry(_ name: String, _ attributes: Attributes) -> Data {
        let bytes = Data(name.utf8)
        var entry = Data([UInt8(bytes.count & 0xff), UInt8(bytes.count >> 8)])
        entry.append(bytes)
        entry.append(attributes.encoded())
        return entry
    }

    /// token + a relative path whose every component is a plain name.
    private static func path(_ body: Data) -> (String, String)? {
        let bytes = Data(body)
        guard bytes.count >= tokenLength, bytes.count - tokenLength <= pathMaximum,
              let token = String(data: bytes.prefix(tokenLength), encoding: .ascii),
              let path = String(data: bytes.dropFirst(tokenLength), encoding: .utf8) else { return nil }
        guard path.isEmpty || path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ validName(String($0)) })
        else { return nil }
        return (token, path)
    }

    static func validPath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= pathMaximum &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { validName(String($0)) }
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= nameMaximum && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\0")
    }

    static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    private func u64(_ data: Data, _ offset: Int) -> UInt64 { Self.u64(data, offset) }
    private static func encode64(_ value: UInt64) -> Data { Attributes.encode64(value) }

    private static func now() -> timespec {
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        return now
    }

    private final class SessionBox: @unchecked Sendable { weak var session: FileSession? }

    /// Wire statuses are Linux errno values.
    public enum Status {
        public static let eperm: UInt32 = 1, enoent: UInt32 = 2, eintr: UInt32 = 4, eio: UInt32 = 5
        public static let ebadf: UInt32 = 9, eagain: UInt32 = 11, eacces: UInt32 = 13, eexist: UInt32 = 17
        public static let ebusy: UInt32 = 16, eisdir: UInt32 = 21, einval: UInt32 = 22, estale: UInt32 = 116
        public static func from(_ code: Int32) -> UInt32 {
            switch code {
            case EPERM: return eperm
            case ENOENT: return enoent
            case EINTR: return eintr
            case EBADF: return ebadf
            case EAGAIN: return eagain
            case EACCES: return eacces
            case EEXIST: return eexist
            case EBUSY: return ebusy
            case EXDEV: return 18
            case ENOTDIR: return 20
            case EISDIR: return eisdir
            case EINVAL: return einval
            case ENFILE: return 23
            case EMFILE: return 24
            case EFBIG: return 27
            case ENOSPC: return 28
            case EROFS: return 30
            case EDEADLK: return 35
            case ENAMETOOLONG: return 36
            case ENOLCK: return 37
            case ENOTEMPTY: return 39
            case ELOOP: return 40
            case ENOTSUP: return 95
            case ESTALE: return 116
            case EDQUOT: return 122
            default: return eio
            }
        }
    }
}

// MARK: - One-shot VM suspension

extension DropFileServer {
    private struct Snapshot: Codable {
        let version: Int
        let mount: String
        let nextHandle: UInt64
        var drops: [String: SavedDrop]
        var handles: [SavedFile]
        var locks: [LockKey: SavedLocks]
    }

    private struct SavedDrop: Codable {
        let name: String, source: String
        let directory: Bool, hidden: Bool
        let seconds: Int, nanoseconds: Int
        let lastUsed: Date
        let bookmark: Data
    }

    private struct SavedFile: Codable {
        let handle: UInt64, token: String
        /// Empty for the original, one name for a staged file, otherwise
        /// relative to the granted folder. Never an independent Mac path.
        let relative: String
        let mode: Int32, append: Bool
        let device: Int32, inode: UInt64
        let stale: Bool, flock: Int32
        let owners: Swift.Set<UInt64>
    }

    private struct SavedLocks: Codable {
        let mode: Int32
        let ranges: [LockRange]
    }

    private static func decodeSnapshot(_ data: Data) throws -> Snapshot {
        let saved = try PropertyListDecoder().decode(Snapshot.self, from: data)
        let corrupt = CocoaError(.fileReadCorruptFile)
        guard saved.version == 1, saved.nextHandle > 0, saved.nextHandle < UInt64.max,
              saved.mount.hasPrefix("/"), !saved.mount.contains("\0"), saved.mount.utf8.count < 256 else { throw corrupt }
        for (token, item) in saved.drops {
            guard UUID(uuidString: token)?.uuidString == token, Self.validName(item.name),
                  item.source.hasPrefix("/"), !item.source.contains("\0"),
                  (0..<1_000_000_000).contains(item.nanoseconds) else { throw corrupt }
        }
        return saved
    }

    /// A stopped VM has no server. The manager must be able to inspect and
    /// revoke saved grants without resolving bookmarks or acquiring locks.
    public static func suspendedInventory(_ data: Data, stagingDirectory: URL) throws -> [DropInfo] {
        let saved = try decodeSnapshot(data)
        try checkStagingDirectory(stagingDirectory)
        var counts: [String: Int] = [:]
        for file in saved.handles { counts[file.token, default: 0] += 1 }
        return try saved.drops.map { token, drop in
            let stage = stagingDirectory.appendingPathComponent(token, isDirectory: true)
            try checkStagingDirectory(stage)
            return DropInfo(token: token, name: drop.name, source: URL(fileURLWithPath: drop.source),
                            openFiles: counts[token, default: 0], lastUsed: drop.lastUsed,
                            stagedBytes: allocatedBytes(stage))
        }.sorted { $0.lastUsed > $1.lastUsed }
    }

    /// The caller commits this data before deleting any revoked staging.
    /// Retain the handle counter even if the last token was removed.
    public static func removingSuspendedDrops(_ tokens: Swift.Set<String>, from data: Data) throws -> Data {
        var saved = try decodeSnapshot(data)
        saved.drops = saved.drops.filter { !tokens.contains($0.key) }
        saved.handles.removeAll { tokens.contains($0.token) }
        var retained = Swift.Set<LockKey>()
        for file in saved.handles {
            for owner in file.owners {
                retained.insert(LockKey(device: file.device, inode: file.inode, owner: owner))
            }
        }
        saved.locks = saved.locks.filter { retained.contains($0.key) }
        return try PropertyListEncoder().encode(saved)
    }

    /// Call after pause, off the main thread. The VM host creates its own
    /// durable grants while the original drag's access is still active.
    /// A failure to save one fails suspension, leaving the live server intact.
    public func suspendedState() throws -> Data? {
        let (entries, snapshot) = try lock.withLock { () throws -> ([(String, Drop, Bool, Date)], Snapshot?) in
            guard !drops.isEmpty || nextHandle != firstHandle else { return ([], nil) }
            guard !stopped, paused, changingPaths == 0, let savedMount = restoringMount ?? lastMount,
                  handles.values.allSatisfy({ $0.descriptor < 0 && $0.users == 0 }),
                  lockFiles.values.allSatisfy({ $0.descriptor < 0 }) else { throw POSIXError(.EBUSY) }
            let entries = drops.map { ($0.key, $0.value, $0.value.hidden, $0.value.lastUsed) }
            let files = handles.compactMap { handle, file -> SavedFile? in
                let drop = file.drop, token = drop.staging.lastPathComponent
                guard drops[token] === drop else { return nil } // manually revoked
                let relative = drop.isDirectory ? String(file.path.dropFirst(drop.root.count + 1))
                    : file.path == drop.url.path ? "" : (file.path as NSString).lastPathComponent
                return SavedFile(handle: handle, token: token, relative: relative,
                                 mode: file.accessMode, append: file.reopenFlags & O_APPEND != 0,
                                 device: file.device, inode: file.inode, stale: file.stale,
                                 flock: file.flockMode, owners: file.owners)
            }
            let locks = lockFiles.compactMapValues { owner in
                owner.ranges.isEmpty ? nil : SavedLocks(mode: owner.flags & O_ACCMODE, ranges: owner.ranges)
            }
            return (entries, Snapshot(version: 1, mount: savedMount, nextHandle: nextHandle,
                                      drops: [:], handles: files, locks: locks))
        }
        guard var snapshot else { return nil }
        for (token, drop, hidden, used) in entries {
            let bookmark = try drop.unavailableBookmark ?? drop.url.bookmarkData(options: .withSecurityScope)
            let path = drop.isDirectory || drop.unavailableBookmark != nil ? drop.root : Self.realPath(drop.url) ?? drop.url.path
            snapshot.drops[token] = SavedDrop(name: drop.name, source: path, directory: drop.isDirectory,
                hidden: hidden, seconds: drop.created.tv_sec, nanoseconds: drop.created.tv_nsec,
                lastUsed: used, bookmark: bookmark)
        }
        return try PropertyListEncoder().encode(snapshot)
    }

    /// Install into a new, disconnected server. This restores no sockets or
    /// descriptors. The normal resume path checks dev/inode and retakes locks
    /// before the platform is allowed to run.
    public func restoreSuspendedState(_ data: Data) throws {
        let saved = try Self.decodeSnapshot(data)
        let corrupt = CocoaError(.fileReadCorruptFile)
        var entries = [String: Drop](), files = [UInt64: OpenFile](), locks = [LockKey: OwnerLocks]()
        var installed = false
        defer {
            if !installed {
                for drop in entries.values where drop.scoped { drop.url.stopAccessingSecurityScopedResource() }
            }
        }
        try Self.checkStagingDirectory(stagingRoot)
        for (token, item) in saved.drops {
            let stage = stagingRoot.appendingPathComponent(token, isDirectory: true)
            try Self.checkStagingDirectory(stage)
            var stale = false
            let granted = try? URL(resolvingBookmarkData: item.bookmark,
                options: [.withSecurityScope, .withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
            // Bookmarks can follow a move. That must not retarget the guest's
            // path. A lost grant is inventory only, never authority to open.
            let source = granted.flatMap { url -> URL? in
                guard url.isFileURL, url.startAccessingSecurityScopedResource() else { return nil }
                var info = stat()
                guard Self.realPath(url) == item.source, lstat(item.source, &info) == 0,
                      info.st_mode & S_IFMT == (item.directory ? S_IFDIR : S_IFREG) else {
                    url.stopAccessingSecurityScopedResource()
                    return nil
                }
                return url
            }
            let url = source ?? URL(fileURLWithPath: item.source, isDirectory: item.directory)
            let drop = Drop(url: url, name: item.name, isDirectory: item.directory, root: item.source,
                            created: timespec(tv_sec: item.seconds, tv_nsec: item.nanoseconds),
                            scoped: source != nil, staging: stage)
            if source == nil { drop.unavailableBookmark = item.bookmark }
            drop.hidden = item.hidden
            drop.lastUsed = item.lastUsed
            entries[token] = drop
        }
        for item in saved.handles {
            guard let drop = entries[item.token], item.handle > 0, item.handle < saved.nextHandle,
                  files[item.handle] == nil, [O_RDONLY, O_WRONLY, O_RDWR].contains(item.mode),
                  [0, LOCK_SH, LOCK_EX].contains(item.flock) else { throw corrupt }
            var flags = item.mode | (item.append ? O_APPEND : 0)
            let path: String
            if drop.isDirectory {
                guard Self.validPath(item.relative) else { throw corrupt }
                path = drop.root + "/" + item.relative
                flags |= O_NOFOLLOW_ANY
            } else if item.relative.isEmpty {
                path = drop.url.path
            } else {
                guard Self.validName(item.relative) else { throw corrupt }
                path = drop.staging.appendingPathComponent(item.relative).path
                flags |= O_NOFOLLOW
            }
            let file = OpenFile(-1, path: path, flags: flags, device: item.device, inode: item.inode, drop: drop)
            let needsGrant = drop.isDirectory || item.relative.isEmpty
            file.stale = item.stale || (needsGrant && drop.unavailableBookmark != nil)
            file.flockMode = item.flock
            file.owners = item.owners
            files[item.handle] = file
            drop.openFiles += 1
            for owner in file.owners where !file.stale {
                let key = LockKey(device: file.device, inode: file.inode, owner: owner)
                guard let record = saved.locks[key], locks[key] == nil else { continue }
                guard [O_RDONLY, O_WRONLY, O_RDWR].contains(record.mode),
                      record.ranges.allSatisfy({ $0.start <= $0.end && $0.start <= Self.lockToEnd &&
                          $0.type <= LinuxLock.write }) else { throw corrupt }
                let owner = OwnerLocks(-1, path: path, flags: record.mode | (drop.isDirectory ? O_NOFOLLOW_ANY : O_NOFOLLOW))
                owner.ranges = record.ranges
                locks[key] = owner
            }
        }
        try lock.withLock {
            guard !stopped, session == nil, drops.isEmpty, handles.isEmpty, nextHandle == firstHandle else {
                throw POSIXError(.EBUSY)
            }
            drops = entries
            handles = files
            lockFiles = locks
            nextHandle = saved.nextHandle
            restoringMount = saved.mount
            paused = true
            installed = true
        }
    }

    private static func checkStagingDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadCorruptFile) }
        } else if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

private extension DropFileServer.Attributes {
    static func u64(_ data: Data, _ offset: Int) -> UInt64 { DropFileServer.u64(data, offset) }
}
