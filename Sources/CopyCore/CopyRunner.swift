import CryptoKit
import Darwin
import Foundation

/// A missing confirmation means read-only preflight. The helper is the only
/// process that touches the selected paths, including when a share is offline.
public struct CopyCommand: Codable, Sendable {
    public var request: CopyRequest
    public var confirmation: CopySummary?

    public init(request: CopyRequest, confirmation: CopySummary? = nil) {
        self.request = request
        self.confirmation = confirmation
    }
}

public enum CopyMessage: Codable, Sendable {
    case status(String)
    case planned(CopyRequest, CopySummary)
    case progress(CopyReport)
    case finished(CopyReport)
    case failed(String)
}

private struct RunnerError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

public enum CopyRunner {
    public static func main() {
        signal(SIGPIPE, SIG_IGN)
        let session = CopySession()
        do {
            guard let input = readLine() else { return }
            let command = try JSONDecoder().decode(CopyCommand.self, from: Data(input.utf8))
            DispatchQueue.global(qos: .userInitiated).async {
                // EOF also stops a transfer if its parent exits unexpectedly.
                session.cancel(readLine() == "pause" ? .paused : .stopped)
            }
            try session.execute(command)
        } catch {
            try? session.send(.failed(error.localizedDescription))
        }
    }
}

private final class CopySession: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: CopyState?
    private var failure: Error?
    private var lastSave = 0.0
    private var lastScan = -1.0
    private var done = false
    private let encoder = JSONEncoder()
    private var clock: Double { ProcessInfo.processInfo.systemUptime }

    func cancel(_ state: CopyState) {
        lock.withLock { cancellation = state }
    }

    private func stopped() -> Bool {
        lock.withLock { cancellation != nil || failure != nil }
    }

    func send(_ message: CopyMessage) throws {
        var data = try encoder.encode(message)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private func volumeKey(_ url: URL) throws -> String {
        let path = try CopyIO.path(url)
        guard let entry = try CopyIO.inspect(path), entry.st_mode & S_IFMT != S_IFLNK else {
            throw RunnerError("Выберите доступный файл или папку без символических ссылок — \(path)")
        }
        var info = statfs()
        guard statfs(path, &info) == 0 else {
            throw RunnerError("Нет доступа к \(url.path). Проверьте подключение и права.")
        }
        let mount = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if url.path.hasPrefix("/Volumes/"), !mount.hasPrefix("/Volumes/") {
            throw RunnerError("Том отключён. Подключите его и повторите проверку.")
        }
        if info.f_flags & UInt32(MNT_LOCAL) != 0 {
            if let uuid = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString {
                return uuid
            }
            return "mount-\(info.f_fsid.val.0)-\(info.f_fsid.val.1)"
        }
        // Do not store SMB usernames / mount credentials in history.
        let remote = withUnsafeBytes(of: info.f_mntfromname) { Data($0.prefix { $0 != 0 }) }
        return Data(SHA256.hash(data: remote)).base64EncodedString()
    }

    func execute(_ command: CopyCommand) throws {
        var request = command.request
        let paths = request.sources + [request.destination]
        let keys = try paths.map(volumeKey)
        if let pinned = request.volumeKeys, keys != pinned {
            throw RunnerError("Том изменился. Подключите исходный диск или выберите пути заново.")
        }
        request.volumeKeys = keys
        var database: URL?
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["DRIVEGAUGE_COPY_TEST_DB"] {
            database = URL(fileURLWithPath: path)
        }
        #endif
        let store = try CopyStore(databaseURL: database)
        let directory = try database?.deletingLastPathComponent() ??
            FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("DriveGauge", isDirectory: true)
        let fd = open(directory.appendingPathComponent("Copy.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RunnerError("Не удалось открыть журнал копирования.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw RunnerError("Уже выполняется другая операция копирования. Повторите проверку после её завершения.")
        }
        let taskID = request.id
        let checkpoints = try store.checkpoints(taskID)
        let cancelled: @Sendable () -> Bool = { self.stopped() }
        let plan = try CopyEngine.scan(request, checkpoints: checkpoints, stopped: cancelled) { event in
            try self.lock.withLock {
                if case let .status(text) = event, self.clock - self.lastScan > 0.18 {
                    self.lastScan = self.clock
                    try self.send(.status(text))
                }
            }
        }
        guard !stopped() else { throw CancellationError() }
        let summary = plan.summary
        guard let confirmed = command.confirmation, summary.blocked == nil,
              (confirmed.directWrite ?? false) == (summary.directWrite ?? false),
              confirmed.files == summary.files, confirmed.folders == summary.folders,
              confirmed.bytes == summary.bytes, confirmed.conflicts == summary.conflicts,
              confirmed.remainingBytes == summary.remainingBytes else {
            try send(.planned(request, summary))
            return
        }
        guard try paths.map(volumeKey) == keys else { throw RunnerError("Том изменился во время проверки.") }
        let stats = CopyStats(request: request, summary: summary)
        let initial = stats.report(state: .running)
        try store.save(initial)
        try send(.progress(initial))
        lastSave = clock
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(350), repeating: .milliseconds(350))
        timer.setEventHandler { [self] in
            lock.withLock {
                guard !done, failure == nil else { return }
                do {
                    if clock - lastSave >= 3 {
                        try store.save(stats.report(state: .running))
                        lastSave = clock
                    }
                    try send(.progress(stats.report(state: .running, compact: true)))
                } catch { failure = error }
            }
        }
        timer.resume()
        defer { timer.cancel() }
        var runError: Error?
        do {
            try CopyEngine.run(request, plan: plan, checkpoints: checkpoints, stopped: cancelled) { event in
                try self.lock.withLock {
                    if let failure = self.failure { throw failure }
                    if case let .checkpoint(record) = event {
                        do { try store.saveCheckpoint(record, id: taskID) }
                        catch { self.failure = error; throw error }
                    }
                    stats.consume(event)
                }
            }
        } catch { runError = error }
        try lock.withLock {
            done = true
            let error = failure ?? runError
            var state: CopyState = .completed
            if let error {
                if error is CancellationError, let cancellation {
                    state = cancellation
                } else {
                    stats.consume(.error(error.localizedDescription))
                    state = .failed
                }
            }
            var report = stats.report(state: state)
            if state == .completed && (report.errorCount > 0 || report.verificationErrors > 0 ||
                report.copiedFiles + summary.existingFiles + summary.skippedFiles != summary.files ||
                (request.options.verify && report.verifiedFiles != report.copiedFiles)) {
                state = .failed
                report = stats.report(state: state)
            }
            try store.save(report)
            try send(.finished(report))
        }
    }
}
