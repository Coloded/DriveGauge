import CryptoKit
import Darwin
import Foundation

private func expect(_ test: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !test() { throw CopyFailure(message) }
}

private func probe(_ volume: URL) throws {
    let parent = try CopyIO.directory(volume.path)
    defer { close(parent) }
    let fs = try CopyIO.disk(parent)
    let type = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    try expect(type == "exfat", "test volume is \(type)")
    let fd = openat(parent, "probe", O_RDWR | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw CopyFailure("probe", errno) }
    let empty = try CopyIO.info(fd).st_ino
    try expect(pwrite(fd, "x", 1, 0) == 1, "probe write")
    let written = try CopyIO.info(fd).st_ino
    try CopyIO.sync(fd)
    let synced = try CopyIO.info(fd).st_ino
    try expect(close(fd) == 0, "probe close")
    guard let closed = try CopyIO.inspect("probe", at: parent) else { throw CopyFailure("probe missing") }
    print("exFAT inode  empty=\(empty) write=\(written) fsync=\(synced) closed=\(closed.st_ino)")
    let taken = volume.appendingPathComponent("taken")
    try Data([1]).write(to: taken, options: .withoutOverwriting)
    let conflict = renameatx_np(parent, "probe", parent, "taken", UInt32(RENAME_EXCL))
    try expect(conflict != 0 && (try Data(contentsOf: taken)) == Data([1]), "RENAME_EXCL clobbered target")
    let renamed = renameatx_np(parent, "probe", parent, "free", UInt32(RENAME_EXCL))
    let code = renamed == 0 ? 0 : errno
    print("exFAT RENAME_EXCL errno=\(code)")
    try expect([0, ENOTSUP, EINVAL, ENOSYS].contains(code), "unexpected rename failure")
}

private final class Transfer: @unchecked Sendable {
    private let lock = NSLock()
    var records: [String: CopyCheckpoint] = [:]
    private var pauseAfterWrite = false
    var bytes: Int64 = 0
    var verified = 0
    var copied = 0
    var workers = 0
    var errors = [String]()

    func scan(_ request: CopyRequest) throws -> CopyPlan {
        try CopyEngine.scan(request, checkpoints: records, stopped: { false }, emit: { _ in })
    }

    func run(_ request: CopyRequest, _ plan: CopyPlan, onCreate: (@Sendable () throws -> Void)? = nil) throws {
        try CopyEngine.run(request, plan: plan, checkpoints: records, stopped: {
            self.lock.withLock { self.pauseAfterWrite && self.bytes > 0 }
        }, emit: { event in
            if case let .checkpoint(value) = event, value.bytes == 0 && !value.completed { try onCreate?() }
            self.lock.withLock {
                switch event {
                case let .workers(count): self.workers = count
                case let .checkpoint(value): self.records[value.key] = value
                case let .progress(_, _, count): self.bytes += count
                case .copied: self.copied += 1
                case let .verified(_, ok): if ok { self.verified += 1 }
                case let .error(message): self.errors.append(message)
                default: break
                }
            }
        })
    }

    func check(_ count: Int) throws {
        try expect(errors.isEmpty, errors.joined(separator: "\n"))
        try expect(copied == count && verified == count, "copied=\(copied) verified=\(verified) expected=\(count)")
    }

    func pause(_ request: CopyRequest) throws {
        pauseAfterWrite = true
        do {
            try run(request, scan(request))
            throw CopyFailure("pause ignored")
        } catch is CancellationError {}
        try check(0)
    }
}

@main
struct CopyExFATSmoke {
    static func main() {
        do { try test(URL(fileURLWithPath: CommandLine.arguments[1])) }
        catch {
            fputs("CopyExFATSmoke failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func test(_ root: URL) throws {
        let out = root.appendingPathComponent("volume")
        try probe(out)
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let empty = source.appendingPathComponent("empty")
        let one = source.appendingPathComponent("one")
        try Data().write(to: empty)
        try Data([9]).write(to: one)
        var request = CopyRequest(sources: [source], destination: out)
        request.options.verify = true
        let first = Transfer()
        let initial = try first.scan(request)
        try expect(initial.summary.directWrite == true, "missing direct write flag")
        try expect(initial.summary.warnings.contains { $0.contains("exFAT") }, "no direct-write warning")
        try first.run(request, initial)
        try first.check(2)
        try expect(try Transfer().scan(request).summary.existingFiles == 2, "repeat did not skip verified files")

        let file = root.appendingPathComponent("video")
        let target = out.appendingPathComponent("video")
        let data = Data(repeating: 91, count: 2 * CopyIO.block + 17)
        try data.write(to: file)
        request.sources = [file]
        request.options.limitMBps = 8
        let paused = Transfer()
        try paused.pause(request)
        guard let record = paused.records[file.path], !record.completed,
              let info = try CopyIO.inspect(target.path) else { throw CopyFailure("no direct checkpoint") }
        try expect(record.bytes > 0 && record.bytes < data.count && record.bytes == info.st_size, "pause offset")
        try expect(record.identity == CopyIdentity(info), "checkpoint retained empty inode")
        try expect(record.digest == Data(SHA256.hash(data: data.prefix(Int(record.bytes)))), "prefix SHA-256")
        let db = root.appendingPathComponent("checkpoint.sqlite")
        try CopyStore(databaseURL: db).saveCheckpoint(record, id: request.id)
        let resumed = Transfer()
        resumed.records = try CopyStore(databaseURL: db).checkpoints(request.id)
        let other = CopyRequest(sources: [file], destination: out)
        let unrelated = try resumed.scan(other)
        try expect(unrelated.summary.partialBytes == 0 && unrelated.summary.blocked != nil, "unrelated resume")
        let rest = try resumed.scan(request)
        try expect(rest.summary.partialBytes == record.bytes && rest.summary.conflicts == 0, "lost partial")
        try resumed.run(request, rest)
        try resumed.check(1)
        try expect(resumed.bytes + record.bytes == data.count, "resume double counted bytes")
        try expect(try Data(contentsOf: target) == data, "resume corrupted target")
        print("exFAT resumed \(record.bytes) + \(resumed.bytes) bytes, SHA-256 OK")

        // A new file appearing after preflight must never be overwritten.
        let race = root.appendingPathComponent("race")
        let foreign = out.appendingPathComponent("race")
        try data.write(to: race)
        request = CopyRequest(sources: [race], destination: out)
        let collision = Transfer()
        let plan = try collision.scan(request)
        try Data([13]).write(to: foreign, options: .withoutOverwriting)
        try collision.run(request, plan)
        try expect(collision.errors.count == 1 && collision.copied == 0, "concurrent create not detected")
        try expect(try Data(contentsOf: foreign) == Data([13]), "concurrent create overwritten")
        try swappedName(root, out, data)
        try legacyCheckpoint(root, out, data)
        try changedPartial(root, out, data)
        try sameVolume(out)
        try protectSidecarName(root, out)
        print("CopyExFATSmoke passed")
    }

    private static func protectSidecarName(_ root: URL, _ out: URL) throws {
        let file = root.appendingPathComponent("reserved.bin")
        let target = out.appendingPathComponent("reserved.bin")
        let protected = out.appendingPathComponent("._reserved.bin")
        let original = Data("Ordinary document under a reserved name".utf8)
        let payload = Data([91, 23])
        try payload.write(to: file)
        var request = CopyRequest(sources: [file], destination: out)
        request.options.verify = true
        let transfer = Transfer()
        let early = try transfer.scan(request)
        try expect(early.summary.blocked == nil, "unexpected initial conflict")
        try original.write(to: protected, options: .withoutOverwriting)
        let blocked = try transfer.scan(request)
        try expect(blocked.summary.blocked != nil, "ignored ._ conflict at preflight")
        // The ordinary file could also appear after the user confirmed the plan.
        try transfer.run(request, early)
        try expect(transfer.errors.count == 1, "missed late ._ conflict")
        try expect(transfer.copied == 0 && !FileManager.default.fileExists(atPath: target.path),
                   "created file despite late ._ conflict")
        try expect(try Data(contentsOf: protected) == original, "overwrote a late ._ file")
        request.options.conflict = .rename
        let retry = Transfer()
        try retry.run(request, retry.scan(request))
        try retry.check(1)
        let renamed = out.appendingPathComponent("reserved (2).bin")
        try expect(try Data(contentsOf: renamed) == payload && Data(contentsOf: protected) == original,
                   "rename did not preserve the ._ file")
    }

    private static func sameVolume(_ volume: URL) throws {
        let source = volume.appendingPathComponent("large")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        var hashes: [String: SHA256.Digest] = [:]
        for index in 0..<2 {
            let name = "file\(index).bin"
            let fd = open(source.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw CopyFailure("create \(name)", errno) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var hash = SHA256()
            for block in 0..<10 {
                let bytes = Data(repeating: UInt8(index * 10 + block + 1), count: 1_048_576)
                try handle.write(contentsOf: bytes)
                hash.update(data: bytes)
            }
            try handle.close()
            hashes[name] = hash.finalize()
        }
        let note = Data("User file, not AppleDouble".utf8)
        try note.write(to: source.appendingPathComponent("._notes"), options: .withoutOverwriting)
        let generated = try FileManager.default.contentsOfDirectory(atPath: source.path)
            .contains { $0 == "._file0.bin" || $0 == "._file1.bin" }
        for threads in [1, 2] {
            let out = volume.appendingPathComponent("workers-\(threads)")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            var request = CopyRequest(sources: [source], destination: out)
            request.options.threads = threads
            request.options.verify = true
            let transfer = Transfer()
            let plan = try transfer.scan(request)
            let summary = plan.summary
            try expect(summary.sameVolume && summary.directWrite == true, "expected same-volume exFAT write")
            try expect(summary.folders == 1 && summary.files == 3 &&
                       summary.bytes == 20 * 1_048_576 + note.count &&
                       Set(plan.items.map(\.name)) == Set(["file0.bin", "file1.bin", "._notes"]),
                       "unexpected large-file plan: \(plan.items.map(\.name))")
            if generated {
                try expect(summary.warnings.contains { $0.contains("AppleDouble") }, "no AppleDouble warning")
            }
            try transfer.run(request, plan)
            try transfer.check(summary.files)
            try expect(transfer.workers == threads && transfer.bytes == summary.bytes, "workers or bytes mismatch")
            let copied = out.appendingPathComponent("large")
            try expect(try Data(contentsOf: copied.appendingPathComponent("._notes")) == note, "lost ._notes")
            for (name, hash) in hashes {
                let result = try Data(contentsOf: copied.appendingPathComponent(name))
                try expect(SHA256.hash(data: result) == hash, "unexpected block contents in \(name)")
            }
            print("exFAT same volume, \(threads) worker(s), 2 x 10 MiB SHA-256 OK")
        }
    }

    private static func swappedName(_ root: URL, _ out: URL, _ data: Data) throws {
        let file = root.appendingPathComponent("swap")
        let target = out.appendingPathComponent("swap")
        let moved = out.appendingPathComponent(UUID().uuidString)
        let foreign = Data(repeating: 47, count: data.count)
        try data.write(to: file)
        let request = CopyRequest(sources: [file], destination: out)
        let transfer = Transfer()
        do {
            try transfer.run(request, transfer.scan(request)) {
                // Simulate a different process moving the open file and reusing its name.
                guard rename(target.path, moved.path) == 0 else { throw CopyFailure("test rename", errno) }
                try foreign.write(to: target, options: .withoutOverwriting)
            }
            throw CopyFailure("accepted a different file of the same size")
        } catch is CopyIdentityError {}
        try expect(transfer.copied == 0 && (try Data(contentsOf: target)) == foreign, "swapped file overwritten")
    }

    private static func legacyCheckpoint(_ root: URL, _ out: URL, _ data: Data) throws {
        let file = root.appendingPathComponent("legacy")
        let target = out.appendingPathComponent("legacy")
        try data.write(to: file)
        var request = CopyRequest(sources: [file], destination: out)
        request.options.verify = true
        let id = UUID()
        let part = out.appendingPathComponent(".drivegauge-\(id.uuidString).partial")
        let prefix = data.prefix(53)
        try prefix.write(to: part, options: .withoutOverwriting)
        guard let source = try CopyIO.inspect(file.path), let partial = try CopyIO.inspect(part.path) else {
            throw CopyFailure("missing legacy fixture")
        }
        let old = CopyCheckpoint(key: file.path, requestID: request.id, source: CopyStamp(source),
                                 target: target.path, temporaryID: id, identity: CopyIdentity(partial),
                                 bytes: Int64(prefix.count), digest: Data(SHA256.hash(data: prefix)), completed: false)
        let transfer = Transfer()
        let encoded = try JSONEncoder().encode(old)
        transfer.records[file.path] = try JSONDecoder().decode(CopyCheckpoint.self, from: encoded)
        let plan = try transfer.scan(request)
        try expect(plan.summary.partialBytes == 0 && plan.summary.warnings.contains { $0.contains(".partial") },
                   "legacy .partial was not identified")
        try transfer.run(request, plan)
        try transfer.check(1)
        try expect(try Data(contentsOf: part) == prefix && Data(contentsOf: target) == data, "legacy data modified")
    }

    private static func changedPartial(_ root: URL, _ out: URL, _ data: Data) throws {
        let file = root.appendingPathComponent("changed.bin")
        let target = out.appendingPathComponent("changed.bin")
        try data.write(to: file)
        var request = CopyRequest(sources: [file], destination: out)
        request.options.limitMBps = 8
        request.options.verify = true
        let paused = Transfer()
        try paused.pause(request)
        let handle = try FileHandle(forWritingTo: target)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        let changed = try Data(contentsOf: target)
        let retry = Transfer()
        retry.records = paused.records
        let blocked = try retry.scan(request)
        try expect(blocked.summary.blocked != nil && blocked.summary.partialBytes == 0, "changed prefix accepted")
        request.options.conflict = .rename
        try retry.run(request, retry.scan(request))
        try retry.check(1)
        let renamed = out.appendingPathComponent("changed (2).bin")
        try expect(try Data(contentsOf: target) == changed && Data(contentsOf: renamed) == data, "rename conflict")
    }
}
