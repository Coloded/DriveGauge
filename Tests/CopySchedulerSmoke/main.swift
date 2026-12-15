import Foundation

private func checkManualLimits() {
    for limit in [1, 2, 4, 8] {
        var queue = CopyScheduler(count: 35, threads: limit, sameVolume: true, limitMBps: 0)
        var issued: [Int] = []
        for done in 0..<35 {
            let now = Double(done)
            while let index = queue.take(at: now) { issued.append(index) }
            precondition(issued.count - done == min(limit, 35 - done))
            precondition(queue.singleWorker == (limit == 1 || done == 34))
            precondition(queue.transferred(1_048_576, seconds: 0.2, at: now) == nil)
            precondition(queue.finished(seconds: 1, at: now + 1) == nil)
        }
        precondition(issued == Array(0..<35) && queue.take(at: 36) == nil)
    }
}

private func checkAdaptation() {
    var queue = CopyScheduler(count: 40, threads: 0, sameVolume: false, limitMBps: 0)
    precondition(queue.take(at: 0) == 0 && queue.take(at: 0) == nil)
    // Speed increases while files are still in flight, then latency spikes.
    for (time, width) in [(1.0, 2), (2.0, 4), (3.0, 8)] {
        precondition(queue.transferred(width * 500_000, seconds: 0.02, at: time) == width)
        for index in (width / 2)..<width { precondition(queue.take(at: time) == index) }
        precondition(queue.take(at: time) == nil)
    }
    precondition(queue.transferred(5_000_000, seconds: 0.4, at: 4) == 4)
    // Already-issued files must drain. Do not steal or resubmit their slots.
    for _ in 0..<4 {
        precondition(queue.finished(seconds: 1, at: 4) == nil)
        precondition(queue.take(at: 4) == nil)
    }
    precondition(queue.finished(seconds: 1, at: 4) == nil)
    precondition(queue.take(at: 4) == 8)

    var local = CopyScheduler(count: 40, threads: 0, sameVolume: true, limitMBps: 0)
    precondition(local.take(at: 0) == 0)
    precondition(local.transferred(1_000_000, seconds: 0.02, at: 1) == 2)
    precondition(local.take(at: 1) == 1)
    precondition(local.transferred(2_000_000, seconds: 0.02, at: 2) == nil && local.workers == 2)
    precondition(local.transferred(1_000_000, seconds: 0.02, at: 3) == 1)
    precondition(local.finished(seconds: 3, at: 3) == nil && local.singleWorker)
    precondition(local.transferred(1_000_000, seconds: 0.02, at: 4) == nil)
    precondition(local.transferred(5_000_000, seconds: 0.02, at: 9) == 2)
    precondition(local.take(at: 9) == 2)
    precondition(local.transferred(1_000_000, seconds: 0.02, at: 10) == 1, "unproductive probe")

    var capped = CopyScheduler(count: 12, threads: 0, sameVolume: false, limitMBps: 10)
    precondition(capped.take(at: 0) == 0)
    precondition(capped.transferred(9_800_000, seconds: 0.1, at: 1) == nil)
    precondition(capped.take(at: 1) == nil)
    var emptyFiles = CopyScheduler(count: 12, threads: 0, sameVolume: true, limitMBps: 0)
    precondition(emptyFiles.take(at: 0) == 0)
    precondition(emptyFiles.finished(seconds: 1, at: 1) == 2)
}

// CopyEvents serializes delivery. Inspect the trace only after the group joins.
private final class Trace: @unchecked Sendable {
    var limits: [Int] = []
    var records: [String: CopyCheckpoint] = [:]
    var copied: Set<String> = []
    var largeOverlap = false
    var verified = 0
    var replace: String?
    var delayFirst = false

    func emit(_ event: CopyEvent) throws {
        switch event {
        case .workers(let count): limits.append(count)
        case .checkpoint(let cp):
            guard records.updateValue(cp, forKey: cp.key) == nil else { return }
            if delayFirst && records.count == 1 { Thread.sleep(forTimeInterval: 0.8) }
            if records.count == 2 && copied.isEmpty { largeOverlap = true }
            if cp.key == replace {
                let part = URL(fileURLWithPath: cp.target).deletingLastPathComponent().appendingPathComponent(cp.name)
                try FileManager.default.moveItem(at: part, to: part.appendingPathExtension("moved"))
                try Data([99]).write(to: part, options: .withoutOverwriting)
            }
        case .copied(let path, _, _): precondition(copied.insert(path).inserted)
        case .verified(_, let matched):
            precondition(matched && copied.count == 3)
            verified += 1
        case .error(let error): preconditionFailure(error)
        default: break
        }
    }
}

private func checkEngine() throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("DriveGauge-Queue-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let files = ["a", "b", "tiny"].map { root.appendingPathComponent($0) }
    for (i, url) in files.enumerated() {
        try Data(repeating: UInt8(i), count: i == 2 ? 31 : Int(CopyEngine.smallFileLimit) + 1).write(to: url)
    }

    for threads in [2, 0] {
        let out = root.appendingPathComponent("out-\(threads)")
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        var request = CopyRequest(sources: files, destination: out)
        request.options.threads = threads
        request.options.verify = true
        request.options.limitMBps = 32
        let plan = try CopyEngine.scan(request, checkpoints: [:], stopped: { false }, emit: { _ in })
        let trace = Trace()
        trace.delayFirst = threads == 0
        let start = ProcessInfo.processInfo.systemUptime
        try CopyEngine.run(request, plan: plan, checkpoints: [:], stopped: { false }) { try trace.emit($0) }
        precondition(trace.copied == Set(trace.records.keys) && trace.verified == 3)
        precondition(trace.limits == (threads == 0 ? [1, 2] : [2]) && trace.largeOverlap)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(elapsed >= Double(plan.summary.bytes) / 32_000_000 * 0.95, "shared speed limit")
    }

    // Break the shorter file's identity during a transfer. The long file
    // must stop with a saved prefix, and the third file must remain queued.
    let out = root.appendingPathComponent("stop")
    try fm.createDirectory(at: out, withIntermediateDirectories: false)
    try Data(repeating: 3, count: CopyIO.block * 2).write(to: files[1])
    var request = CopyRequest(sources: files, destination: out)
    request.options.threads = 2
    request.options.limitMBps = 8
    let plan = try CopyEngine.scan(request, checkpoints: [:], stopped: { false }, emit: { _ in })
    let trace = Trace()
    trace.replace = plan.items[1].path
    do {
        try CopyEngine.run(request, plan: plan, checkpoints: [:], stopped: { false }) { try trace.emit($0) }
        preconditionFailure("identity change ignored")
    } catch is CopyIdentityError {
        precondition(trace.records.count == 2 && trace.copied.isEmpty)
        guard let cp = trace.records[plan.items[0].path] else { preconditionFailure("missing checkpoint") }
        precondition(!cp.completed && cp.bytes > 0 && cp.bytes < cp.source.size)
        let saved = try CopyIO.inspect(out.appendingPathComponent(cp.name).path)
        precondition(saved?.st_size == cp.bytes)
        for item in plan.items { precondition(!fm.fileExists(atPath: item.target)) }
    }
}

@main
struct CopySchedulerSmoke {
    static func main() throws {
        checkManualLimits()
        checkAdaptation()
        try checkEngine()
        print("CopySchedulerSmoke PASS")
    }
}
