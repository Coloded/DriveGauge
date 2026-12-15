import CryptoKit
import Darwin
import Foundation

final class CopyEvents: @unchecked Sendable {
    private let lock = NSLock()
    private let stopped: @Sendable () -> Bool
    private let emit: @Sendable (CopyEvent) throws -> Void
    private var failure: Error?

    init(stopped: @escaping @Sendable () -> Bool, emit: @escaping @Sendable (CopyEvent) throws -> Void) {
        self.stopped = stopped
        self.emit = emit
    }

    func check() throws {
        if let failure = lock.withLock({ failure }) { throw failure }
        if stopped() { throw CancellationError() }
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
    private var next = 0
    private var failure: Error?
    private var lastStatus = -1.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(request: CopyRequest, plan: CopyPlan, events: CopyEvents) {
        self.request = request
        self.plan = plan
        self.events = events
        throttle = RateLimit(request.options.limitMBps)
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
        // Large files are sequential. Many small files benefit from overlapping
        // directory and network round trips. Avoid competing seeks on one disk.
        let small = plan.items.filter { $0.source.size < CopyEngine.smallFileLimit }
        for item in plan.items where item.source.size >= CopyEngine.smallFileLimit {
            try copy(item)
        }
        if !small.isEmpty {
            let auto = plan.summary.sameVolume ? 1 : (plan.summary.isNetwork ? 4 : 2)
            let configured = request.options.threads == 0 ? auto : request.options.threads
            let count = max(1, min(8, configured, small.count))
            try events.send(.status("Копирование небольших файлов · потоков \(count)"))
            DispatchQueue.concurrentPerform(iterations: count) { _ in
                while let item = self.take(small) {
                    do { try self.copy(item) }
                    catch {
                        self.lock.withLock { if self.failure == nil { self.failure = error } }
                        return
                    }
                }
            }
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

    private func take(_ items: [CopyItem]) -> CopyItem? {
        lock.withLock {
            guard failure == nil, next < items.count else { return nil }
            defer { next += 1 }
            return items[next]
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
        guard let parentID = directories[item.parent] else { throw CopyFailure("Папка недоступна — \(item.parent)") }
        let parent = try CopyIO.directory(item.parent, expected: parentID)
        defer { close(parent) }
        let source = try CopyIO.readFile(item.path, expected: item.source)
        defer { close(source) }
        let dates = try CopyIO.info(source)
        let size = item.source.size
        let temporary = record?.temporaryID ?? UUID()
        let name = ".drivegauge-\(temporary.uuidString).partial"
        let flags = O_RDWR | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
        var file = openat(parent, name, record == nil ? flags | O_CREAT | O_EXCL : flags, 0o600)
        guard file >= 0 else { throw CopyFailure("Временная копия \(name)", errno) }
        defer { if file >= 0 { close(file) } }
        let fileData = try CopyIO.info(file)
        let identity = CopyIdentity(fileData)
        guard fileData.st_mode & S_IFMT == S_IFREG, fileData.st_ino != 0, fileData.st_nlink == 1,
              fileData.st_dev == parentID.device, fileData.st_size >= 0, fileData.st_size <= size,
              record == nil || identity == record?.identity,
              sent != nil || item.partialStamp == nil || item.partialStamp == CopyStamp(fileData) else {
            throw CopyFailure("Временная копия заменена — \(name)")
        }

        var offset = fileData.st_size
        var hash = SHA256()
        if let record {
            guard let verified = try CopyIO.compare(source, file, length: offset, expected: record,
                                                    poll: { try self.verifying(item.path, offset: $0) })
            else { throw CopyFailure("Проверка временной копии не пройдена — \(name)") }
            hash = verified
            try CopyIO.check(file, expected: CopyStamp(fileData))
            try events.send(.status("Копирование"))
        }
        if sent == nil { sent = offset }
        var lastProgress = now
        var lastCheckpoint = now
        func progress() throws {
            let delta = offset - (sent ?? 0)
            guard delta > 0 else { return }
            try events.send(.progress(path: item.path, size: size, bytes: delta))
            sent = offset
            lastProgress = now
        }
        func checkpoint(completed: Bool, persist: Bool) throws {
            let value = CopyCheckpoint(key: item.path, requestID: request.id, source: item.source, target: item.target,
                                       temporaryID: temporary, identity: identity, bytes: offset,
                                       digest: CopyIO.digest(hash), completed: completed)
            record = value
            if persist { try events.send(.checkpoint(value)) }
            lastCheckpoint = now
        }
        let persist = request.options.resume
        if record == nil { try checkpoint(completed: false, persist: persist) }
        if size >= CopyEngine.smallFileLimit { try events.send(.progress(path: item.path, size: size, bytes: 0)) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: CopyIO.block, alignment: 16384)
        defer { buffer.deallocate() }
        do {
            var nextSpaceCheck = offset
            while offset < size {
                try events.check()
                if offset >= nextSpaceCheck {
                    try CopyIO.checkSpace(parent, bytes: size - offset)
                    nextSpaceCheck = offset + min(size - offset, 64 * 1024 * 1024)
                }
                let length = Int(min(Int64(CopyIO.block), size - offset))
                try CopyIO.read(source, buffer: buffer, offset: offset, count: length)
                try throttle.wait(for: length, events: events)
                try events.check()
                var done = 0
                while done < length {
                    let start = buffer.advanced(by: done)
                    let count = pwrite(file, start, length - done, offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw CopyFailure("Ошибка записи", count == 0 ? EIO : errno) }
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: start, count: count))
                    offset += Int64(count)
                    done += count
                }
                if now - lastProgress >= 0.1 { try progress() }
                if persist && now - lastCheckpoint >= 3 {
                    try CopyIO.sync(file)
                    try checkpoint(completed: false, persist: true)
                }
            }
            try progress()
            try events.check()
            try CopyIO.check(source, expected: item.source)
            if request.options.preserveDates && !CopyIO.setDates(file, from: dates) {
                try events.send(.warning("Не все даты сохранены — \(item.path)"))
            }
            try CopyIO.sync(file)
            try events.check()
        } catch {
            try progress()
            if persist, (try? CopyIO.sync(file)) != nil { try checkpoint(completed: false, persist: true) }
            throw error
        }
        let closed = close(file)
        file = -1
        guard closed == 0 else { throw CopyFailure("Закрытие временной копии", errno) }
        guard let current = try CopyIO.inspect(name, at: parent), current.st_nlink == 1,
              current.st_mode & S_IFMT == S_IFREG, current.st_size == size, CopyIdentity(current) == identity else {
            throw CopyFailure("Не удалось подтвердить временную копию — \(name)")
        }
        try CopyIO.check(source, expected: item.source)
        guard let currentSource = try CopyIO.inspect(item.path), CopyStamp(currentSource) == item.source else {
            throw CopyFailure("Путь к исходному файлу изменился")
        }
        try events.check()
        try CopyIO.publish(parent, parent: item.parent, name: name, as: item.name)
        guard let result = try CopyIO.inspect(item.name, at: parent), result.st_mode & S_IFMT == S_IFREG,
              result.st_size == size else { throw CopyFailure("Файл назначения недоступен") }
        try checkpoint(completed: true, persist: persist)
        return CopyStamp(result)
    }
}
