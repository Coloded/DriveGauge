import Darwin
import Foundation
import NetworkBenchmarkProtocol

private enum WorkerFailure: LocalizedError {
    case argument(String)
    case posix(String, Int32)
    case insufficientSpace(required: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case let .argument(message): return message
        case let .posix(operation, code): return "\(operation): \(String(cString: strerror(code)))"
        case let .insufficientSpace(required, available):
            return "Недостаточно места: нужно \(required) байт, доступно \(available) байт"
        }
    }
}

private struct Arguments {
    let root: URL
    let runID: UUID
    let maximumBytes: Int64
    let targetSeconds: Double
    let blockSize: Int
    let fault: String?
    let cleanupOnly: Bool
    let cleanupIdentity: String?
    let availableBytesOverride: Int64?
    let expectedFS: String?
    let expectedUUID: String?
    let expectedMount: String?

    init(_ values: [String]) throws {
        var map: [String: String] = [:]
        var index = 1
        while index + 1 < values.count {
            map[values[index]] = values[index + 1]
            index += 2
        }
        guard let root = map["--root"], let run = map["--run-id"], let runID = UUID(uuidString: run),
              let maximum = map["--max-bytes"].flatMap(Int64.init), maximum >= 8 * 1_048_576,
              maximum <= 4 * 1_073_741_824,
              let seconds = map["--target-seconds"].flatMap(Double.init), seconds.isFinite, seconds > 0,
              let block = map["--block-size"].flatMap(Int.init), block == 1_048_576 else {
            throw WorkerFailure.argument("Некорректные параметры сетевого теста")
        }
        self.root = URL(fileURLWithPath: root, isDirectory: true)
        self.runID = runID
        self.maximumBytes = maximum
        self.targetSeconds = seconds
        self.blockSize = block
        self.cleanupOnly = map["--cleanup-only"] == "1"
        self.cleanupIdentity = map["--cleanup-identity"]
        self.expectedFS = map["--expected-fs"]
        self.expectedUUID = map["--expected-uuid"]
        self.expectedMount = map["--expected-mount"]
        #if DEBUG
        self.fault = map["--fault"]
        self.availableBytesOverride = map["--available-bytes"].flatMap(Int64.init)
        #else
        self.fault = nil
        self.availableBytesOverride = nil
        #endif
    }
}

private final class Emitter {
    private let encoder = JSONEncoder()
    func send(_ event: NetworkWorkerEvent) {
        guard let data = try? encoder.encode(event) else { return }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

private func availableBytes(at directory: Int32, args: Arguments) throws -> Int64 {
    var info = statfs()
    guard fstatfs(directory, &info) == 0 else {
        throw WorkerFailure.posix("Проверка свободного места", errno)
    }
    let actualFS = withUnsafeBytes(of: info.f_fstypename) {
        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
    let changed = WorkerFailure.argument("Сетевой том изменился или недоступен. Обновите список дисков")
    if let expected = args.expectedMount, expected != "\(info.f_fsid.val.0):\(info.f_fsid.val.1)" { throw changed }
    if let expected = args.expectedFS, actualFS != expected { throw changed }
    if let expected = args.expectedUUID {
        let current = try? args.root.resourceValues(forKeys: [.volumeUUIDStringKey])
        guard current?.volumeUUIDString?.uppercased() == expected else { throw changed }
    }
    #if !DEBUG
    // Test fixtures run in a local temporary directory only in debug builds.
    if !NetworkFileSystemClassification.isRemote(actualFS), info.f_flags & UInt32(MNT_LOCAL) != 0 {
        throw changed
    }
    #endif
    let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
    guard !overflow, Int64(exactly: bytes) != nil else {
        throw WorkerFailure.argument("Не удалось безопасно определить свободное место")
    }
    return Int64(bytes)
}

private func identity(of info: stat) throws -> String {
    guard info.st_mode & S_IFMT == S_IFREG, info.st_ino != 0, info.st_nlink == 1 else {
        throw WorkerFailure.argument("Не удалось подтвердить принадлежность временного файла")
    }
    return "\(info.st_dev):\(info.st_ino):\(info.st_gen)"
}

private func identity(of fd: Int32) throws -> String {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw WorkerFailure.posix("Проверка тестового файла", errno) }
    return try identity(of: info)
}

// Keep operations anchored to the opened mount directory. A UUID alone does
// not prove ownership after a failed create, a lost mount or a replacement.
private func removeOwnedFile(directory: Int32, name: String, expected: String) throws {
    var info = stat()
    // ENOENT on the directory left behind after an unmount says nothing
    // about the file on the original server.
    guard fstat(directory, &info) == 0, expected.hasPrefix("\(info.st_dev):") else {
        throw WorkerFailure.argument("Не удалось подтвердить исходный том")
    }
    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
        if errno == ENOENT { return }
        throw WorkerFailure.posix("Проверка временного файла", errno)
    }
    guard try identity(of: info) == expected else {
        throw WorkerFailure.argument("Временный файл был заменён. Удаление отменено")
    }
    if unlinkat(directory, name, 0) != 0, errno != ENOENT {
        throw WorkerFailure.posix("Удаление временного файла", errno)
    }
}

private func requestUncached(_ fd: Int32) {
    if fcntl(fd, F_NOCACHE, 1) == -1 {
        let code = errno
        FileHandle.standardError.write(Data("F_NOCACHE errno=\(code)\n".utf8))
    }
}

private func elapsed(_ start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
}

private func writeBlock(_ fd: Int32, buffer: UnsafeRawPointer, count: Int, offset: Int64) throws -> Int {
    var done = 0
    while done < count {
        let result = pwrite(fd, buffer.advanced(by: done), count - done, off_t(offset + Int64(done)))
        if result < 0, errno == EINTR { continue }
        guard result > 0 else { throw WorkerFailure.posix("Ошибка записи", result == 0 ? EIO : errno) }
        done += result
    }
    return done
}

private func readBlock(_ fd: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: Int64) throws -> Int {
    var done = 0
    while done < count {
        let result = pread(fd, buffer.advanced(by: done), count - done, off_t(offset + Int64(done)))
        if result < 0, errno == EINTR { continue }
        guard result > 0 else { throw WorkerFailure.posix("Ошибка чтения", result == 0 ? EIO : errno) }
        done += result
    }
    return done
}

private struct Transfer {
    let bytes: Int64
    let seconds: Double
    var p95ms: Double? = nil
    var rate: Double { Double(bytes) / 1_000_000 / max(seconds, 0.000_001) }
}

private func transfer(
    _ fd: Int32, args: Arguments, emitter: Emitter, buffer: UnsafeMutableRawPointer,
    writing: Bool, probe: Bool, target: Int64, seed: UInt64
) throws -> Transfer {
    let stage = writing ? (probe ? "Пробная запись" : "Основная запись")
                        : (probe ? "Пробное чтение" : "Сетевое чтение")
    let kind: NetworkEventKind = writing ? .writing : .reading
    let limit = writing && !probe ? args.targetSeconds : nil
    let run = args.runID.uuidString
    emitter.send(.init(kind: kind, runID: run, transferredBytes: 0, totalBytes: target,
                       currentMBps: 0, averageMBps: 0, elapsedSeconds: 0, idleSeconds: 0,
                       phaseLimitSeconds: limit, message: stage))
    var sample = ThroughputWindow()
    // The 4 GiB cap at 1 MiB per block limits this to 4096 samples.
    var latencies: [UInt64] = []
    latencies.reserveCapacity(Int(target) / args.blockSize)
    var done: Int64 = 0
    var seconds = 0.0
    var lastReport = 0.0
    let started = DispatchTime.now().uptimeNanoseconds
    while done < target {
        let count = min(args.blockSize, Int(target - done))
        // A unique tag on every page avoids repeating identical 4 KiB pages
        // on deduplicating storage. Readback checks tags, not a full checksum.
        if !writing {
            let before = DispatchTime.now().uptimeNanoseconds
            _ = try readBlock(fd, buffer: buffer, count: count, offset: done)
            latencies.append(DispatchTime.now().uptimeNanoseconds - before)
            #if DEBUG
            if !probe && args.fault == "badtag" {
                buffer.storeBytes(of: (~seed).littleEndian, as: UInt64.self)
            }
            #endif
        }
        for page in stride(from: 0, to: count, by: 4_096) {
            let tag = (seed ^ UInt64(done + Int64(page))).littleEndian
            if writing {
                buffer.storeBytes(of: tag, toByteOffset: page, as: UInt64.self)
            } else if buffer.load(fromByteOffset: page, as: UInt64.self) != tag {
                throw WorkerFailure.argument("Данные при чтении не совпали с записанным образцом")
            }
        }
        if writing {
            let before = DispatchTime.now().uptimeNanoseconds
            _ = try writeBlock(fd, buffer: buffer, count: count, offset: done)
            latencies.append(DispatchTime.now().uptimeNanoseconds - before)
        }
        done += Int64(count)
        seconds = elapsed(started)
        let finished = done == target || (writing && !probe && seconds >= args.targetSeconds)
        if finished || seconds - lastReport >= 0.1 {
            let speed = sample.measure(bytes: done, seconds: seconds)
            emitter.send(.init(kind: kind, runID: run, transferredBytes: done, totalBytes: finished ? done : target,
                               currentMBps: speed.current, averageMBps: speed.average,
                               elapsedSeconds: seconds, idleSeconds: 0, phaseLimitSeconds: limit, message: stage))
            lastReport = seconds
        }
        if finished { break }
    }
    let rank = (latencies.count * 95 + 99) / 100
    let percentile = rank > 0 ? Double(latencies.sorted()[rank - 1]) / 1_000_000 : nil
    return Transfer(bytes: done, seconds: seconds, p95ms: percentile)
}

private func run(_ args: Arguments, emitter: Emitter) throws {
    let run = args.runID.uuidString
    let fileURL = args.root.appendingPathComponent(".drive-gauge-\(run).tmp", isDirectory: false)
    guard NetworkBenchmarkPlanning.isSafeTemporaryFile(fileURL, root: args.root, runID: args.runID) else {
        throw WorkerFailure.argument("Небезопасный путь временного файла")
    }
    let directory = open(args.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard directory >= 0 else { throw WorkerFailure.posix("Сетевой том недоступен", errno) }
    defer { close(directory) }
    let name = fileURL.lastPathComponent
    if args.cleanupOnly {
        guard let expected = args.cleanupIdentity else {
            throw WorkerFailure.argument("Нет подтверждения создания файла")
        }
        _ = try availableBytes(at: directory, args: args)
        try removeOwnedFile(directory: directory, name: name, expected: expected)
        emitter.send(.init(kind: .cleanupCompleted, runID: run, temporaryPath: fileURL.path))
        return
    }

    let available: Int64
    if let override = args.availableBytesOverride { available = override }
    else { available = try availableBytes(at: directory, args: args) }
    let minimum = Int64(max(args.blockSize, 8 * 1_048_576))
    let required = minimum + NetworkBenchmarkPlanning.safetyReserve
    guard available >= required else { throw WorkerFailure.insufficientSpace(required: required, available: available) }

    var fd = openat(directory, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw WorkerFailure.posix("Создание тестового файла", errno) }
    defer { if fd >= 0 { close(fd) } }
    let owned: String
    do { owned = try identity(of: fd) }
    catch { throw WorkerFailure.argument("Не удалось проверить созданный файл \(name). Проверьте его вручную") }
    var cleaned = false
    defer {
        if !cleaned, (try? removeOwnedFile(directory: directory, name: name, expected: owned)) != nil {
            emitter.send(.init(kind: .cleanupCompleted, runID: run, temporaryPath: fileURL.path))
        }
    }

    emitter.send(.init(kind: .ready, runID: run, temporaryPath: fileURL.path, temporaryIdentity: owned))
    requestUncached(fd)
    if args.fault == "corrupt" {
        FileHandle.standardOutput.write(Data("{invalid-json}\n".utf8))
    } else if args.fault == "wrongid" {
        emitter.send(.init(kind: .writing, runID: UUID().uuidString, transferredBytes: 1, totalBytes: 2))
    } else if args.fault == "crash" {
        Darwin.exit(70)
    } else if args.fault == "stall" {
        sleep(120)
    } else if args.fault == "stubborn" {
        signal(SIGTERM, SIG_IGN)
        sleep(120)
    } else if args.fault == "enospc" {
        throw WorkerFailure.posix("Ошибка записи", ENOSPC)
    }

    guard let buffer = malloc(args.blockSize) else { throw WorkerFailure.posix("Выделение буфера", ENOMEM) }
    defer { free(buffer) }
    arc4random_buf(buffer, args.blockSize)

    let seed = UInt64.random(in: .min ... .max)
    let probeTarget: Int64 = 4 * 1_048_576
    emitter.send(.init(kind: .probeStarted, runID: run, transferredBytes: 0, totalBytes: probeTarget, temporaryPath: fileURL.path))
    let probeWrite = try transfer(fd, args: args, emitter: emitter, buffer: buffer,
                                  writing: true, probe: true, target: probeTarget, seed: ~seed)
    emitter.send(.init(kind: .syncing, runID: run, transferredBytes: probeTarget, totalBytes: probeTarget,
                       currentMBps: 0, elapsedSeconds: probeWrite.seconds,
                       temporaryPath: fileURL.path, message: "Подтверждаем пробную запись"))
    let probeSync = DispatchTime.now().uptimeNanoseconds
    guard fsync(fd) == 0 else { throw WorkerFailure.posix("Синхронизация пробного файла", errno) }
    let probeWriteRate = Transfer(bytes: probeTarget, seconds: probeWrite.seconds + elapsed(probeSync)).rate
    let probeRead = try transfer(fd, args: args, emitter: emitter, buffer: buffer,
                                 writing: false, probe: true, target: probeTarget, seed: ~seed)
    let target = NetworkBenchmarkPlanning.adaptiveByteCount(
        probeMBps: min(probeWriteRate, probeRead.rate), targetSeconds: args.targetSeconds,
        minimumBytes: minimum, maximumBytes: args.maximumBytes,
        availableBytes: available, blockSize: args.blockSize
    )
    guard target >= Int64(args.blockSize) else { throw WorkerFailure.insufficientSpace(required: required, available: available) }
    guard ftruncate(fd, 0) == 0 else { throw WorkerFailure.posix("Подготовка тестового файла", errno) }

    let write = try transfer(fd, args: args, emitter: emitter, buffer: buffer,
                             writing: true, probe: false, target: target, seed: seed)
    emitter.send(.init(kind: .syncing, runID: run, transferredBytes: write.bytes, totalBytes: write.bytes,
                       currentMBps: 0, elapsedSeconds: write.seconds, idleSeconds: 0,
                       temporaryPath: fileURL.path, message: "Ожидаем подтверждение сервера"))
    let syncStart = DispatchTime.now().uptimeNanoseconds
    guard fsync(fd) == 0 else { throw WorkerFailure.posix("Синхронизация с сервером", errno) }
    let syncSeconds = elapsed(syncStart)
    let confirmed = Transfer(bytes: write.bytes, seconds: write.seconds + syncSeconds)
    emitter.send(.init(kind: .writing, runID: run, transferredBytes: write.bytes, totalBytes: write.bytes,
                       currentMBps: confirmed.rate, elapsedSeconds: confirmed.seconds, idleSeconds: 0,
                       message: "Запись подтверждена сервером"))

    let closeStatus = close(fd)
    fd = -1
    guard closeStatus == 0 else { throw WorkerFailure.posix("Закрытие записанного файла", errno) }
    fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw WorkerFailure.posix("Повторное открытие файла для чтения", errno) }
    guard try identity(of: fd) == owned else { throw WorkerFailure.argument("Тестовый файл был заменён") }
    requestUncached(fd)
    _ = fcntl(fd, F_RDAHEAD, 0)

    let read = try transfer(fd, args: args, emitter: emitter, buffer: buffer,
                            writing: false, probe: false, target: write.bytes, seed: seed)
    let readStatus = close(fd)
    fd = -1
    guard readStatus == 0 else { throw WorkerFailure.posix("Закрытие прочитанного файла", errno) }
    try removeOwnedFile(directory: directory, name: name, expected: owned)
    cleaned = true
    emitter.send(.init(kind: .cleanupCompleted, runID: run, temporaryPath: fileURL.path))
    emitter.send(.init(kind: .completed, runID: run, transferredBytes: read.bytes, totalBytes: write.bytes,
                       currentMBps: read.rate, averageMBps: read.rate, elapsedSeconds: read.seconds,
                       writeMBps: confirmed.rate, readMBps: read.rate, writeSeconds: confirmed.seconds,
                       syncSeconds: syncSeconds, readSeconds: read.seconds,
                       writeP95ms: write.p95ms, readP95ms: read.p95ms, temporaryPath: fileURL.path))
}

private let emitter = Emitter()
do {
    let arguments = try Arguments(CommandLine.arguments)
    do {
        try run(arguments, emitter: emitter)
    } catch {
        emitter.send(.init(kind: .failed, runID: arguments.runID.uuidString,
                           message: error.localizedDescription,
                           errorCode: (error as? WorkerFailure).flatMap {
                               if case let .posix(_, code) = $0 { return code }
                               return nil
                           }))
        Darwin.exit(1)
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    Darwin.exit(64)
}
