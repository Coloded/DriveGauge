import AppKit
import CopyCore
import SwiftUI

@MainActor
final class CopyModel: ObservableObject {
    @Published private(set) var sources = [URL]()
    @Published private(set) var destination: URL?
    @Published private(set) var options = CopyOptions()
    @Published private(set) var summary: CopySummary?
    @Published private(set) var report: CopyReport?
    @Published private(set) var history = [CopyReport]()
    @Published private(set) var unfinished: CopyReport?
    @Published private(set) var historyError: String?
    @Published private(set) var status = ""
    @Published private(set) var error: String?
    @Published private(set) var busy = false
    @Published private(set) var stopping = false
    @Published private(set) var pausing = false
    @Published var showsHistory = false
    @Published var showsReport = false
    private var request: CopyRequest?
    private var child: CopyProcess?
    private var wasResumed = false
    private var historyGeneration = 0

    var scanning: Bool { busy && report == nil }
    var ready: Bool { !busy && report == nil && summary != nil && summary?.blocked == nil && error == nil }
    var hasSelection: Bool { !sources.isEmpty && destination != nil }
    var canContinue: Bool { !busy && (wasResumed || report.map { $0.state != .completed } == true) }
    var problem: String? { error ?? summary?.blocked ?? (busy && !stopping ? report?.latestError : nil) }
    var activeFiles: [CopyActivity] { busy ? report?.activeFiles ?? [] : [] }
    var commonAction: CopyAction? {
        guard let action = activeFiles.first?.action, activeFiles.allSatisfy({ $0.action == action }) else { return nil }
        return action
    }

    var phase: BenchmarkPhase {
        if stopping { return .stopping }
        if scanning { return .preparing }
        if commonAction == .reading || commonAction == .checking { return .reading }
        if busy { return .writing }
        if let problem { return .failed(problem) }
        return report?.state == .completed ? .finished : .idle
    }

    private let databaseURL: URL?

    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL
        loadHistory()
    }

    func choose(source: Bool, directory: URL?) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = source
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = source
        panel.resolvesAliases = false
        panel.canCreateDirectories = !source
        panel.title = source ? "Файлы и папки для копирования" : "Папка назначения"
        panel.prompt = source ? "Выбрать" : "Копировать сюда"
        if !source { panel.directoryURL = destination ?? directory }
        panel.begin { [weak self] result in
            if result == .OK { self?.select(panel.urls, source: source) }
        }
    }

    func select(_ urls: [URL], source: Bool) {
        guard !busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        if source { sources = urls } else { destination = urls.first }
        request = nil
        wasResumed = false
        scan()
    }

    func setOptions(_ value: CopyOptions) {
        guard !busy, value != options else { return }
        options = value
        request?.options = value
        scan()
    }

    func resume(_ previous: CopyReport) {
        guard !busy else { return }
        showsHistory = false
        sources = previous.request.sources
        destination = previous.request.destination
        options = previous.request.options
        request = previous.request
        wasResumed = true
        scan()
    }

    func reset() {
        guard !busy else { return }
        sources = []
        destination = nil
        request = nil
        wasResumed = false
        scan()
    }

    func scan() {
        guard !busy else { return }
        report = nil
        summary = nil
        error = nil
        status = ""
        guard let destination, !sources.isEmpty else { return }
        let task = request ?? CopyRequest(sources: sources, destination: destination, options: options)
        request = task
        launch { CopyCommand(request: task) }
    }

    func start(volumes: [VolumeInfo]) {
        guard !busy else { return }
        if let report, report.state != .completed {
            wasResumed = true
            self.report = nil
            self.error = nil
            var remaining = report.summary
            remaining.partialBytes += report.copiedBytes
            let confirmation = remaining
            launch { CopyCommand(request: report.request, confirmation: confirmation) }
            return
        }
        guard ready, let request, let summary else { return }
        launch { CopyCommand(request: Self.withBaselines(request, volumes: volumes), confirmation: summary) }
    }

    private func launch(_ makeCommand: @escaping @Sendable () -> CopyCommand) {
        let process = CopyProcess { [weak self] message in self?.receive(message) }
        child = process
        busy = true
        status = "Проверяем файлы, права и свободное место…"
        process.start(makeCommand)
    }

    func stop(pause: Bool) {
        guard busy && !stopping else { return }
        stopping = true
        pausing = pause
        status = pause ? "Сохраняем данные для продолжения…" : "Останавливаем операцию…"
        child?.stop(pause: pause)
    }

    private func receive(_ message: CopyMessage) {
        switch message {
        case let .status(text):
            if !stopping { status = text }
            return
        case let .planned(task, plan):
            let changed = summary != nil
            request = task
            summary = plan
            status = changed ? "План изменился. Проверьте объём перед запуском." : "Проверка завершена"
        case let .progress(value):
            summary = value.summary
            report = value.restoringSources(sources)
            if !stopping { status = value.status }
            return
        case let .finished(value):
            report = value
            summary = value.summary
            wasResumed = false
            if value.state == .completed { request = nil }
            status = CopyReportDetails.state(value.state)
            if value.state == .failed { error = value.latestError ?? value.messages.last ?? "Проверьте журнал в отчёте." }
            if value.state == .completed || value.state == .failed { showsReport = true }
        case let .failed(reason):
            let cancelled = stopping && report == nil
            error = cancelled ? nil : reason
            status = cancelled ? "Проверка остановлена" : ""
            if let report { self.report = report.replacingState(.failed, error: reason) }
            else { summary = nil }
        }
        child = nil
        busy = false
        stopping = false
        pausing = false
        loadHistory()
    }

    func loadHistory() {
        historyGeneration += 1
        let generation = historyGeneration
        let url = databaseURL
        Task {
            do {
                let records = try await Task.detached(priority: .utility) {
                    try CopyStore(databaseURL: url).history()
                }.value
                guard generation == historyGeneration else { return }
                history = records.map {
                    $0.state == .running ? $0.replacingState(.stopped, error: "Предыдущая попытка прервалась.") : $0
                }
                var seen = Set<UUID>()
                unfinished = history.first { seen.insert($0.request.id).inserted && $0.state != .completed }
                historyError = nil
            } catch { historyError = error.localizedDescription }
        }
    }

    // Only use mount snapshots. A path lookup here could block the UI on a
    // disconnected share. Prefer a nested mount over its containing volume.
    nonisolated static func volume(for url: URL, in volumes: [VolumeInfo]) -> VolumeInfo? {
        let path = url.path
        return volumes.filter {
            let root = $0.url.path
            if root == "/" { return !path.hasPrefix("/Volumes/") }
            return path == root || path.hasPrefix(root + "/")
        }.max { $0.url.path.count < $1.url.path.count }
    }

    nonisolated private static func withBaselines(_ request: CopyRequest, volumes: [VolumeInfo]) -> CopyRequest {
        var result = request
        result.baselineRead = nil
        result.baselineWrite = nil
        func volume(_ url: URL) -> VolumeInfo? {
            Self.volume(for: url, in: volumes)
        }
        guard let source = request.sources.first.flatMap(volume),
              request.sources.allSatisfy({ volume($0)?.id == source.id }),
              let target = volume(request.destination), source.id != target.id,
              let store = try? BenchmarkStore() else { return result }
        func recent(_ volume: VolumeInfo) -> BenchmarkMetric? {
            let since = Date().addingTimeInterval(-30 * 86400)
            return (try? store.history(volumeID: volume.id, limit: 50))?
                .filter { $0.date >= since && $0.date <= Date() && $0.result.metadata?.algorithmVersion == 2 }
                .compactMap { $0.result.metrics.first { $0.id == (volume.isLocal ? "seq-q1" : "network-adaptive") } }
                .first
        }
        result.baselineRead = recent(source)?.readMBps
        result.baselineWrite = recent(target)?.writeMBps
        return result
    }
}
