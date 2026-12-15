import Darwin
import Foundation
import NetworkBenchmarkProtocol

struct LocalSample {
    let bytes: Int64
    let seconds: Double
    let syncSeconds: Double
    let latenciesNS: [UInt64]

    var mbps: Double { Double(bytes) / 1_000_000 / seconds }
    var iops: Double { Double(latenciesNS.count) / seconds }

    static func p95ms(_ samples: [LocalSample]) -> Double? {
        let times = samples.flatMap(\.latenciesNS).sorted()
        guard !times.isEmpty else { return nil }
        return Double(times[(times.count * 95 + 99) / 100 - 1]) / 1_000_000
    }
}

// One phase owns the descriptor until all workers have returned. Only the
// dispatch index, counters and timing data are shared, never the I/O buffers.
final class LocalTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private let offsets: [Int64]?
    private let blockSize: Int
    private let operationCount: Int
    private let depth: Int
    private let bytes: Int64
    private let seed: UInt64
    private let writing: Bool
    private let limitNS: UInt64?
    private var next = 0
    private var completed: Int64 = 0
    private var started: UInt64 = 0
    private var lastCompletion: UInt64 = 0
    private var syncing = false
    private var failure: Error?
    private var latencies: [UInt64] = []

    init(descriptor: Int32, byteCount: Int64, workload: Workload, offsets: [Int64]?,
         seed: UInt64, writing: Bool, randomLimitNS: UInt64 = 10_000_000_000) {
        self.descriptor = descriptor
        self.offsets = offsets
        self.seed = seed
        self.writing = writing
        blockSize = workload.blockSize
        bytes = byteCount
        operationCount = (Int(byteCount) + blockSize - 1) / blockSize
        depth = min(workload.queueDepth, operationCount)
        limitNS = workload.random ? randomLimitNS : nil
        latencies.reserveCapacity(operationCount)
    }

    private func take() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil, next < operationCount else { return nil }
        if next == 0 {
            started = DispatchTime.now().uptimeNanoseconds
            lastCompletion = started
        } else if let limitNS, DispatchTime.now().uptimeNanoseconds - started >= limitNS {
            return nil
        }
        defer { next += 1 }
        return next
    }

    private func finish(_ length: Int, from start: UInt64, to end: UInt64) {
        lock.lock()
        completed += Int64(length)
        lastCompletion = max(lastCompletion, end)
        latencies.append(end - start)
        lock.unlock()
    }

    private func fail(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    // One logical request can require multiple system calls. A zero return
    // before the end of the range is an error, even when errno was zero.
    static func exactIO(count: Int, writing: Bool, perform: (Int, Int) -> Int) throws {
        var done = 0
        while done < count {
            let transferred = perform(done, count - done)
            if transferred < 0 && errno == EINTR { continue }
            guard transferred > 0 else {
                let code = transferred == 0 ? EIO : errno
                throw BenchmarkError.posix(operation: writing ? "Ошибка записи" : "Ошибка чтения", code: code)
            }
            done += transferred
        }
    }

    private func worker(_ buffer: UnsafeMutableRawPointer) throws {
        while let index = take() {
            let logical = index * blockSize
            let offset = offsets?[index] ?? Int64(logical)
            let count = min(blockSize, Int(bytes) - logical)
            // Change the first word of each page, even within a 1 MiB request.
            let stamp = seed ^ UInt64(offset)
            if writing {
                for page in stride(from: 0, to: count, by: 4096) {
                    buffer.storeBytes(of: stamp ^ UInt64(page), toByteOffset: page, as: UInt64.self)
                }
            }
            let start = DispatchTime.now().uptimeNanoseconds
            try Self.exactIO(count: count, writing: writing) { done, remaining in
                let address = buffer.advanced(by: done)
                let position = offset + Int64(done)
                return writing ? pwrite(descriptor, address, remaining, position)
                               : pread(descriptor, address, remaining, position)
            }
            let end = DispatchTime.now().uptimeNanoseconds
            if !writing {
                for page in stride(from: 0, to: count, by: 4096) {
                    guard buffer.load(fromByteOffset: page, as: UInt64.self) == stamp ^ UInt64(page) else {
                        throw BenchmarkError.invalidData
                    }
                }
            }
            finish(count, from: start, to: end)
        }
    }

    private func perform() throws -> LocalSample {
        // Prepare entropy before timing. A worker refills its own slot without
        // waiting for the slowest request in a batch.
        if depth == 1 {
            runWorker()
        } else {
            // Blocking system calls need their own threads. dispatch_apply
            // can otherwise cap a QD32 workload at the number of CPU cores.
            let ready = DispatchGroup()
            let joined = DispatchGroup()
            for _ in 0..<depth { ready.enter() }
            for _ in 0..<depth {
                joined.enter()
                Thread.detachNewThread {
                    defer { joined.leave() }
                    self.runWorker(startGate: ready)
                }
            }
            joined.wait()
        }

        lock.lock()
        let error = failure
        syncing = writing && error == nil
        lock.unlock()
        if let error { throw error }
        let syncStart = DispatchTime.now().uptimeNanoseconds
        if writing {
            while fsync(descriptor) != 0 {
                if errno == EINTR { continue }
                throw BenchmarkError.posix(operation: "Синхронизация файла", code: errno)
            }
        }
        let syncSeconds = writing ? Double(DispatchTime.now().uptimeNanoseconds - syncStart) / 1e9 : 0
        let seconds = Double(lastCompletion - started) / 1e9 + syncSeconds
        return LocalSample(bytes: completed, seconds: max(seconds, 1e-9),
                           syncSeconds: syncSeconds, latenciesNS: latencies)
    }

    private func runWorker(startGate: DispatchGroup? = nil) {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 16384)
        defer { buffer.deallocate() }
        if writing { arc4random_buf(buffer, blockSize) }
        else { buffer.initializeMemory(as: UInt8.self, repeating: 0, count: blockSize) }
        startGate?.leave()
        startGate?.wait()
        do { try worker(buffer) }
        catch { fail(error) }
    }

    private func snapshot() -> (elapsed: Double, idle: Double, bytes: Int64, sync: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard started != 0, failure == nil else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        return (Double(now - started) / 1e9, Double(now - lastCompletion) / 1e9, completed, syncing)
    }

    private func update(stage: String, speed: Double, count: Int64, elapsed: Double,
                        idle: Double = 0, finished: Bool = false, synchronizing: Bool = false) -> BenchmarkUpdate {
        let limit = limitNS.map { Double($0) / 1e9 }
        let timeFraction = limit.flatMap { $0 > 0 ? elapsed / $0 : nil } ?? 0
        return .init(phase: writing ? .writing : .reading, currentMBps: speed,
                     progress: finished ? 1 : min(1, max(timeFraction, Double(count) / Double(bytes))),
                     transferredBytes: count, totalBytes: bytes, elapsedSeconds: elapsed, idleSeconds: idle,
                     stage: stage, completedMetric: nil, phaseLimitSeconds: limit, synchronizing: synchronizing)
    }

    func run(stage: String, reporter: @escaping BenchmarkEngine.Reporter) async throws -> LocalSample {
        try Task.checkCancellation()
        await reporter(update(stage: stage, speed: 0, count: 0, elapsed: 0))
        try Task.checkCancellation()
        let sampler = Task {
            var window = ThroughputWindow()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
                guard let point = snapshot() else { continue }
                let speed = window.measure(bytes: point.bytes, seconds: point.elapsed).current
                await reporter(update(stage: point.sync ? stage + " · Синхронизация файла" : stage,
                                      speed: point.sync || point.idle >= 0.5 ? 0 : speed,
                                      count: point.bytes, elapsed: point.elapsed, idle: point.idle,
                                      synchronizing: point.sync))
            }
        }
        let result: Result<LocalSample, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result { try self.perform() })
                }
            }
        } onCancel: { self.fail(CancellationError()) }
        sampler.cancel()
        await sampler.value
        try Task.checkCancellation()
        let sample = try result.get()
        await reporter(update(stage: stage, speed: sample.mbps, count: sample.bytes,
                              elapsed: sample.seconds, finished: true))
        return sample
    }
}
