import Darwin
import Foundation

private actor Updates {
    private var events: [BenchmarkUpdate] = []
    func add(_ event: BenchmarkUpdate) { events.append(event) }

    func verify(byteCount: Int64) {
        let transfers = events.filter { $0.phase == .writing || $0.phase == .reading }
        let first = transfers.filter { $0.transferredBytes == 0 && $0.elapsedSeconds == 0 }
        precondition(first.count == 16)
        for (index, event) in first.enumerated() {
            precondition(event.phase == (index.isMultiple(of: 2) ? .writing : .reading))
            precondition(event.phaseLimitSeconds == (index < 12 ? nil : 10))
        }
        let final = transfers.filter { $0.progress == 1 && $0.currentMBps > 0 }
        precondition(final.count >= 16)
        precondition(final.allSatisfy { $0.transferredBytes == byteCount && $0.totalBytes == byteCount })
        precondition(events.compactMap(\.completedMetric).count == 4 && events.last?.phase == .finished)
    }
}

@main
struct LocalBenchmarkSmoke {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivegauge-local-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent(".drive-gauge-sentinel.tmp")
        try Data("keep".utf8).write(to: marker, options: .withoutOverwriting)

        try checkCalculations()
        checkUSBLinks()
        try await checkSafety(root)
        try await checkTimedTransfer(root)
        let bytes: Int64 = 8 * 1_048_576 + 4096
        let log = Updates()
        let result = try await BenchmarkEngine.run(at: root, byteCount: bytes, mode: .full) { update in
            await log.add(update)
        }
        await log.verify(byteCount: bytes)
        precondition(result.metrics.map(\.id) == ["seq-q1", "seq-q8", "rnd-q1", "rnd-q32"])
        precondition(result.metrics.map(\.iterations) == [3, 3, 1, 1])
        precondition(result.readMBps == result.metrics.first?.readMBps)
        precondition(result.recommendationWriteMBps == result.metrics.first?.writeMBps)
        precondition(result.metadata?.engine == "local" && result.metadata?.algorithmVersion == 2)
        precondition(result.metadata!.writeSeconds! >= result.metadata!.syncSeconds!)
        for metric in result.metrics {
            precondition(metric.writeBytes == bytes && metric.readBytes == bytes)
            precondition(metric.writeP95ms! > 0 && metric.readP95ms! > 0)
            let count = Double((Int(bytes) + metric.blockSize - 1) / metric.blockSize)
            // Last sequential block has just 4 KiB. Deriving IOPS from block size would undercount it.
            precondition(abs(metric.writeIOPS * Double(bytes) / 1e6 / metric.writeMBps - count) < 1e-6)
            precondition(abs(metric.readIOPS * Double(bytes) / 1e6 / metric.readMBps - count) < 1e-6)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let data = try Data(contentsOf: marker)
        precondition(files == [marker.lastPathComponent] && data == Data("keep".utf8))
        print("Local benchmark smoke: PASS (four profiles, short I/O, P95, timeout, cancellation, integrity)")
    }

    static func checkUSBLinks() {
        var volume = VolumeInfo(id: "test", url: URL(fileURLWithPath: "/"), name: "Test", format: "exFAT",
                                fileSystemType: "exfat", totalBytes: nil, availableBytes: nil, isLocal: true,
                                isInternal: false, isRemovable: false, isReadOnly: false)
        precondition(volume.kind == "Внешний" && volume.usb2Hint == nil)
        let links = [(2, 480, "USB 480 Мбит/с"), (3, 5_000, "USB 5 Гбит/с"),
                     (4, 10_000, "USB 10 Гбит/с"), (5, 20_000, "USB 20 Гбит/с")]
        for (code, speed, label) in links {
            volume.usbLinkMbps = VolumeScanner.usbMbps(deviceSpeed: code)
            precondition(volume.usbLinkMbps == speed && volume.kind == label)
            precondition((volume.usb2Hint != nil) == (speed == 480))
        }
        for unknown in [-1, 0, 1, 6, 480] {
            volume.usbLinkMbps = VolumeScanner.usbMbps(deviceSpeed: unknown)
            precondition(volume.usbLinkMbps == nil && volume.kind == "Внешний" && volume.usb2Hint == nil)
        }
    }

    static func checkCalculations() throws {
        let latencies = (1...20).reversed().map { UInt64($0) * 1_000_000 }
        let sample = LocalSample(bytes: 4096 * 20, seconds: 2, syncSeconds: 1, latenciesNS: latencies)
        precondition(LocalSample.p95ms([sample]) == 19 && sample.iops == 10)
        precondition(LocalSample.p95ms([]) == nil)
        let offsets = BenchmarkEngine.shuffledOffsets(byteCount: 4096 * 64, blockSize: 4096)
        precondition(offsets.sorted() == (0..<64).map { Int64($0) * 4096 })
        precondition(FileSystemCapacity.bytes(blocks: .max, size: 4096) == nil)
        precondition(FileSystemCapacity.bytes(blocks: 0, size: 4096) == 0)
        var empty = statfs()
        empty.f_bsize = 4096
        let actual = try URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        precondition(FileSystemCapacity.available(in: empty, values: actual) == 0)
        empty.f_bavail = 10
        if (actual.volumeAvailableCapacity ?? 0) > 40_960 {
            precondition(FileSystemCapacity.available(in: empty, values: actual) == 40_960)
        }
        var calls: [Int] = []
        try LocalTransfer.exactIO(count: 4096, writing: true) { offset, remaining in
            calls.append(offset)
            precondition(offset + remaining == 4096)
            if calls.count == 1 { errno = EINTR; return -1 }
            return min(remaining, 1500)
        }
        precondition(calls == [0, 0, 1500, 3000])
        do {
            try LocalTransfer.exactIO(count: 10, writing: false) { offset, _ in offset == 0 ? 5 : 0 }
            fatalError("premature EOF accepted")
        } catch BenchmarkError.posix(_, EIO) {}
        do {
            try LocalTransfer.exactIO(count: 10, writing: true) { _, _ in errno = ENOSPC; return -1 }
            fatalError("write error accepted")
        } catch BenchmarkError.posix(_, ENOSPC) {}
    }

    static func checkSafety(_ root: URL) async throws {
        for size: Int64 in [0, -4096, 4097, .max] {
            guard case .invalidSize = BenchmarkEngine.preflightError(at: root, declaredReadOnly: false, byteCount: size)
            else { fatalError("unsafe size accepted") }
        }
        guard case .readOnly = BenchmarkEngine.preflightError(at: root, declaredReadOnly: true, byteCount: 4096)
        else { fatalError("read-only target accepted") }
        for (volume, mount) in [("wrong", nil as String?), (nil as String?, "wrong")] {
            do {
                _ = try await BenchmarkEngine.run(at: root, byteCount: 4096, expectedVolumeID: volume,
                                                  expectedMountID: mount) { _ in }
                fatalError("stale volume accepted")
            } catch BenchmarkError.volumeChanged {}
        }
        let stopped = Task {
            try await BenchmarkEngine.run(at: root, byteCount: 1_048_576) { event in
                if event.phase == .writing {
                    let files = try? FileManager.default.contentsOfDirectory(atPath: root.path)
                    precondition(files == [".drive-gauge-sentinel.tmp"])
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await stopped.value; fatalError("cancelled test completed") }
        catch is CancellationError {}
    }

    static func checkTimedTransfer(_ root: URL) async throws {
        let file = root.appendingPathComponent("timed")
        let fd = open(file.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        precondition(fd >= 0)
        defer { close(fd); unlink(file.path) }
        let profile = BenchmarkEngine.workloads(for: .applications)[0]
        let offsets: [Int64] = [12_288, 0, 4096, 8192]
        let write = try await LocalTransfer(descriptor: fd, byteCount: 16_384, workload: profile,
                                            offsets: offsets, seed: 777, writing: true, randomLimitNS: 0)
            .run(stage: "write") { _ in }
        precondition(write.bytes == 4096 && write.latenciesNS.count == 1)
        func read(seed: UInt64) async throws -> LocalSample {
            try await LocalTransfer(descriptor: fd, byteCount: write.bytes, workload: profile,
                                    offsets: [12_288], seed: seed, writing: false)
                .run(stage: "read") { update in
                    if update.progress == 1 { try? await Task.sleep(nanoseconds: 50_000_000) }
                }
        }
        let begin = DispatchTime.now().uptimeNanoseconds
        let valid = try await read(seed: 777)
        let total = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e9
        precondition(valid.bytes == write.bytes && total - valid.seconds >= 0.045)
        do { _ = try await read(seed: 778); fatalError("invalid tag accepted") }
        catch BenchmarkError.invalidData {}
    }
}
