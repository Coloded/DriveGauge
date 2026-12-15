import Foundation
import NetworkBenchmarkProtocol

enum StartEligibility: Equatable {
    case unknown, checking, ready, blocked(String)
}

@MainActor
final class BenchmarkModel: ObservableObject {
    @Published private(set) var volumes: [VolumeInfo] = []
    @Published private(set) var selectedVolumeID: String?
    @Published private(set) var testSize: TestSize = .standard
    @Published private(set) var benchmarkMode: BenchmarkMode = .standard
    @Published private(set) var phase: BenchmarkPhase = .idle
    @Published private(set) var currentSpeed = 0.0
    @Published private(set) var progress = 0.0
    @Published private(set) var transferredBytes: Int64 = 0
    @Published private(set) var transferTotalBytes: Int64 = 0
    @Published private(set) var elapsedSeconds: Double?
    @Published private(set) var phaseLimitSeconds: Double?
    @Published private(set) var idleSeconds: Double?
    @Published private(set) var currentStage = ""
    @Published private(set) var writeSpeed: Double?
    @Published private(set) var readSpeed: Double?
    @Published private(set) var result: BenchmarkResult?
    @Published private(set) var completedMetrics: [BenchmarkMetric] = []
    @Published private(set) var testHistory: [StoredBenchmark] = []
    @Published private(set) var historyCount = 0
    @Published private(set) var historyOffset = 0
    @Published private(set) var selectedHistoryID: Int64?
    @Published private(set) var historyError: String?
    @Published private(set) var smartInfo: SMARTInfo?
    @Published private(set) var isLoadingSMART = false
    @Published private(set) var startEligibility: StartEligibility = .unknown

    private var benchmarkTask: Task<Void, Never>?
    private var smartTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var eligibilityTask: Task<Void, Never>?
    private var eligibilityTimeout: Task<Void, Never>?
    private var eligibilityGate = EligibilityGenerationGate()
    private var completionGate = BenchmarkCompletionGate()
    private let store: BenchmarkStore?

    init() {
        do {
            store = try BenchmarkStore()
        } catch {
            store = nil
            historyError = error.localizedDescription
        }
        refreshVolumes()
    }

    var selectedVolume: VolumeInfo? {
        volumes.first { $0.id == selectedVolumeID }
    }

    var isRunning: Bool {
        phase == .preparing || phase == .writing || phase == .reading || phase == .stopping
    }

    var startBlockReason: String? {
        switch startEligibility {
        case .unknown: return "Выберите диск для теста"
        case .checking: return "Проверяем доступ…"
        case .ready: return nil
        case let .blocked(reason): return reason
        }
    }

    func refreshVolumes() {
        scanTask?.cancel()
        scanTask = Task.detached(priority: .utility) { [weak self] in
            let scanned = VolumeScanner.mountedVolumes()
            guard !Task.isCancelled else { return }
            await self?.applyVolumes(scanned)
        }
    }

    private func applyVolumes(_ scanned: [VolumeInfo]) {
        guard !Task.isCancelled else { return }
        if isRunning {
            // A mount notification must never move a running test onto another disk.
            guard let active = selectedVolume, scanned.contains(where: {
                $0.id == active.id && $0.url == active.url && $0.isLocal == active.isLocal && $0.mountID == active.mountID
            }) else {
                toggleTest()
                return
            }
            volumes = scanned
            return
        }
        volumes = scanned
        if selectedVolumeID != nil, selectedVolume == nil {
            let previousPhase = phase
            switchVolume(to: nil)
            // A disconnect may leave a temporary file. Keep its exact warning visible.
            if case .failed = previousPhase { phase = previousPhase }
            return
        }
        if selectedVolumeID == nil {
            switchVolume(to: volumes.first(where: { !$0.isReadOnly }) ?? volumes.first)
            return
        }
        refreshSMART()
        refreshEligibility()
    }

    func selectVolume(_ id: String) {
        guard !isRunning, let volume = volumes.first(where: { $0.id == id }) else { return }
        switchVolume(to: volume)
    }

    private func switchVolume(to volume: VolumeInfo?) {
        selectedVolumeID = volume?.id
        if volume?.isLocal == false { benchmarkMode = .standard }
        clearMeasurement()
        loadHistory()
        if let latest = testHistory.first { showStored(latest) }
        refreshSMART()
        refreshEligibility()
    }

    func configure(mode: BenchmarkMode, size: TestSize) {
        guard !isRunning, mode != benchmarkMode || size != testSize else { return }
        benchmarkMode = mode
        testSize = size
        clearMeasurement()
        refreshEligibility()
    }

    private func clearMeasurement() {
        writeSpeed = nil
        readSpeed = nil
        result = nil
        completedMetrics = []
        selectedHistoryID = nil
        phase = .idle
        currentSpeed = 0
        progress = 0
        transferredBytes = 0
        transferTotalBytes = testSize.rawValue
        elapsedSeconds = nil
        phaseLimitSeconds = nil
        idleSeconds = nil
        currentStage = ""
    }

    private func refreshEligibility() {
        eligibilityTask?.cancel()
        eligibilityTimeout?.cancel()
        let generation = eligibilityGate.next()
        guard let volume = selectedVolume else {
            startEligibility = .unknown
            return
        }
        if !volume.isLocal, benchmarkMode != .standard {
            startEligibility = .blocked("Для сетевого тома сейчас доступен безопасный режим «Стандартный»")
            return
        }
        startEligibility = .checking
        if !volume.isLocal {
            eligibilityTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.eligibilityGate.accepts(generation), self.startEligibility == .checking else { return }
                self.eligibilityTask?.cancel()
                _ = self.eligibilityGate.next()
                self.startEligibility = .blocked("Сетевой том не ответил за 15 с. Проверьте подключение и обновите список дисков")
            }
        }
        let bytes = volume.isLocal ? testSize.rawValue : Int64(8 * 1_048_576)
        eligibilityTask = Task.detached(priority: .utility) { [weak self] in
            let error = BenchmarkEngine.preflightError(
                at: volume.url, declaredReadOnly: volume.isReadOnly, byteCount: bytes
            )
            guard !Task.isCancelled else { return }
            await self?.applyEligibility(error.map { .blocked($0.localizedDescription) } ?? .ready, generation: generation)
        }
    }

    private func applyEligibility(_ value: StartEligibility, generation: UUID) {
        guard eligibilityGate.accepts(generation) else { return }
        eligibilityTimeout?.cancel()
        startEligibility = value
    }

    func refreshSMART() {
        smartTask?.cancel()
        smartInfo = nil
        guard let volume = selectedVolume, volume.isLocal else {
            isLoadingSMART = false
            if selectedVolume != nil {
                smartInfo = SMARTInfo(
                    health: .unsupported, status: "Недоступен для сетевого тома",
                    model: nil, device: nil, interface: nil, isSSD: nil,
                    temperatureCelsius: nil, percentageUsed: nil, availableSpare: nil,
                    powerOnHours: nil, powerCycles: nil, unsafeShutdowns: nil,
                    mediaErrors: nil, errorLogEntries: nil, dataReadBytes: nil, dataWrittenBytes: nil,
                    issues: [.init(id: "network", severity: .info, text: "SMART читается на сервере, а не через сетевой том")]
                )
            }
            return
        }
        isLoadingSMART = true
        smartTask = Task.detached(priority: .utility) { [weak self] in
            let info = SMARTReader.read(volumeURL: volume.url)
            guard !Task.isCancelled else { return }
            await self?.applySMART(info)
        }
    }

    func selectHistory(_ record: StoredBenchmark) {
        guard !isRunning, record.volumeID == selectedVolumeID else { return }
        showStored(record)
        refreshEligibility()
    }

    func toggleTest() {
        if phase == .stopping { return }
        if isRunning {
            benchmarkTask?.cancel()
            phase = .stopping
            currentStage = selectedVolume?.isLocal == false ? "Останавливаем сетевой тест…" : "Останавливаем тест…"
            currentSpeed = 0
            return
        }
        startTest()
    }

    private func startTest() {
        guard let volume = selectedVolume else { return }
        guard startEligibility == .ready else { return }
        clearMeasurement()
        currentStage = "Проверка диска"
        phase = .preparing

        let size = testSize
        let byteCount = size.rawValue
        let mode = benchmarkMode
        let runID = completionGate.begin()
        benchmarkTask = Task.detached(priority: .userInitiated) { [self] in
            do {
                let result: BenchmarkResult
                if volume.isLocal {
                    result = try await BenchmarkEngine.run(
                        at: volume.url, byteCount: byteCount, mode: mode,
                        expectedVolumeID: volume.id, expectedMountID: volume.mountID
                    ) { update in
                        await self.apply(update, runID: runID)
                    }
                } else {
                    result = try await NetworkBenchmarkEngine.run(at: volume, byteCount: byteCount, mode: mode) { update in
                        await self.apply(update, runID: runID)
                    }
                }
                try Task.checkCancellation()
                await self.apply(result, runID: runID, volume: volume, mode: mode, size: size)
            } catch is CancellationError {
                await self.resetAfterCancellation(runID: runID)
            } catch {
                await self.apply(error, runID: runID)
            }
        }
    }

    private func apply(_ update: BenchmarkUpdate, runID: UUID) {
        // Only a returned result can unlock the controls, after cleanup and cancellation checks.
        guard completionGate.accepts(runID), phase != .stopping, update.phase != .finished else { return }
        if update.phase == .writing && phase != .writing { readSpeed = nil }
        phase = update.phase
        currentSpeed = update.currentMBps
        progress = update.progress
        transferredBytes = update.transferredBytes
        transferTotalBytes = update.totalBytes
        currentStage = update.stage
        elapsedSeconds = update.elapsedSeconds
        phaseLimitSeconds = update.phaseLimitSeconds
        idleSeconds = update.idleSeconds
        if let metric = update.completedMetric,
           !completedMetrics.contains(where: { $0.id == metric.id }) {
            completedMetrics.append(metric)
        }
        switch update.phase {
        case .writing:
            if !update.synchronizing {
                writeSpeed = update.currentMBps
            }
        case .reading:
            readSpeed = update.currentMBps
        case .stopping:
            break
        default:
            break
        }
    }

    private func apply(_ result: BenchmarkResult, runID: UUID, volume: VolumeInfo, mode: BenchmarkMode, size: TestSize) {
        guard completionGate.accepts(runID) else { return }
        guard phase != .stopping, !Task.isCancelled, volume.id == selectedVolumeID else {
            resetAfterCancellation(runID: runID)
            return
        }
        writeSpeed = result.writeMBps
        readSpeed = result.readMBps
        self.result = result
        completedMetrics = result.metrics
        phase = .finished
        currentStage = "Тест завершён"
        currentSpeed = result.readMBps
        progress = 1
        transferredBytes = result.metadata?.testedBytes ?? testSize.rawValue
        transferTotalBytes = result.metadata?.testedBytes ?? testSize.rawValue
        benchmarkTask = nil
        _ = completionGate.finish(runID)
        if let store {
            do {
                selectedHistoryID = try store.save(
                    volume: volume, mode: mode, size: size, result: result
                )
                loadHistory()
            } catch {
                historyError = error.localizedDescription
            }
        }
        refreshEligibility()
        refreshVolumes()
    }

    private func apply(_ error: Error, runID: UUID) {
        guard completionGate.accepts(runID) else { return }
        phase = .failed(error.localizedDescription)
        writeSpeed = nil
        readSpeed = nil
        currentSpeed = 0
        progress = 0
        transferredBytes = 0
        transferTotalBytes = testSize.rawValue
        benchmarkTask = nil
        _ = completionGate.finish(runID)
        refreshEligibility()
        refreshVolumes()
    }

    private func resetAfterCancellation(runID: UUID) {
        guard completionGate.accepts(runID) else { return }
        clearMeasurement()
        currentStage = "Тест остановлен"
        benchmarkTask = nil
        completionGate.cancel(runID)
        refreshEligibility()
        refreshVolumes()
    }

    private func applySMART(_ info: SMARTInfo) {
        guard !Task.isCancelled else { return }
        smartInfo = info
        isLoadingSMART = false
        smartTask = nil
    }

    private func loadHistory() {
        testHistory = []
        historyCount = 0
        historyOffset = 0
        guard let volume = selectedVolume, let store else { return }
        do {
            historyCount = try store.count(volumeID: volume.id)
            historyError = nil
            loadMoreHistory()
        } catch {
            historyError = error.localizedDescription
        }
    }

    func loadMoreHistory() {
        guard let volume = selectedVolume, let store, historyOffset < historyCount else { return }
        let limit = min(200, historyCount - historyOffset)
        do {
            let page = try store.history(volumeID: volume.id, limit: limit, offset: historyOffset)
            testHistory.append(contentsOf: page)
            // Count raw rows even if an older record has an unreadable metrics blob.
            historyOffset += limit
            historyError = historyOffset == testHistory.count ? nil : "Часть записей истории не удалось прочитать"
        } catch {
            historyError = error.localizedDescription
        }
    }

    private func showStored(_ record: StoredBenchmark) {
        benchmarkMode = record.mode
        testSize = record.size
        selectedHistoryID = record.id
        result = record.result
        completedMetrics = record.result.metrics
        writeSpeed = record.result.writeMBps
        readSpeed = record.result.readMBps
        currentSpeed = record.result.readMBps
        progress = 1
        transferTotalBytes = record.result.metadata?.testedBytes ?? record.size.rawValue
        transferredBytes = transferTotalBytes
        elapsedSeconds = nil
        phaseLimitSeconds = nil
        idleSeconds = nil
        phase = .finished
        currentStage = "Сохранённый тест"
    }
}
