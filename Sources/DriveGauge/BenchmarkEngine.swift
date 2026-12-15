import Darwin
import Foundation

enum TestSize: Int64, CaseIterable, Identifiable, Sendable {
    case quick = 268_435_456
    case standard = 1_073_741_824
    case accurate = 4_294_967_296

    var id: Int64 { rawValue }
    var title: String {
        switch self {
        case .quick: return "256 МиБ"
        case .standard: return "1 ГиБ"
        case .accurate: return "4 ГиБ"
        }
    }
}

enum BenchmarkMode: String, CaseIterable, Identifiable, Sendable {
    case standard, maximum, applications, full
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "Стандартный"
        case .maximum: return "Максимальная скорость"
        case .applications: return "Работа приложений"
        case .full: return "Полный тест"
        }
    }
    var detail: String {
        switch self {
        case .standard: return "Последовательный 1 МиБ · QD1 · 3 прохода"
        case .maximum: return "Последовательный 1 МиБ · QD8 · 3 прохода"
        case .applications: return "Случайный 4 КиБ · QD1 и QD32 · до 10 с на фазу"
        case .full: return "Все последовательные и случайные профили"
        }
    }
}

enum BenchmarkPhase: Equatable, Sendable {
    case idle, preparing, writing, reading, stopping, finished
    case failed(String)

    var title: String {
        switch self {
        case .idle: return "ГОТОВ К ТЕСТУ"
        case .preparing: return "ПОДГОТОВКА"
        case .writing: return "ЗАПИСЬ"
        case .reading: return "ЧТЕНИЕ"
        case .stopping: return "ОСТАНОВКА"
        case .finished: return "ГОТОВО"
        case .failed: return "ОШИБКА"
        }
    }
}

struct BenchmarkUpdate: Sendable {
    let phase: BenchmarkPhase
    let currentMBps: Double
    let progress: Double
    let transferredBytes: Int64
    let totalBytes: Int64
    let elapsedSeconds: Double?
    let idleSeconds: Double?
    let stage: String
    let completedMetric: BenchmarkMetric?
    var phaseLimitSeconds: Double? = nil
    var synchronizing = false
}

struct BenchmarkMetric: Identifiable, Sendable {
    let id: String
    let title: String
    let writeMBps: Double
    let readMBps: Double
    let writeIOPS: Double
    let readIOPS: Double
    let blockSize: Int
    let queueDepth: Int
    let iterations: Int
    let writeP95ms: Double?
    let readP95ms: Double?
    let writeBytes: Int64?
    let readBytes: Int64?

    init(
        id: String, title: String, writeMBps: Double, readMBps: Double,
        writeIOPS: Double, readIOPS: Double, blockSize: Int, queueDepth: Int, iterations: Int,
        writeP95ms: Double? = nil, readP95ms: Double? = nil,
        writeBytes: Int64? = nil, readBytes: Int64? = nil
    ) {
        self.id = id
        self.title = title
        self.writeMBps = writeMBps
        self.readMBps = readMBps
        self.writeIOPS = writeIOPS
        self.readIOPS = readIOPS
        self.blockSize = blockSize
        self.queueDepth = queueDepth
        self.iterations = iterations
        self.writeP95ms = writeP95ms
        self.readP95ms = readP95ms
        self.writeBytes = writeBytes
        self.readBytes = readBytes
    }
}

struct BenchmarkResult: Sendable {
    let writeMBps: Double
    let readMBps: Double
    let metrics: [BenchmarkMetric]
    let recommendationWriteMBps: Double?
    let recommendationReadMBps: Double?
    let metadata: BenchmarkMetadata?

    init(
        writeMBps: Double, readMBps: Double, metrics: [BenchmarkMetric],
        recommendationWriteMBps: Double?, recommendationReadMBps: Double?,
        metadata: BenchmarkMetadata? = nil
    ) {
        self.writeMBps = writeMBps
        self.readMBps = readMBps
        self.metrics = metrics
        self.recommendationWriteMBps = recommendationWriteMBps
        self.recommendationReadMBps = recommendationReadMBps
        self.metadata = metadata
    }
}

struct BenchmarkMetadata: Sendable {
    let engine: String
    let fileSystem: String?
    let testedBytes: Int64?
    let writeSeconds: Double?
    let syncSeconds: Double?
    let readSeconds: Double?
    let adaptive: Bool
    let algorithmVersion: Int
}

enum BenchmarkError: LocalizedError {
    case readOnly, capacityUnavailable, cancelled
    case volumeChanged, invalidSize, fileTooLarge, invalidData, cleanupUnconfirmed(String)
    case notWritable(String)
    case notEnoughSpace(required: Int64, available: Int64)
    case posix(operation: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .readOnly: return "Том доступен только для чтения"
        case .volumeChanged: return "Том изменился или недоступен. Обновите список дисков"
        case .invalidSize: return "Некорректный объём теста"
        case .fileTooLarge: return "FAT не поддерживает файлы размером 4 ГиБ. Выберите меньший объём"
        case .cleanupUnconfirmed(let path): return "Не удалось подтвердить удаление временного файла \(path)"
        case .invalidData: return "Прочитанные данные не совпадают с записанными. Результат не сохранён"
        case .capacityUnavailable: return "Не удалось безопасно определить свободное место"
        case let .notWritable(path): return "Запись запрещена: нет доступа к \(path)"
        case let .notEnoughSpace(required, available):
            return "Недостаточно места: нужно \(Self.bytes(required)), доступно \(Self.bytes(available))"
        case let .posix(operation, code): return "\(operation): \(String(cString: strerror(code)))"
        case .cancelled: return "Тест остановлен"
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

struct Workload: Sendable {
    let id: String
    let title: String
    let blockSize: Int
    let queueDepth: Int
    let random: Bool
    let iterations: Int
}

enum BenchmarkEngine {
    typealias Reporter = @Sendable (BenchmarkUpdate) async -> Void
    static let safetyReserve: Int64 = 67_108_864

    static func preflightError(at volumeURL: URL, declaredReadOnly: Bool, byteCount: Int64) -> BenchmarkError? {
        if declaredReadOnly { return .readOnly }
        guard byteCount > 0, byteCount <= TestSize.accurate.rawValue, byteCount.isMultiple(of: 4096) else {
            return .invalidSize
        }
        let directory = writableTestDirectory(for: volumeURL)
        guard let info = FileSystemCapacity.snapshot(at: directory) else { return .capacityUnavailable }
        if volumeURL.path == "/" {
            let mount = FileSystemCapacity.string(info.f_mntonname)
            guard mount == "/" || mount == "/System/Volumes/Data" else { return .volumeChanged }
        }
        if byteCount > Int64(UInt32.max), FileSystemCapacity.string(info.f_fstypename) == "msdos" {
            return .fileTooLarge
        }
        if info.f_flags & UInt32(MNT_RDONLY) != 0 { return .readOnly }
        let fresh = URL(fileURLWithPath: directory.path, isDirectory: true)
        let values = try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let available = FileSystemCapacity.available(in: info, values: values) else { return .capacityUnavailable }
        let required = byteCount + safetyReserve
        if available < required { return .notEnoughSpace(required: required, available: available) }
        guard Darwin.access(directory.path, W_OK | X_OK) == 0,
              FileManager.default.isWritableFile(atPath: directory.path) else {
            return .notWritable(directory.path)
        }
        return nil
    }

    static func run(
        at volumeURL: URL,
        byteCount: Int64,
        mode: BenchmarkMode = .standard,
        expectedVolumeID: String? = nil,
        expectedMountID: String? = nil,
        reporter: @escaping Reporter
    ) async throws -> BenchmarkResult {
        try Task.checkCancellation()
        await reporter(.init(phase: .preparing, currentMBps: 0, progress: 0, transferredBytes: 0, totalBytes: byteCount, elapsedSeconds: nil, idleSeconds: nil, stage: "Проверка диска", completedMetric: nil))

        let fresh = URL(fileURLWithPath: volumeURL.standardizedFileURL.path, isDirectory: true)
        guard let initial = FileSystemCapacity.snapshot(at: fresh) else { throw BenchmarkError.volumeChanged }
        let mountID = FileSystemCapacity.mountID(initial)
        let values = try fresh.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeUUIDStringKey])
        guard values.volumeIsLocal != false,
              expectedMountID == nil || expectedMountID == mountID,
              expectedVolumeID == nil || expectedVolumeID == (values.volumeUUIDString ?? fresh.path)
        else { throw BenchmarkError.volumeChanged }
        let readOnly = fresh.path != "/" && values.volumeIsReadOnly == true
        if let error = preflightError(at: fresh, declaredReadOnly: readOnly, byteCount: byteCount) {
            throw error
        }

        try Task.checkCancellation()
        await reporter(.init(
            phase: .preparing, currentMBps: 0, progress: 0, transferredBytes: 0,
            totalBytes: byteCount, elapsedSeconds: nil, idleSeconds: nil,
            stage: "Выделяем место для тестового файла", completedMetric: nil
        ))
        try Task.checkCancellation()
        let directory = writableTestDirectory(for: fresh)
        let (file, fileSystem) = try createFile(in: directory, volume: fresh, mountID: mountID, byteCount: byteCount)
        var descriptor = file
        defer { if descriptor >= 0 { close(descriptor) } }
        let profiles = workloads(for: mode)
        var metrics: [BenchmarkMetric] = []
        var metadata: BenchmarkMetadata?
        for (profileIndex, workload) in profiles.enumerated() {
            var writes: [LocalSample] = []
            var reads: [LocalSample] = []
            for iteration in 0..<workload.iterations {
                try Task.checkCancellation()
                let pass = "\(workload.title) · проход \(iteration + 1)/\(workload.iterations)"
                let seed = UInt64.random(in: .min ... .max)
                if workload.random {
                    await reporter(.init(phase: .preparing, currentMBps: 0, progress: 0, transferredBytes: 0,
                                         totalBytes: byteCount, elapsedSeconds: nil, idleSeconds: nil,
                                         stage: "Выбираем случайный порядок блоков", completedMetric: nil))
                }
                let offsets = workload.random ? shuffledOffsets(byteCount: byteCount, blockSize: workload.blockSize) : nil
                let write = try await LocalTransfer(
                    descriptor: descriptor, byteCount: byteCount, workload: workload,
                    offsets: offsets, seed: seed, writing: true
                ).run(stage: pass, reporter: reporter)
                writes.append(write)
                try Task.checkCancellation()
                // Issued indexes form a prefix. All of them completed before
                // fsync, so even a timed run reads only pages from this pass.
                if workload.random {
                    await reporter(.init(phase: .preparing, currentMBps: 0, progress: 0, transferredBytes: 0,
                                         totalBytes: write.bytes, elapsedSeconds: nil, idleSeconds: nil,
                                         stage: "Перемешиваем записанные блоки для чтения", completedMetric: nil))
                }
                let readOffsets = offsets.map { $0.prefix(write.latenciesNS.count).shuffled() }
                let read = try await LocalTransfer(
                    descriptor: descriptor, byteCount: write.bytes, workload: workload,
                    offsets: readOffsets, seed: seed, writing: false
                ).run(stage: pass, reporter: reporter)
                reads.append(read)
            }

            try Task.checkCancellation()
            let write = writes.sorted { $0.mbps < $1.mbps }[writes.count / 2]
            let read = reads.sorted { $0.mbps < $1.mbps }[reads.count / 2]
            let metric = BenchmarkMetric(
                id: workload.id, title: workload.title, writeMBps: write.mbps, readMBps: read.mbps,
                writeIOPS: write.iops, readIOPS: read.iops, blockSize: workload.blockSize,
                queueDepth: workload.queueDepth, iterations: workload.iterations,
                writeP95ms: LocalSample.p95ms(writes), readP95ms: LocalSample.p95ms(reads),
                writeBytes: write.bytes, readBytes: read.bytes
            )
            if profileIndex == 0 {
                metadata = .init(engine: "local", fileSystem: fileSystem, testedBytes: read.bytes,
                                 writeSeconds: write.seconds, syncSeconds: write.syncSeconds,
                                 readSeconds: read.seconds, adaptive: workload.random, algorithmVersion: 2)
            }
            metrics.append(metric)
            await reporter(.init(
                phase: .preparing, currentMBps: read.mbps,
                progress: Double(profileIndex + 1) / Double(profiles.count),
                transferredBytes: read.bytes, totalBytes: write.bytes, elapsedSeconds: nil, idleSeconds: nil,
                stage: "Профиль завершён", completedMetric: metric
            ))
        }

        let status = close(descriptor)
        descriptor = -1
        guard status == 0 else { throw BenchmarkError.posix(operation: "Закрытие файла", code: errno) }
        try Task.checkCancellation()
        guard let primary = metrics.first else { throw BenchmarkError.cancelled }
        let stable = metrics.first { $0.id == "seq-q1" }
        let tested = primary.readBytes ?? byteCount
        await reporter(.init(phase: .finished, currentMBps: primary.readMBps, progress: 1,
                             transferredBytes: tested, totalBytes: tested, elapsedSeconds: nil,
                             idleSeconds: nil, stage: "Тест завершён", completedMetric: nil))
        try Task.checkCancellation()
        return .init(
            writeMBps: primary.writeMBps, readMBps: primary.readMBps, metrics: metrics,
            recommendationWriteMBps: stable?.writeMBps,
            recommendationReadMBps: stable?.readMBps, metadata: metadata
        )
    }

    static func writableTestDirectory(for volumeURL: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        volumeURL.standardizedFileURL.path == "/" ? homeDirectory : volumeURL
    }

    static func workloads(for mode: BenchmarkMode) -> [Workload] {
        let seqQ1 = Workload(id: "seq-q1", title: "Последовательный 1 МиБ · QD1", blockSize: 1_048_576, queueDepth: 1, random: false, iterations: 3)
        let seqQ8 = Workload(id: "seq-q8", title: "Последовательный 1 МиБ · QD8", blockSize: 1_048_576, queueDepth: 8, random: false, iterations: 3)
        let rndQ1 = Workload(id: "rnd-q1", title: "Случайный 4 КиБ · QD1", blockSize: 4_096, queueDepth: 1, random: true, iterations: 1)
        let rndQ32 = Workload(id: "rnd-q32", title: "Случайный 4 КиБ · QD32", blockSize: 4_096, queueDepth: 32, random: true, iterations: 1)
        switch mode {
        case .standard: return [seqQ1]
        case .maximum: return [seqQ8]
        case .applications: return [rndQ1, rndQ32]
        case .full: return [seqQ1, seqQ8, rndQ1, rndQ32]
        }
    }

    private static func createFile(in directory: URL, volume: URL, mountID: String, byteCount: Int64) throws -> (Int32, String) {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw BenchmarkError.posix(operation: "Открытие папки", code: errno) }
        defer { close(root) }
        var info = statfs()
        guard fstatfs(root, &info) == 0, info.f_flags & UInt32(MNT_LOCAL) != 0,
              let current = FileSystemCapacity.snapshot(at: volume), FileSystemCapacity.mountID(current) == mountID
        else { throw BenchmarkError.volumeChanged }
        // On current macOS the writable home is on the paired Data volume.
        let mount = FileSystemCapacity.string(info.f_mntonname)
        if volume.path == "/" {
            guard mount == "/" || mount == "/System/Volumes/Data" else { throw BenchmarkError.volumeChanged }
        } else {
            guard FileSystemCapacity.mountID(info) == mountID else {
                throw BenchmarkError.volumeChanged
            }
        }
        guard info.f_flags & UInt32(MNT_RDONLY) == 0 else { throw BenchmarkError.readOnly }
        guard let available = FileSystemCapacity.available(in: info, values: nil) else {
            throw BenchmarkError.capacityUnavailable
        }
        guard available >= byteCount + safetyReserve else {
            throw BenchmarkError.notEnoughSpace(required: byteCount + safetyReserve, available: available)
        }

        let name = ".drive-gauge-\(UUID().uuidString).tmp"
        let file = openat(root, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard file >= 0 else { throw BenchmarkError.posix(operation: "Создание файла", code: errno) }
        // On FAT/exFAT a truncate after unlink can leave an orphan AppleDouble
        // file. Size it while named so macOS cleans up the metadata itself.
        let fsType = FileSystemCapacity.string(info.f_fstypename)
        let sizeBeforeUnlink = fsType == "exfat" || fsType == "msdos"
        let allocation: Result<Void, Error> = Result {
            if sizeBeforeUnlink { try preallocate(descriptor: file, byteCount: byteCount) }
        }
        var owned = stat(), named = stat()
        // Detach the name before any measured transfer. Even if allocation
        // failed, only unlink the regular file we created ourselves.
        guard fstat(file, &owned) == 0, fstatat(root, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              owned.st_mode & S_IFMT == S_IFREG, owned.st_dev == named.st_dev, owned.st_ino == named.st_ino,
              owned.st_gen == named.st_gen, owned.st_nlink == 1, unlinkat(root, name, 0) == 0 else {
            close(file)
            throw BenchmarkError.cleanupUnconfirmed(directory.appendingPathComponent(name).path)
        }
        do {
            try allocation.get()
            try Task.checkCancellation()
            if !sizeBeforeUnlink { try preallocate(descriptor: file, byteCount: byteCount) }
            guard fcntl(file, F_NOCACHE, 1) == 0, fcntl(file, F_RDAHEAD, 0) == 0 else {
                throw BenchmarkError.posix(operation: "Не удалось отключить кэш или упреждающее чтение", code: errno)
            }
            return (file, fsType)
        } catch {
            close(file)
            throw error
        }
    }

    private static func preallocate(descriptor: Int32, byteCount: Int64) throws {
        var store = fstore_t(
            fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
            fst_length: off_t(byteCount), fst_bytesalloc: 0
        )
        if fcntl(descriptor, F_PREALLOCATE, &store) == -1 {
            let code = errno
            // Some removable filesystems only support ftruncate.
            if ![EINVAL, ENOTSUP, EOPNOTSUPP, ENOSYS, ENOTTY].contains(code) {
                throw BenchmarkError.posix(operation: "Резервирование места для теста", code: code)
            }
        }
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else {
            throw BenchmarkError.posix(operation: "Выделение места для теста", code: errno)
        }
    }

    static func shuffledOffsets(byteCount: Int64, blockSize: Int) -> [Int64] {
        let count = Int(byteCount / Int64(blockSize))
        return (0..<count).map { Int64($0) * Int64(blockSize) }.shuffled()
    }
}
