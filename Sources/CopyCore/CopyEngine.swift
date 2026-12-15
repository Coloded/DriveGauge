import CryptoKit
import Darwin
import Foundation

final class CopyEvents: @unchecked Sendable {
    private let lock = NSLock()
    private let stopped: @Sendable () -> Bool
    private let emit: @Sendable (CopyEvent) throws -> Void
    private var failure: Error?
    private var cancelled = false

    init(stopped: @escaping @Sendable () -> Bool, emit: @escaping @Sendable (CopyEvent) throws -> Void) {
        self.stopped = stopped
        self.emit = emit
    }

    func cancelTransfer() { lock.withLock { cancelled = true } }

    func check() throws {
        if let failure = lock.withLock({ failure }) { throw failure }
        if lock.withLock({ cancelled }) || stopped() { throw CancellationError() }
    }

    func send(_ event: CopyEvent) throws {
        try lock.withLock {
            if let failure { throw failure }
            do { try emit(event) }
            catch { failure = error; throw error }
        }
    }
}

enum CopyEngine {
    static let smallFileLimit: Int64 = 8 * 1024 * 1024

    static func scan(_ request: CopyRequest, checkpoints: [String: CopyCheckpoint],
                     stopped: @escaping @Sendable () -> Bool,
                     emit: @escaping @Sendable (CopyEvent) throws -> Void) throws -> CopyPlan {
        let events = CopyEvents(stopped: stopped, emit: emit)
        try events.check()
        return try CopyPlanner(request: request, checkpoints: checkpoints, events: events).scan()
    }

    static func run(_ request: CopyRequest, plan: CopyPlan, checkpoints: [String: CopyCheckpoint],
                    stopped: @escaping @Sendable () -> Bool,
                    emit: @escaping @Sendable (CopyEvent) throws -> Void) throws {
        if let message = plan.summary.blocked { throw CopyFailure(message) }
        let events = CopyEvents(stopped: stopped, emit: emit)
        let session = TransferSession(request: request, plan: plan, events: events)
        try session.run()
    }
}

// One shared timetable, so a four-worker transfer still obeys the user's
// aggregate limit. Sleeping does not hold the state or event lock.
private final class RateLimit {
    private let lock = NSLock()
    private var next = 0.0
    private let rate: Double

    init(_ mbps: Int) { rate = Double(min(max(0, mbps), 10_000)) * 1_000_000 }

    func wait(for count: Int, events: CopyEvents) throws {
        guard rate > 0 else { return }
        let deadline = lock.withLock {
            next = max(next, ProcessInfo.processInfo.systemUptime) + Double(count) / rate
            return next
        }
        try Self.sleep(until: deadline, events: events)
    }

    static func sleep(until deadline: Double, events: CopyEvents) throws {
        while true {
            try events.check()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return }
            Thread.sleep(forTimeInterval: min(0.05, remaining))
        }
    }
}

private final class TransferSession: @unchecked Sendable {
    let request: CopyRequest
    let plan: CopyPlan
    let events: CopyEvents
    let throttle: RateLimit
    private var directories: [String: CopyIdentity] = [:]
    private var created: [CopyFolder] = []
    private let lock = NSLock()
    private var completed: [(CopyItem, CopyStamp)] = []
    private let group = DispatchGroup()
    private var scheduler: CopyScheduler
    private var failure: Error?
    private var lastStatus = -1.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(request: CopyRequest, plan: CopyPlan, events: CopyEvents) {
        self.request = request
        self.plan = plan
        self.events = events
        throttle = RateLimit(request.options.limitMBps)
        scheduler = CopyScheduler(count: plan.items.count, threads: request.options.threads,
                                  sameVolume: plan.summary.sameVolume, limitMBps: request.options.limitMBps)
    }

    private func prepare() throws {
        let root = try CopyIO.directory(plan.destination, expected: plan.root)
        defer { close(root) }
        try CopyIO.checkSpace(root, bytes: plan.summary.remainingBytes)
        directories[plan.destination] = plan.root
        for (index, folder) in plan.folders.enumerated() {
            try events.check()
            if now - lastStatus >= 1 {
                lastStatus = now
                try events.send(.status("Подготовка папок · \(index + 1) из \(plan.folders.count)"))
            }
            let parent = (folder.path as NSString).deletingLastPathComponent
            guard let parentID = directories[parent] else { throw CopyFailure("Папка недоступна — \(parent)") }
            let fd = try CopyIO.directory(parent, expected: parentID)
            defer { close(fd) }
            let name = (folder.path as NSString).lastPathComponent
            if folder.existing == nil {
                if plan.direct { try CopyIO.checkMetadataPeers(name, at: fd, path: folder.path) }
                guard mkdirat(fd, name, 0o700) == 0 else { throw CopyFailure("Создание \(folder.path)", errno) }
                created.append(folder)
            }
            guard let data = try CopyIO.inspect(name, at: fd), data.st_mode & S_IFMT == S_IFDIR,
                  data.st_dev == plan.root.device, folder.existing == nil || folder.existing == CopyIdentity(data)
            else { throw CopyFailure("Папка назначения была заменена — \(folder.path)") }
            directories[folder.path] = CopyIdentity(data)
        }
    }

    func run() throws {
        try events.check()
        try prepare()
        try events.send(.status("Копирование"))
        if !plan.items.isEmpty {
            try schedule(scheduler.workers)
            group.wait()
            if let failure { throw failure }
        }
        try events.check()
        if request.options.preserveDates {
            for (index, folder) in created.reversed().enumerated() {
                try events.check()
                if now - lastStatus >= 1 {
                    lastStatus = now
                    try events.send(.status("Сохранение дат папок · \(index + 1) из \(created.count)"))
                }
                let fd = try CopyIO.directory(folder.path, expected: directories[folder.path])
                defer { close(fd) }
                if !CopyIO.setDates(fd, from: folder.dates) {
                    try events.send(.warning("Не все даты сохранены — \(folder.path)"))
                }
            }
        }
        if request.options.verify {
            for (item, target) in completed {
                try events.check()
                try events.send(.verifying(item.path))
                do {
                    let source = try CopyIO.readFile(item.path, expected: item.source)
                    defer { close(source) }
                    let file = try CopyIO.readFile(item.target, expected: target)
                    defer { close(file) }
                    let same = try CopyIO.compare(source, file, length: item.source.size) {
                        try self.verifying(item.path, offset: $0)
                    }
                    try CopyIO.check(source, expected: item.source)
                    try CopyIO.check(file, expected: target)
                    try events.send(.verified(path: item.path, matched: same != nil))
                } catch let error as CopyFailure {
                    try events.send(.error("Проверка \(item.path) — \(error.localizedDescription)"))
                }
            }
            try events.send(.verificationFinished)
        }
        try events.check()
    }

    private var singleWorker: Bool {
        lock.withLock { scheduler.singleWorker }
    }

    // A worker can start another file during a long transfer. All submissions
    // after the initial batch happen before the submitting task leaves the group.
    private func schedule(_ changed: Int?) throws {
        try events.check()
        if let changed { try events.send(.workers(changed)) }
        lock.withLock {
            while failure == nil, let index = scheduler.take(at: now) {
                DispatchQueue.global(qos: .userInitiated).async(group: group) {
                    self.runItem(index)
                }
            }
        }
    }

    private func runItem(_ index: Int) {
        do {
            let start = now
            try copy(plan.items[index])
            let changed = lock.withLock { scheduler.finished(seconds: now - start, at: now) }
            try schedule(changed)
        } catch {
            lock.withLock { if failure == nil || failure is CancellationError { failure = error } }
            events.cancelTransfer()
        }
    }

    private func transferred(_ count: Int, seconds: Double) throws {
        let changed = lock.withLock { scheduler.transferred(count, seconds: seconds, at: now) }
        if let changed {
            try schedule(changed)
        }
    }

    private func verifying(_ path: String, offset: Int64) throws {
        try events.check()
        let display = lock.withLock {
            guard now - lastStatus >= 1 else { return false }
            lastStatus = now
            return true
        }
        if display { try events.send(.status("SHA-256 · \(offset) байт · \(path)")) }
    }

    private func copy(_ item: CopyItem) throws {
        defer { try? events.send(.stageEnded(path: item.path)) }
        let start = now
        var record = item.partial
        var sent: Int64?
        var retries = 0
        while true {
            try events.check()
            do {
                let stamp = try attempt(item, record: &record, sent: &sent)
                if request.options.verify { lock.withLock { completed.append((item, stamp)) } }
                try events.send(.copied(path: item.path, size: item.source.size, seconds: now - start))
                return
            } catch let error as CopyFailure {
                let text = "\(item.path) — \(error.localizedDescription)"
                if error.retryable && retries < min(5, request.options.retries) {
                    retries += 1
                    try events.send(.retry("Попытка \(retries) · \(text)"))
                    try events.send(.stage(path: item.path, action: .retrying))
                    try RateLimit.sleep(until: now + min(4, 0.25 * pow(2, Double(retries - 1))), events: events)
                } else if error.code == ENOSPC || error.code == EDQUOT || error.code == EROFS {
                    throw CopyFailure(text)
                } else {
                    try events.send(.error(text))
                    return
                }
            }
        }
    }

    private func attempt(_ item: CopyItem, record: inout CopyCheckpoint?, sent: inout Int64?) throws -> CopyStamp {
        func stage(_ action: CopyAction) throws {
            try events.send(.stage(path: item.path, action: action))
        }
        try stage(.reading)
        guard let parentID = directories[item.parent] else { throw CopyFailure("Папка недоступна — \(item.parent)") }
        let parent = try CopyIO.directory(item.parent, expected: parentID)
        defer { close(parent) }
        let source = try CopyIO.readFile(item.path, expected: item.source)
        defer { close(source) }
        let dates = try CopyIO.info(source)
        let size = item.source.size
        let temporary = record?.temporaryID ?? UUID()
        let name = plan.direct ? item.name : ".drivegauge-\(temporary.uuidString).partial"
        let path = (item.parent as NSString).appendingPathComponent(name)
        if plan.direct && record == nil { try CopyIO.checkMetadataPeers(name, at: parent, path: path) }
        let flags = O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | (plan.direct ? O_APPEND : 0)
        var file = openat(parent, name, record == nil ? flags | O_CREAT | O_EXCL : flags, 0o600)
        guard file >= 0 else { throw CopyFailure("Открытие копии \(name)", errno) }
        defer { if file >= 0 { close(file) } }
        let fileData = try CopyIO.info(file)
        let identity = CopyIdentity(fileData)
        guard fileData.st_mode & S_IFMT == S_IFREG, fileData.st_ino != 0, fileData.st_nlink == 1,
              fileData.st_dev == parentID.device, fileData.st_size >= 0, fileData.st_size <= size,
              record != nil || fileData.st_size == 0,
              record == nil || identity == record?.identity,
              !plan.direct || record == nil || record?.savedStamp == CopyStamp(fileData),
              sent != nil || item.partialStamp == nil || item.partialStamp == CopyStamp(fileData) else {
            throw CopyIdentityError(path: path, reason: "Копия изменилась после проверки.")
        }

        var offset = fileData.st_size
        var hash = SHA256()
        if let record {
            try stage(.checking)
            guard let verified = try CopyIO.compare(source, file, length: offset, expected: record,
                                                    poll: { try self.verifying(item.path, offset: $0) })
            else { throw CopyFailure("Проверка временной копии не пройдена — \(name)") }
            hash = verified
            try CopyIO.check(file, expected: CopyStamp(fileData))
            try events.send(.status("Копирование"))
        }
        if sent == nil { sent = offset }
        var lastProgress = now
        var sync = CopySyncPolicy(offset: offset, now: now)
        func progress() throws {
            let delta = offset - (sent ?? 0)
            guard delta > 0 else { return }
            try events.send(.progress(path: item.path, size: size, bytes: delta))
            sent = offset
            lastProgress = now
        }
        func checkpoint(completed: Bool, persist: Bool, stamp: CopyStamp) throws {
            let value = CopyCheckpoint(key: item.path, requestID: request.id, source: item.source, target: item.target,
                                       temporaryID: temporary, identity: stamp.id, bytes: offset,
                                       digest: CopyIO.digest(hash), completed: completed,
                                       direct: plan.direct, savedStamp: stamp)
            record = value
            if persist { try events.send(.checkpoint(value)) }
        }
        let persist = request.options.resume
        func confirm() throws -> CopyStamp {
            try CopyIO.confirmed(file, in: parent, name: name, path: path,
                                 original: identity, size: offset, direct: plan.direct)
        }
        var synced = false
        func flush() throws {
            try progress()
            guard !synced else { return }
            try stage(.syncing)
            let start = now
            try CopyIO.sync(file)
            synced = true
            sync.record(offset: offset, started: start, finished: now)
            try stage(offset == size ? .publishing : .writing)
        }
        if record == nil { try checkpoint(completed: false, persist: persist, stamp: CopyStamp(fileData)) }
        if size >= CopyEngine.smallFileLimit { try events.send(.progress(path: item.path, size: size, bytes: 0)) }
        let buffers = CopyBuffers(fd: source, size: size)
        defer { buffers.drain() }
        do {
            var nextSpaceCheck = offset
            while offset < size {
                try events.check()
                if offset >= nextSpaceCheck {
                    try CopyIO.checkSpace(parent, bytes: size - offset)
                    nextSpaceCheck = offset + min(size - offset, 64 * 1024 * 1024)
                }
                let length = Int(min(Int64(CopyIO.block), size - offset))
                try stage(.reading)
                let blockStarted = now
                let buffer = try buffers.next(offset: offset, count: length,
                                              prefetch: size >= CopyEngine.smallFileLimit && singleWorker)
                if request.options.limitMBps > 0 { try stage(.throttling) }
                try throttle.wait(for: length, events: events)
                try events.check()
                try stage(.writing)
                var done = 0
                while done < length {
                    let start = buffer.advanced(by: done)
                    // A visible exFAT copy is append-only, including on resume.
                    let count = plan.direct ? Darwin.write(file, start, length - done)
                                            : pwrite(file, start, length - done, offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw CopyFailure("Ошибка записи", count == 0 ? EIO : errno) }
                    synced = false
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: start, count: count))
                    offset += Int64(count)
                    done += count
                }
                try transferred(length, seconds: now - blockStarted)
                if now - lastProgress >= 0.1 { try progress() }
                if persist && offset < size && sync.due(offset: offset, now: now) {
                    try flush()
                    try checkpoint(completed: false, persist: true, stamp: confirm())
                }
            }
            try progress()
            try events.check()
            try CopyIO.check(source, expected: item.source)
            if request.options.preserveDates && !CopyIO.setDates(file, from: dates) {
                try events.send(.warning("Не все даты сохранены — \(item.path)"))
            }
            try flush()
            try events.check()
        } catch {
            try progress()
            // Keep the correct identity for an in-process retry even when
            // saving resume points to SQLite is disabled. A failed flush must
            // never be reported as a successful pause.
            if persist || error is CancellationError || (error as? CopyFailure)?.retryable == true {
                do {
                    try flush()
                    try checkpoint(completed: false, persist: persist, stamp: confirm())
                } catch let failure as CopyFailure {
                    throw CopyIdentityError(path: path, reason: "Не удалось сохранить данные для продолжения. \(failure.localizedDescription)")
                }
            }
            throw error
        }
        try stage(.publishing)
        let stamp = try confirm()
        let closed = close(file)
        file = -1
        guard closed == 0 else { throw CopyFailure("Закрытие временной копии", errno) }
        guard let current = try CopyIO.inspect(name, at: parent), current.st_nlink == 1,
              current.st_mode & S_IFMT == S_IFREG, current.st_size == size, CopyIdentity(current) == stamp.id else {
            throw CopyIdentityError(path: path, reason: "После закрытия изменилось имя, содержимое или число ссылок.")
        }
        try CopyIO.check(source, expected: item.source)
        guard let currentSource = try CopyIO.inspect(item.path), CopyStamp(currentSource) == item.source else {
            throw CopyFailure("Путь к исходному файлу изменился")
        }
        try events.check()
        if !plan.direct { try CopyIO.publish(parent, parent: item.parent, name: name, as: item.name) }
        guard let result = try CopyIO.inspect(item.name, at: parent), result.st_mode & S_IFMT == S_IFREG,
              result.st_nlink == 1, result.st_size == size, CopyIdentity(result) == stamp.id else {
            throw CopyIdentityError(path: item.target, reason: "Файл назначения недоступен или изменился.")
        }
        try checkpoint(completed: true, persist: persist, stamp: CopyStamp(result))
        return CopyStamp(result)
    }
}
