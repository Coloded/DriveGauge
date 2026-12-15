import Foundation

public struct CopyGroup: Codable, Identifiable, Sendable {
    public let id: String
    public let files: Int
    public let bytes: Int64
    public let averageMBps: Double
}

public struct CopyReport: Codable, Identifiable, Sendable {
    public let version: Int
    public let id: UUID
    public private(set) var request: CopyRequest
    public let summary: CopySummary
    public let started: Date
    public private(set) var state: CopyState
    public private(set) var status: String
    public let currentPath: String
    public let copiedBytes: Int64
    public let copiedFiles: Int
    public private(set) var currentMBps: Double
    public let averageMBps: Double
    public let minMBps: Double?
    public let maxMBps: Double?
    public let medianMBps: Double?
    public private(set) var etaSeconds: Double?
    public let filesPerSecond: Double
    public let idleSeconds: Double
    public let stallCount: Int
    public let stallSeconds: Double
    public let copySeconds: Double
    public let verificationSeconds: Double
    public let verifiedFiles: Int
    public let verificationErrors: Int
    public private(set) var errorCount: Int
    public let retryCount: Int
    public let warningCount: Int
    public private(set) var messages: [String]
    public let speedSamples: [Double]
    public let sampleFiles: [String]
    public let sampleSeconds: Double
    public let bySize: [CopyGroup]
    public let byType: [CopyGroup]
    public let variationPercent: Double?
    public let stability: String
    // Optional additions keep version 1 JSON and stored SQLite payloads readable.
    // Both byte counters refer to new data in this attempt. Only a successful
    // publication moves those bytes into completedBytes.
    public let completedBytes: Int64?
    public let workerCount: Int?
    public private(set) var activeFiles: [CopyActivity]?
    public let syncSeconds: Double?
    public private(set) var latestError: String?
    public let latestRetry: String?

    // The full initial and final snapshots carry all sources. Reuse that list
    // in the UI rather than serializing thousands of URLs on every timer tick.
    public func restoringSources(_ sources: [URL]) -> Self {
        guard request.sources.isEmpty else { return self }
        var result = self
        result.request.sources = sources
        return result
    }

    public func replacingState(_ state: CopyState, error: String? = nil) -> Self {
        var result = self
        result.state = state
        if state != .running {
            result.currentMBps = 0
            result.etaSeconds = nil
            result.activeFiles = []
        }
        if let error {
            result.status = error
            result.errorCount += 1
            result.latestError = error
            result.messages.append(error)
        }
        return result
    }
}

private struct GroupTotal {
    var files = 0
    var bytes: Int64 = 0
    var seconds = 0.0

    mutating func add(_ bytes: Int64, seconds: Double) {
        files += 1
        self.bytes += bytes
        self.seconds += seconds
    }

    func group(_ name: String) -> CopyGroup {
        CopyGroup(id: name, files: files, bytes: bytes,
                  averageMBps: seconds > 0 ? Double(bytes) / 1e6 / seconds : 0)
    }
}

// Each full bucket covers the same time span, so pairing retains the time scale
// and total transferred bytes. The last, unfinished bucket stays separate.
private struct SpeedTimeline {
    var step = 1.0
    var values: [Double] = []
    var files: [String] = []
    var bytes: Int64 = 0
    var path = ""

    mutating func advance(to elapsed: Double) {
        while elapsed > Double(values.count + 1) * step {
            values.append(Double(bytes) / 1e6 / step)
            files.append(path)
            bytes = 0
            if values.count == 2048 {
                values = stride(from: 0, to: values.count, by: 2).map { (values[$0] + values[$0 + 1]) / 2 }
                files = stride(from: 1, to: files.count, by: 2).map { files[$0] }
                step *= 2
            }
        }
    }

    func snapshot(at elapsed: Double) -> (values: [Double], files: [String], rates: [Double]) {
        let last = elapsed - Double(values.count) * step
        guard last > 0 else { return (values, files, values.sorted()) }
        let samples = values + [Double(bytes) / 1e6 / last]
        // A short final fragment can otherwise dominate both extremes.
        let rates = (last == step || values.isEmpty ? samples : values).sorted()
        return (samples, files + [path], rates)
    }
}

// All events and snapshots are serialized by CopyRunner. Times and counters
// refer to this attempt only, even when resuming an existing task.
final class CopyStats {
    private let id = UUID()
    private let started = Date()
    private let request: CopyRequest
    private let summary: CopySummary
    private let now: () -> Double
    private let start: Double
    private var verifyStart: Double?
    private var verifyEnd: Double?
    private var status = "Копирование"
    private var currentPath = ""
    private var workers: Int?
    private var active: [String: (action: CopyAction, start: Double)] = [:]
    private var syncStart: Double?
    private var syncSeconds = 0.0
    private var idleStart: Double? = 0
    private var bytes: Int64 = 0
    private var completedBytes: Int64 = 0
    private var files = 0
    private var smallFileSeconds = 0.0
    private var smallFiles = 0
    private var fileBytes: [String: Int64] = [:]
    private var verified = 0
    private var mismatches = 0
    private var errors = 0
    private var retries = 0
    private var warnings = 0
    private var messages: [String] = []
    private var latestError: String?
    private var latestRetry: String?
    private var lastProgress = 0.0
    private var stalls = 0
    private var stalled = 0.0
    private var timeline = SpeedTimeline()
    private var rateStart = 0.0
    private var rateBytes: Int64 = 0
    private var previousRate = 0.0
    private static let sizes = ["< 1 МБ", "1–10 МБ", "10–100 МБ", "100 МБ–1 ГБ", "≥ 1 ГБ"]
    private static let types = ["Видео", "Фото", "Музыка", "Архивы", "Документы", "Прочие"]
    private var sizeTotals = Array(repeating: GroupTotal(), count: sizes.count)
    private var typeTotals = Array(repeating: GroupTotal(), count: types.count)
    private var largeCount = 0
    private var largeMean = 0.0
    private var largeM2 = 0.0

    init(request: CopyRequest, summary: CopySummary, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.request = request
        self.summary = summary
        self.now = now
        start = now()
        warnings = summary.warnings.count
        messages = summary.warnings
    }

    func consume(_ event: CopyEvent) {
        switch event {
        case .status(let text):
            status = text
            // Preparing folders and restoring their timestamps produce no file bytes.
            if active.isEmpty { idleStart = nil }
        case .workers(let count): workers = count
        case let .stage(path, action): updateStage(path, action)
        case .stageEnded(let path):
            updateStage(path, nil)
            fileBytes.removeValue(forKey: path)
        case .checkpoint: break
        case let .progress(path, _, delta):
            currentPath = path
            let elapsed = now() - start
            timeline.advance(to: elapsed)
            timeline.path = path
            guard delta > 0 else { return }
            if idleStart != nil {
                finishIdle(at: elapsed)
                idleStart = elapsed
            }
            lastProgress = elapsed
            timeline.bytes += delta
            bytes += delta
            fileBytes[path, default: 0] += delta
            advanceRate(elapsed)
            rateBytes += delta
        case let .copied(path, size, seconds):
            files += 1
            currentPath = path
            if size < CopyEngine.smallFileLimit {
                smallFiles += 1
                smallFileSeconds += seconds
            }
            let delta = fileBytes.removeValue(forKey: path) ?? 0
            completedBytes += delta
            let sizeIndex = [1_000_000, 10_000_000, 100_000_000, 1_000_000_000].firstIndex { size < $0 } ?? 4
            sizeTotals[sizeIndex].add(delta, seconds: seconds)
            typeTotals[Self.typeIndex(path)].add(delta, seconds: seconds)
            if delta >= 100_000_000, seconds > 0 {
                // Online population variance of individual large-file speeds.
                let speed = Double(delta) / 1e6 / seconds
                largeCount += 1
                let diff = speed - largeMean
                largeMean += diff / Double(largeCount)
                largeM2 += diff * (speed - largeMean)
            }
        case .retry(let text):
            retries += 1
            let message = "Повтор · \(text)"
            latestRetry = message
            messages.append(message)
        case .error(let text):
            errors += 1
            let message = "Ошибка · \(text)"
            latestError = message
            messages.append(message)
        case .warning(let text):
            warnings += 1
            messages.append("Предупреждение · \(text)")
        case .verifying(let path):
            if verifyStart == nil { verifyStart = now() }
            active.removeAll(keepingCapacity: true)
            updateStage(path, .checking)
            currentPath = path
            status = "Проверка SHA-256"
        case let .verified(path, matched):
            verified += 1
            if !matched {
                mismatches += 1
                let message = "Не совпадает SHA-256 · \(path)"
                latestError = message
                messages.append(message)
            }
        case .verificationFinished:
            active.removeAll()
            verifyEnd = now()
        }
    }

    private func finishIdle(at elapsed: Double) {
        guard let idleStart, elapsed - idleStart >= 3 else { return }
        stalls += 1
        stalled += elapsed - idleStart
    }

    private func updateStage(_ path: String, _ action: CopyAction?) {
        guard active[path]?.action != action else { return }
        let elapsed = now() - start
        active[path] = action.map { ($0, elapsed) }
        // Count wall time with at least one fsync, even if several overlap.
        if active.values.contains(where: { $0.action == .syncing }) {
            if syncStart == nil { syncStart = elapsed }
        } else if let since = syncStart {
            syncSeconds += elapsed - since
            syncStart = nil
        }
        // A queue entirely busy with sync, SHA-256 or deliberate waiting
        // (rate limit / retry) is not stalled for lack of written bytes.
        let canWrite = active.values.contains {
            $0.action == .reading || $0.action == .writing || $0.action == .publishing
        }
        if canWrite {
            if idleStart == nil { idleStart = elapsed }
        } else if idleStart != nil {
            finishIdle(at: elapsed)
            idleStart = nil
        }
    }

    private func advanceRate(_ elapsed: Double) {
        guard elapsed >= rateStart + 1 else { return }
        previousRate = elapsed < rateStart + 2 ? Double(rateBytes) / 1e6 : 0
        rateBytes = 0
        rateStart = elapsed.rounded(.down)
    }

    func report(state: CopyState, compact: Bool = false) -> CopyReport {
        let timestamp = now()
        let elapsed = (verifyStart ?? timestamp) - start
        let verification = verifyStart.map { (verifyEnd ?? timestamp) - $0 } ?? 0
        let copying = state == .running && verifyStart == nil
        let idle = idleStart.map { max(0, elapsed - $0) } ?? 0
        let activities = state == .running ? active.map { path, stage in
            CopyActivity(path: path, action: stage.action, seconds: max(0, timestamp - start - stage.start))
        }.sorted { $0.path < $1.path } : []
        let remaining = max(0, summary.remainingFiles - files)
        let transferring = copying && (activities.isEmpty ? remaining > 0 : activities.contains {
            $0.action == .reading || $0.action == .writing || $0.action == .throttling
        })
        let average = elapsed > 0 ? Double(bytes) / 1e6 / elapsed : 0
        let fps = elapsed > 0 ? Double(files) / elapsed : 0
        advanceRate(elapsed)
        let rate = previousRate * (1 - (elapsed - rateStart)) + Double(rateBytes) / 1e6 / min(1, max(elapsed, 0.001))
        var eta: Double?
        if transferring && idle < 3 && errors == 0 && remaining > 0 {
            if average > 0 && bytes < summary.remainingBytes {
                eta = Double(summary.remainingBytes - bytes) / 1e6 / average
            }
            // Small-file overhead can dominate the byte estimate. Measure it
            // per completed file, independent of order or concurrent videos.
            if smallFiles > 0 {
                let parallelism = max(1, min(remaining, workers ?? 1))
                let overhead = smallFileSeconds / Double(smallFiles) * Double(remaining) / Double(parallelism)
                eta = max(eta ?? 0, overhead)
            }
        }
        timeline.advance(to: elapsed)
        let samples = compact || bytes == 0 ? nil : timeline.snapshot(at: elapsed)
        let rates = samples?.rates ?? []
        let median = rates.isEmpty ? nil : (rates[(rates.count - 1) / 2] + rates[rates.count / 2]) / 2
        let variation = !compact && largeCount >= 2 && largeMean > 0
            ? sqrt(max(0, largeM2) / Double(largeCount)) / largeMean * 100 : nil
        let stability: String
        switch variation ?? -1 {
        case ..<0: stability = "Недостаточно данных"
        case ...5: stability = "Очень стабильная скорость"
        case ...10: stability = "Стабильная скорость"
        case ...20: stability = "Умеренный разброс"
        case ...35: stability = "Заметный разброс"
        default: stability = "Большой разброс"
        }
        var snapshotRequest = request
        if compact { snapshotRequest.sources = [] }
        return CopyReport(
            version: 1, id: id, request: snapshotRequest, summary: summary, started: started, state: state,
            status: status, currentPath: active[currentPath] != nil ? currentPath : activities.first?.path ?? currentPath,
            copiedBytes: bytes, copiedFiles: files,
            currentMBps: transferring && elapsed - lastProgress < 1 ? rate : 0, averageMBps: average,
            minMBps: rates.first, maxMBps: rates.last, medianMBps: median, etaSeconds: eta,
            filesPerSecond: fps, idleSeconds: copying ? idle : 0,
            stallCount: stalls + (idle >= 3 ? 1 : 0), stallSeconds: stalled + (idle >= 3 ? idle : 0),
            copySeconds: elapsed, verificationSeconds: verification, verifiedFiles: verified,
            verificationErrors: mismatches, errorCount: errors, retryCount: retries, warningCount: warnings,
            messages: compact ? Array(messages.suffix(2)) : messages,
            speedSamples: samples?.values ?? [], sampleFiles: samples?.files ?? [], sampleSeconds: timeline.step,
            bySize: compact ? [] : zip(sizeTotals, Self.sizes).map { $0.group($1) },
            byType: compact ? [] : zip(typeTotals, Self.types).map { $0.group($1) },
            variationPercent: variation, stability: stability,
            completedBytes: completedBytes, workerCount: workers, activeFiles: activities,
            syncSeconds: syncSeconds + (syncStart.map { elapsed - $0 } ?? 0), latestError: latestError,
            latestRetry: latestRetry
        )
    }

    private static func typeIndex(_ path: String) -> Int {
        switch (path as NSString).pathExtension.lowercased() {
        case "mov", "mp4", "m4v", "avi", "mkv", "webm", "mts", "m2ts", "mxf", "braw", "r3d": return 0
        case "jpg", "jpeg", "png", "heic", "heif", "tiff", "tif", "webp", "gif", "raw", "nef", "arw", "dng", "cr2", "cr3": return 1
        case "mp3", "m4a", "wav", "aac", "flac", "alac", "ogg", "aiff", "opus": return 2
        case "zip", "rar", "7z", "tar", "gz", "xz", "bz2", "zst", "dmg", "iso": return 3
        case "txt", "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "csv", "rtf", "md", "odt": return 4
        default: return 5
        }
    }
}
