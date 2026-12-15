// One monotonic cursor over the plan. TransferSession serializes access and
// submits only the returned indices. Shrinking the limit never restarts I/O.
struct CopyScheduler {
    private let count: Int
    private let autoCeiling: Int
    private let bytesPerSecondLimit: Double
    private(set) var workers: Int
    private var next = 0
    private var active = 0

    private var window = Window()
    private var previous: Sample?
    private var probing = false
    private var nextProbe = 0.0

    init(count: Int, threads: Int, sameVolume: Bool, limitMBps: Int) {
        self.count = count
        workers = min(count, max(1, min(8, threads)))
        autoCeiling = threads == 0 ? min(count, sameVolume ? 2 : 8) : 0
        bytesPerSecondLimit = Double(max(0, min(10_000, limitMBps))) * 1_000_000
    }

    var singleWorker: Bool { active == 1 && (workers == 1 || next == count) }

    mutating func take(at now: Double) -> Int? {
        guard active < workers, next < count else { return nil }
        if next == 0 { window.start = now }
        active += 1
        defer { next += 1 }
        return next
    }

    mutating func transferred(_ bytes: Int, seconds: Double, at now: Double) -> Int? {
        guard autoCeiling > 1, next < count, active <= workers else { return nil }
        window.bytes += Double(bytes)
        window.blocks += 1
        window.blockSeconds += seconds
        return tune(at: now)
    }

    mutating func finished(seconds: Double, at now: Double) -> Int? {
        active -= 1
        guard autoCeiling > 1, next < count else { return nil }
        // A reduction takes effect as files finish. Exclude the overlap.
        if active >= workers {
            window = Window(start: now)
            return nil
        }
        window.files += 1
        window.fileSeconds += seconds
        return tune(at: now)
    }

    private struct Window {
        var start = 0.0
        var bytes = 0.0, blocks = 0.0, blockSeconds = 0.0
        var files = 0.0, fileSeconds = 0.0
    }

    private struct Sample {
        let byFile: Bool
        let rate: Double
        let latency: Double

        init(_ window: Window, elapsed: Double) {
            // Metadata and sync dominate for tiny and empty files. For longer
            // transfers, use block timings even before the first file finishes.
            byFile = window.files > 0 && window.bytes <= window.files * 65_536
            rate = (byFile ? window.files : window.bytes) / elapsed
            latency = byFile ? window.fileSeconds / window.files : window.blockSeconds / max(1, window.blocks)
        }
    }

    private mutating func tune(at now: Double) -> Int? {
        let elapsed = now - window.start
        guard elapsed >= 0.75 else { return nil }
        let sample = Sample(window, elapsed: elapsed)
        let limited = bytesPerSecondLimit > 0 && window.bytes / elapsed >= bytesPerSecondLimit * 0.9
        window = Window(start: now)

        if let prior = previous, workers > 1, prior.byFile == sample.byFile {
            let slow = sample.rate < prior.rate * (probing ? 1.10 : 0.70)
            let delayed = sample.latency > max(0.10, prior.latency * 2)
            if slow || delayed {
                workers /= 2
                probing = false
                previous = nil
                nextProbe = now + 5
                return workers
            }
        }
        let changedWorkload = previous.map { $0.byFile != sample.byFile } ?? false
        previous = sample
        probing = false
        guard !changedWorkload, !limited, now >= nextProbe,
              workers * 2 <= min(autoCeiling, count - next + active) else { return nil }
        workers *= 2
        probing = true
        return workers
    }
}
