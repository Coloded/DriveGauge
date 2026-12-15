import Foundation
import Darwin

private struct TestFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw TestFailure(message) }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    var records: [String: CopyCheckpoint] = [:]
    var copied = 0, verified = 0, finished = 0
    var delta: Int64 = 0
    var errors = [String]()
    var stopAfter: Int64 = .max
    var onCreation: ((CopyCheckpoint) throws -> Void)?
    var onCopied: (() throws -> Void)?
    var crashDuringWrite = false
    var stopDuringSync = false
    var syncs = 0

    func stopped() -> Bool { lock.withLock { delta >= stopAfter || (stopDuringSync && syncs > 0) } }
    func emit(_ event: CopyEvent) throws {
        try lock.withLock {
            switch event {
            case .stage(_, .syncing): syncs += 1
            case let .checkpoint(value):
                records[value.key] = value
                if !value.completed && value.bytes == 0 { try onCreation?(value) }
            case let .progress(_, _, bytes):
                delta += bytes
                if crashDuringWrite && bytes > 0 { throw TestFailure("simulated worker exit") }
            case .copied:
                copied += 1
                try onCopied?()
            case let .verified(_, ok): if ok { verified += 1 }
            case .verificationFinished: finished += 1
            case let .error(message): errors.append(message)
            default: break
            }
        }
    }

    func scan(_ request: CopyRequest) throws -> CopyPlan {
        try CopyEngine.scan(request, checkpoints: records,
                            stopped: { self.stopped() }, emit: { try self.emit($0) })
    }

    func run(_ request: CopyRequest, plan: CopyPlan) throws {
        try CopyEngine.run(request, plan: plan, checkpoints: records,
                           stopped: { self.stopped() }, emit: { try self.emit($0) })
    }
}

@main
struct CopyEngineSmoke {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DriveGauge-Copy-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let out = root.appendingPathComponent("out")
        let to = out.appendingPathComponent("source")
        let nested = source.appendingPathComponent("folder")
        for dir in [source, out, nested, nested.appendingPathComponent("empty")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let note = nested.appendingPathComponent("Фото 01.jpg")
        let peer = to.appendingPathComponent("folder/Фото 01.jpg")
        let original = Data(repeating: 13, count: 1137)
        try original.write(to: note)
        let epoch = Date(timeIntervalSince1970: 1_701_234_567)
        try fm.setAttributes([.modificationDate: epoch], ofItemAtPath: note.path)
        try Data().write(to: source.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: out)
        for i in 1...8 { try Data([UInt8(i)]).write(to: source.appendingPathComponent("item\(i)")) }

        var request = CopyRequest(sources: [source], destination: out)
        request.options.threads = 4
        request.options.verify = true
        let first = Log()
        let plan = try first.scan(request)
        try expect(plan.summary.blocked == nil, "preflight")
        try expect(plan.summary.files == 10 && plan.summary.folders == 3, "tree totals")
        try expect(plan.summary.warnings.contains { $0.contains("Ссылка") }, "symlink warning")
        try expect(!fm.fileExists(atPath: to.path), "preflight wrote data")
        try first.run(request, plan: plan)
        try expect(first.errors.isEmpty, first.errors.joined())
        try expect(first.copied == 10 && first.verified == 10 && first.finished == 1, "SHA phase")
        try expect(first.delta == plan.summary.bytes, "incorrect progress")
        try expect(try Data(contentsOf: peer) == original && Data(contentsOf: note) == original, "content")
        try expect(!fm.fileExists(atPath: to.appendingPathComponent("link").path), "symlink copied")
        let attrs = try fm.attributesOfItem(atPath: peer.path)
        try expect(attrs[.modificationDate] as? Date == epoch, "date not preserved")
        try expect(try Log().scan(request).summary.existingFiles == 10, "skip verified")

        let other = Data(repeating: 42, count: original.count)
        try other.write(to: peer)
        let conflict = try Log().scan(request)
        try expect(conflict.summary.conflicts == 1 && conflict.summary.blocked != nil, "conflict")
        request.options.conflict = .skip
        try expect(try Log().scan(request).summary.skippedFiles == 1, "skip conflict")
        request.options.conflict = .rename
        let rename = Log()
        try rename.run(request, plan: rename.scan(request))
        try expect(rename.copied == 1 && rename.verified == 1, "rename")
        try expect(try Data(contentsOf: peer) == other, "overwrote previous")
        try expect(try Data(contentsOf: to.appendingPathComponent("folder/Фото 01 (2).jpg")) == original, "new name")
        do {
            _ = try Log().scan(CopyRequest(sources: [source], destination: nested))
            throw TestFailure("recursive destination allowed")
        } catch is CopyFailure {}
        for object in [source, note] {
            let same = CopyRequest(sources: [object], destination: object.deletingLastPathComponent())
            do {
                _ = try Log().scan(same)
                throw TestFailure("copy into self allowed")
            } catch is CopyFailure {}
        }
        let aliasDir = root.appendingPathComponent("aliases")
        try fm.createDirectory(at: aliasDir, withIntermediateDirectories: false)
        try fm.linkItem(at: note, to: aliasDir.appendingPathComponent(note.lastPathComponent))
        do {
            _ = try Log().scan(CopyRequest(sources: [note], destination: aliasDir))
            throw TestFailure("hard link accepted")
        } catch is CopyFailure {}

        let file = root.appendingPathComponent("video")
        let target = out.appendingPathComponent("video")
        let big = Data(repeating: 73, count: 2 * 1_048_576 + 31)
        try big.write(to: file)
        var single = CopyRequest(sources: [file], destination: out)
        single.options.limitMBps = 8
        single.options.verify = true
        let pause = Log()
        pause.stopAfter = 1
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try pause.run(single, plan: pause.scan(single))
            throw TestFailure("pause ignored")
        } catch is CancellationError {}
        try expect(ProcessInfo.processInfo.systemUptime - start > 0.1, "speed limit")
        let saved = try JSONEncoder().encode(pause.records)
        let resume = Log()
        resume.records = try JSONDecoder().decode([String: CopyCheckpoint].self, from: saved)
        let rest = try resume.scan(single)
        try expect(rest.summary.partialBytes == pause.delta && pause.delta > 0, "missing partial bytes")
        try expect(!fm.fileExists(atPath: target.path), "partial exposed as complete")
        let independent = try Log().scan(CopyRequest(sources: [file], destination: out))
        try expect(independent.summary.partialBytes == 0, "resumed unrelated task")
        try resume.run(single, plan: rest)
        try expect(resume.errors.isEmpty && resume.verified == 1, "resume verification")
        try expect(resume.delta + pause.delta == big.count, "double counted")
        try expect(try Data(contentsOf: target) == big, "resumed contents")

        let syncing = root.appendingPathComponent("stop-at-fsync")
        try big.write(to: syncing)
        single = CopyRequest(sources: [syncing], destination: out)
        let onSync = Log()
        onSync.stopDuringSync = true
        do {
            try onSync.run(single, plan: onSync.scan(single))
            throw TestFailure("pause at final sync ignored")
        } catch is CancellationError {}
        try expect(onSync.syncs == 1 && onSync.records.values.first?.bytes == Int64(big.count),
                   "redundant flush or missing checkpoint at pause")
        let afterSync = Log()
        afterSync.records = onSync.records
        try afterSync.run(single, plan: afterSync.scan(single))
        try expect(afterSync.delta == 0 && afterSync.copied == 1, "full checkpoint rewritten")

        var sync = CopySyncPolicy(offset: 0, now: 0)
        try expect(!sync.due(offset: 1, now: 3) && sync.due(offset: 1, now: 12), "early checkpoint")
        sync.record(offset: 1, started: 12, finished: 17)
        try expect(!sync.due(offset: 2, now: 30) && sync.due(offset: 2, now: 67), "slow sync not amortized")
        try expect(!sync.due(offset: 600_000_000, now: 20) && sync.due(offset: 600_000_000, now: 22),
                   "byte checkpoint cooldown")

        let second = root.appendingPathComponent("changed")
        try big.write(to: second)
        single = CopyRequest(sources: [second], destination: out)
        single.options.limitMBps = 8
        let altered = Log()
        altered.stopAfter = 1
        do {
            try altered.run(single, plan: altered.scan(single))
            throw TestFailure("pause ignored")
        } catch is CancellationError {}
        guard let record = altered.records.values.first else { throw TestFailure("no checkpoint") }
        let partial = out.appendingPathComponent(record.name)
        let handle = try FileHandle(forWritingTo: partial)
        try handle.write(contentsOf: Data([0, 0]))
        try handle.close()
        let rejected = Log()
        rejected.records = altered.records
        let clean = try rejected.scan(single)
        try expect(clean.summary.partialBytes == 0, "corrupt prefix reused")
        try rejected.run(single, plan: clean)
        try expect(try Data(contentsOf: partial).starts(with: [0, 0]), "corrupt partial was touched")
        try expect(try Data(contentsOf: out.appendingPathComponent("changed")) == big, "clean restart")

        let race = root.appendingPathComponent("race")
        let foreign = out.appendingPathComponent("race")
        try original.write(to: race)
        single = CopyRequest(sources: [race], destination: out)
        let collision = Log()
        collision.onCreation = { _ in try other.write(to: foreign, options: .withoutOverwriting) }
        try collision.run(single, plan: collision.scan(single))
        try expect(collision.copied == 0 && collision.errors.count == 1, "race not detected")
        try expect(try Data(contentsOf: foreign) == other && Data(contentsOf: race) == original, "race overwritten")
        let swap = root.appendingPathComponent("swap")
        try original.write(to: swap)
        single = CopyRequest(sources: [swap], destination: out)
        let replaced = Log()
        replaced.onCreation = { value in
            let temp = out.appendingPathComponent(value.name)
            try fm.moveItem(at: temp, to: root.appendingPathComponent("own"))
            try fm.createSymbolicLink(at: temp, withDestinationURL: foreign)
        }
        do {
            try replaced.run(single, plan: replaced.scan(single))
            throw TestFailure("temp replacement did not halt the task")
        } catch is CopyIdentityError {}
        try expect(replaced.copied == 0, "temp replacement")
        try expect(try Data(contentsOf: foreign) == other, "foreign overwritten")

        let changedSource = root.appendingPathComponent("source-mutation")
        try original.write(to: changedSource)
        single = CopyRequest(sources: [changedSource], destination: out)
        let mutable = Log()
        mutable.onCreation = { _ in
            try other.write(to: changedSource, options: .atomic)
        }
        try mutable.run(single, plan: mutable.scan(single))
        try expect(mutable.copied == 0 && mutable.errors.count == 1, "source changed during copy")
        try expect(!fm.fileExists(atPath: out.appendingPathComponent("source-mutation").path), "stale file published")

        for code in [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS] {
            let error = CopyIO.publishError(code, parent: out.path, name: "test.partial", target: "test")
            try expect(error is CopyPublishError && error.localizedDescription.contains("test.partial"),
                       "unsupported exclusive rename must stop the task")
        }
        let interrupted = root.appendingPathComponent("interrupted")
        try big.write(to: interrupted)
        single = CopyRequest(sources: [interrupted], destination: out)
        single.options.limitMBps = 8
        let crash = Log()
        crash.crashDuringWrite = true
        do {
            try crash.run(single, plan: crash.scan(single))
            throw TestFailure("failure ignored")
        } catch let error as TestFailure {
            try expect(error.errorDescription == "simulated worker exit", "unexpected error")
        }
        let recovery = Log()
        recovery.records = crash.records
        let pending = try recovery.scan(single)
        try expect(pending.summary.partialBytes > 0 && recovery.records.values.first?.bytes == 0,
                   "lost unsaved but verifiable suffix after worker exit")
        try recovery.run(single, plan: pending)
        try expect(try Data(contentsOf: out.appendingPathComponent("interrupted")) == big, "crash recovery")
        print("CopyEngineSmoke PASS")
    }
}
