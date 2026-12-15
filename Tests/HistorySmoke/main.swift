import CSQLite
import Foundation

@main
struct HistorySmoke {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivegauge-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("History.sqlite")
        try seedLegacyRow(in: databaseURL)

        let volume = VolumeInfo(
            id: "local", url: directory, name: "Disk", format: "APFS", fileSystemType: "apfs",
            totalBytes: nil, availableBytes: nil, isLocal: true, isInternal: true,
            isRemovable: false, isReadOnly: false
        )
        let metric = BenchmarkMetric(
            id: "rnd-q1", title: "Random", writeMBps: 4, readMBps: 8,
            writeIOPS: 976.5625, readIOPS: 1953.125, blockSize: 4096, queueDepth: 1,
            iterations: 1, writeP95ms: 1.125, readP95ms: 0.656,
            writeBytes: 40_001_536, readBytes: 32_768_000
        )
        let result = BenchmarkResult(
            writeMBps: metric.writeMBps, readMBps: metric.readMBps, metrics: [metric],
            recommendationWriteMBps: nil, recommendationReadMBps: nil,
            metadata: .init(engine: "local", fileSystem: "apfs", testedBytes: metric.readBytes,
                            writeSeconds: 10, syncSeconds: 0.125, readSeconds: 4.096,
                            adaptive: false, algorithmVersion: 2)
        )
        let id = try BenchmarkStore(databaseURL: databaseURL).save(
            volume: volume, mode: .applications, size: .accurate, result: result
        )

        let reopened = try BenchmarkStore(databaseURL: databaseURL)
        let legacy = try reopened.history(volumeID: "legacy")
        precondition(legacy.count == 1 && legacy[0].result.metadata == nil)
        precondition(legacy[0].result.metrics.first?.writeP95ms == nil)
        precondition(legacy[0].result.metrics.first?.writeMBps == 10)
        let saved = try reopened.history(volumeID: volume.id)
        precondition(saved.count == 1 && saved[0].id == id)
        precondition(saved[0].size == .accurate && saved[0].mode == .applications)
        let restored = saved[0].result
        precondition(restored.metadata?.algorithmVersion == 2 && restored.metadata?.engine == "local")
        precondition(restored.metadata?.testedBytes == metric.readBytes && restored.metadata?.syncSeconds == 0.125)
        precondition(restored.metrics.first?.writeP95ms == metric.writeP95ms)
        precondition(restored.metrics.first?.readP95ms == metric.readP95ms)
        precondition(restored.metrics.first?.writeBytes == metric.writeBytes)
        precondition(restored.metrics.first?.readBytes == metric.readBytes)

        // Identical timestamps still need a deterministic order across page boundaries.
        let timestamp = Date(timeIntervalSince1970: 1)
        for _ in 1...200 {
            try reopened.save(volume: volume, mode: .standard, size: .quick, result: result, date: timestamp)
        }
        let count = try reopened.count(volumeID: volume.id)
        let first = try reopened.history(volumeID: volume.id)
        let last = try reopened.history(volumeID: volume.id, offset: first.count)
        precondition(count == 201 && first.count == 200 && last.count == 1)
        precondition(first.first?.id == id && last.first?.id == id + 1)
        precondition(Set((first + last).map(\.id)).count == count)

        for maximum in SpeedScale.maximums {
            let scale = SpeedScale(speed: maximum * 0.8)
            let ticks = (0...8).map(scale.tick)
            precondition(Set(ticks).count == 9 && Double(ticks[8]) == maximum)
        }
        precondition(SpeedDisplay.make(0.003).value == "0.003")
        precondition(SpeedDisplay.make(0.0002).value == "<0.001")
        precondition(SpeedDisplay.make(0).value == "0.0")
        precondition(VideoThroughput(megabytesPerSecond: 100).megabitsPerSecond == 640)
        precondition(VideoThroughput(megabytesPerSecond: 0.1).example == nil)
        precondition(VideoThroughput(megabytesPerSecond: 15.625).example == "4K при 100 Мбит/с")
        print("History and scale smoke: PASS")
    }

    private static func seedLegacyRow(in url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw BenchmarkStoreError.sqlite("open") }
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE benchmark_tests (
                id INTEGER PRIMARY KEY AUTOINCREMENT, volume_id TEXT NOT NULL,
                volume_name TEXT NOT NULL, created_at REAL NOT NULL, mode TEXT NOT NULL,
                size_bytes INTEGER NOT NULL, write_mbps REAL NOT NULL, read_mbps REAL NOT NULL,
                recommendation_write REAL, recommendation_read REAL, metrics_json BLOB NOT NULL
            );
            INSERT INTO benchmark_tests VALUES (
                1,'legacy','Disk',1,'standard',268435456,10,20,10,20,
                '[{"id":"seq-q1","title":"SEQ","writeMBps":10,"readMBps":20,"writeIOPS":10,"readIOPS":20,"blockSize":1048576,"queueDepth":1,"iterations":3}]'
            );
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw BenchmarkStoreError.sqlite("fixture") }
    }
}
