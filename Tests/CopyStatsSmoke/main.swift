import CSQLite
import Darwin
import Foundation

// All events are synthetic. Only a fresh temporary SQLite database is opened.
@main
enum CopyStatsSmoke {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "/sample/Фильм 1.MOV"
        var request = CopyRequest(sources: [URL(fileURLWithPath: path)], destination: directory)
        request.options.verify = true
        request.baselineRead = 180
        request.baselineWrite = 170
        let second = "/sample/Фильм 2.mp4"
        var plan = CopySummary()
        plan.files = 4
        plan.bytes = 400_000_000
        plan.existingFiles = 1
        plan.existingBytes = 50_000_000
        plan.partialBytes = 40_000_000
        plan.skippedFiles = 1
        plan.skippedBytes = 10_000_000
        var t = 0.0
        let stats = CopyStats(request: request, summary: plan, now: { t })
        let initial = stats.report(state: .running)
        precondition(initial.etaSeconds == nil && initial.variationPercent == nil)
        t = 0.5
        stats.consume(.progress(path: path, size: 140_000_000, bytes: 50_000_000))
        let live = stats.report(state: .running, compact: true)
        let restored = live.restoringSources(initial.request.sources)
        precondition(live.request.sources.isEmpty && restored.request.sources == request.sources)
        precondition(restored.request.baselineRead == 180 && restored.request.baselineWrite == 170)
        precondition(initial.restoringSources([]).request.sources == request.sources)
        precondition(live.currentMBps == 100 && live.averageMBps == 100 && live.etaSeconds == 2.5)
        precondition(live.currentPath == path && live.bySize.isEmpty && live.speedSamples.isEmpty)
        t = 1
        stats.consume(.progress(path: path, size: 140_000_000, bytes: 50_000_000))
        stats.consume(.copied(path: path, size: 140_000_000, seconds: 1))
        t = 2
        stats.consume(.progress(path: second, size: 200_000_000, bytes: 200_000_000))
        stats.consume(.copied(path: second, size: 200_000_000, seconds: 1))
        stats.consume(.verifying(path))
        t = 5
        stats.consume(.verified(path: path, matched: true))
        stats.consume(.verifying(second))
        t = 8
        stats.consume(.verified(path: second, matched: true))
        stats.consume(.verificationFinished)
        t = 9
        let final = stats.report(state: .completed)
        precondition(final.request.sources == request.sources)
        precondition(final.copiedBytes == plan.remainingBytes && final.copiedFiles == 2)
        precondition(final.copySeconds == 2 && final.verificationSeconds == 6 && final.verifiedFiles == 2)
        precondition(final.averageMBps == 150 && final.minMBps == 100 && final.maxMBps == 200)
        precondition(final.medianMBps == 150 && final.filesPerSecond == 1 && final.stallCount == 0)
        precondition(final.speedSamples == [100, 200] && final.sampleFiles == [path, second])
        precondition(final.byType.first?.id == "Видео" && final.byType.first?.files == 2)
        precondition(final.bySize[3].averageMBps == 150 && final.bySize[3].bytes == 300_000_000)
        precondition(abs((final.variationPercent ?? 0) - 100 / 3) < 0.001)
        precondition(final.id == initial.id && final.version == 1)

        t = 0
        let stuck = CopyStats(request: request, summary: plan, now: { t })
        t = 4
        let waiting = stuck.report(state: .running, compact: true)
        precondition(waiting.currentMBps == 0 && waiting.etaSeconds == nil && waiting.idleSeconds == 4)
        precondition(waiting.stallCount == 1 && waiting.stallSeconds == 4)
        stuck.consume(.progress(path: path, size: 40, bytes: 10))
        stuck.consume(.warning("Предупреждение"))
        stuck.consume(.retry("Ошибка записи"))
        stuck.consume(.error("Сбой чтения"))
        precondition(stuck.report(state: .running, compact: true).messages.count == 2)
        t = 10
        stuck.consume(.verifying(path))
        stuck.consume(.verified(path: path, matched: false))
        let failed = stuck.report(state: .failed)
        precondition(failed.stallCount == 2 && failed.stallSeconds == 10)
        precondition(failed.warningCount == 1 && failed.retryCount == 1 && failed.errorCount == 1)
        precondition(failed.verificationErrors == 1 && failed.messages.count == 4)
        precondition(failed.messages.last?.contains(path) == true)

        // A 100-second video followed by 10 small photos at one file/second.
        // The nine remaining photos should take around nine seconds.
        var mixedPlan = CopySummary()
        mixedPlan.files = 11
        mixedPlan.bytes = 1_001_000_000
        t = 0
        let mixed = CopyStats(request: request, summary: mixedPlan, now: { t })
        t = 100
        mixed.consume(.progress(path: path, size: 1_000_000_000, bytes: 1_000_000_000))
        mixed.consume(.copied(path: path, size: 1_000_000_000, seconds: 100))
        t = 101
        mixed.consume(.progress(path: "1.jpg", size: 100_000, bytes: 100_000))
        mixed.consume(.copied(path: "1.jpg", size: 100_000, seconds: 1))
        precondition(mixed.report(state: .running, compact: true).etaSeconds == 9)

        let long = CopyStats(request: request, summary: plan, now: { t })
        for _ in 1...8_193 {
            t += 1
            long.consume(.progress(path: path, size: 900_000_000, bytes: 100_000))
        }
        let scaled = long.report(state: .paused)
        precondition(scaled.sampleSeconds == 8 && scaled.speedSamples.count <= 2048)
        precondition(scaled.sampleFiles.count == scaled.speedSamples.count && scaled.sampleFiles.allSatisfy { $0 == path })
        precondition(scaled.speedSamples.allSatisfy { abs($0 - 0.1) < 0.0001 })

        let url = directory.appendingPathComponent("History.sqlite")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TABLE benchmark_tests(n INTEGER); INSERT INTO benchmark_tests VALUES(42);",
                                  nil, nil, nil) == SQLITE_OK)
        let other = CopyRequest(sources: request.sources, destination: directory)
        let pending = CopyStats(request: other, summary: plan).report(state: .running)
        func checkpoint(_ id: UUID, _ bytes: Int64) -> CopyCheckpoint {
            let info = stat()
            return CopyCheckpoint(key: path, requestID: id, source: CopyStamp(info), target: second,
                                  temporaryID: UUID(), identity: CopyIdentity(info), bytes: bytes,
                                  digest: Data([1, 2, 3]), completed: false)
        }
        do {
            let store = try CopyStore(databaseURL: url)
            try store.save(failed)
            try store.save(pending)
            try store.save(initial)
            try store.saveCheckpoint(checkpoint(request.id, 12), id: request.id)
            try store.saveCheckpoint(checkpoint(request.id, 15), id: request.id)
            try store.saveCheckpoint(checkpoint(other.id, 17), id: other.id)
            do {
                try store.saveCheckpoint(checkpoint(other.id, 99), id: request.id)
                preconditionFailure("Accepted another task's checkpoint")
            } catch {}
        }
        let reopened = try CopyStore(databaseURL: url)
        let unfinished = try reopened.unfinished()
        precondition(unfinished.map(\.id) == [initial.id, pending.id])
        let interrupted = unfinished[0].replacingState(.stopped, error: "Обрыв")
        precondition(interrupted.state == .stopped && interrupted.errorCount == 1 && interrupted.messages == ["Обрыв"])
        let resumed = try reopened.checkpoints(request.id)
        precondition(resumed[path]?.bytes == 15 && resumed[path]?.digest == Data([1, 2, 3]))
        try reopened.save(final)
        let attempts = try reopened.history()
        precondition(attempts.map(\.id) == [final.id, pending.id, failed.id])
        precondition(attempts.first?.speedSamples == final.speedSamples && attempts.first?.state == .completed)
        let remaining = try reopened.unfinished()
        precondition(remaining.map(\.id) == [pending.id])
        let done = try reopened.checkpoints(request.id)
        let preserved = try reopened.checkpoints(other.id)
        precondition(done.isEmpty && preserved[path]?.bytes == 17)
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "SELECT n FROM benchmark_tests", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        precondition(sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 42)
        print("CopyStatsSmoke passed")
    }
}
