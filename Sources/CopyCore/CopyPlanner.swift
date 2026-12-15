import CryptoKit
import Darwin
import Foundation

struct CopyCheckpoint: Codable, Sendable {
    let key: String
    let requestID: UUID
    let source: CopyStamp
    let target: String
    let temporaryID: UUID
    let identity: CopyIdentity
    let bytes: Int64
    let digest: Data
    let completed: Bool
    // Absent in v2.0.0, whose parts always used a private UUID name.
    var direct: Bool? = nil
    var savedStamp: CopyStamp? = nil

    var name: String {
        direct == true ? (target as NSString).lastPathComponent : ".drivegauge-\(temporaryID.uuidString).partial"
    }
}

struct CopyFolder {
    let path: String
    let dates: stat
    let existing: CopyIdentity?
}

struct CopyItem {
    let path: String
    let source: CopyStamp
    let target: String
    let partial: CopyCheckpoint?
    let partialStamp: CopyStamp?
    var parent: String { (target as NSString).deletingLastPathComponent }
    var name: String { (target as NSString).lastPathComponent }
}

struct CopyPlan {
    let destination: String
    let root: CopyIdentity
    var direct = false
    var folders: [CopyFolder] = []
    var items: [CopyItem] = []
    var summary = CopySummary()
}

final class CopyPlanner {
    let request: CopyRequest
    let checkpoints: [String: CopyCheckpoint]
    let events: CopyEvents
    private var plan: CopyPlan
    private var ancestors = Set<CopyIdentity>()
    private var selectedFolders = Set<CopyIdentity>()
    private var reserved = Set<String>()
    private var visited = Set<CopyIdentity>()
    private var lastStatus = -1.0
    private var fat32 = false
    private var metadataFiles = 0

    init(request: CopyRequest, checkpoints: [String: CopyCheckpoint], events: CopyEvents) throws {
        self.request = request
        self.checkpoints = checkpoints
        self.events = events
        let destination = try CopyIO.path(request.destination)
        let fd = try CopyIO.directory(destination)
        defer { close(fd) }
        let root = try CopyIdentity(CopyIO.info(fd))
        plan = CopyPlan(destination: destination, root: root)
        let disk = try CopyIO.disk(fd)
        plan.summary.isNetwork = disk.f_flags & UInt32(MNT_LOCAL) == 0
        let fs = withUnsafeBytes(of: disk.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        fat32 = fs == "msdos"
        // FSKit exFAT rejects RENAME_EXCL. Never substitute a check-then-rename.
        plan.direct = fs == "exfat"
        plan.summary.directWrite = plan.direct
        if plan.direct {
            warn("exFAT · Файлы видны под итоговым именем уже во время записи. Дождитесь подтверждения готовности.")
            if checkpoints.values.contains(where: { !$0.completed && $0.direct != true }) {
                warn("Старые .partial сохранены без изменений. Для этих файлов будут созданы новые копии.")
            }
        }
        do {
            plan.summary.freeBytes = try CopyIO.available(fd)
            if faccessat(fd, ".", W_OK | X_OK, 0) != 0 {
                plan.summary.blocked = "Нет прав на запись в \(destination)"
            }
        } catch { plan.summary.blocked = error.localizedDescription }
    }

    private func warn(_ text: String) {
        if plan.summary.warnings.count < 30 { plan.summary.warnings.append(text) }
    }

    private func poll(_ path: String, offset: Int64? = nil) throws {
        try events.check()
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastStatus >= 1 else { return }
        lastStatus = now
        let title = offset.map { "Сверяем записанные данные · SHA-256 · \($0) байт" } ?? "Найдено файлов · \(plan.summary.files)"
        try events.send(.status("\(title) · \(path)"))
    }

    func scan() throws -> CopyPlan {
        guard !request.sources.isEmpty else { throw CopyFailure("Не выбраны исходные файлы") }
        var ancestor = plan.destination
        while !ancestor.isEmpty {
            if let data = try CopyIO.inspect(ancestor) { ancestors.insert(CopyIdentity(data)) }
            if ancestor == "/" { break }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        var selected = Set<String>()
        let paths = try request.sources.map(CopyIO.path)
        // Check ancestor membership rather than comparing every pair of selected
        // files. A multi-selection of many siblings must stay linear in n.
        for path in paths {
            try poll(path)
            guard path != "/", selected.insert(path).inserted else {
                throw CopyFailure("Выбраны повторяющиеся источники — \(path)")
            }
            if let data = try CopyIO.inspect(path), data.st_mode & S_IFMT == S_IFDIR {
                selectedFolders.insert(CopyIdentity(data))
            }
        }
        for path in paths {
            try poll(path)
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if selected.contains(parent) { throw CopyFailure("Выбраны вложенные источники — \(path)") }
                parent = (parent as NSString).deletingLastPathComponent
            }
            guard let data = try CopyIO.inspect(path) else { throw CopyFailure("Источник недоступен — \(path)") }
            if data.st_dev == plan.root.device { plan.summary.sameVolume = true }
            if data.st_mode & S_IFMT == S_IFREG || data.st_mode & S_IFMT == S_IFDIR {
                let fd = open(path, CopyIO.readFlags)
                guard fd >= 0 else { throw CopyFailure("Доступ к \(path)", errno) }
                defer { close(fd) }
                if try CopyIO.disk(fd).f_flags & UInt32(MNT_LOCAL) == 0 { plan.summary.isNetwork = true }
            }
            try add(path, data, into: plan.destination, skipping: false, depth: 0)
        }
        if metadataFiles > 0 {
            warn("Пропущено служебных файлов AppleDouble с метаданными macOS — \(metadataFiles).")
        }
        var summary = plan.summary
        if summary.blocked == nil {
            if summary.files + summary.folders == 0 { summary.blocked = "Нет файлов или папок для копирования" }
            else if request.options.conflict == .ask && summary.conflicts > 0 {
                summary.blocked = "Совпадений имён — \(summary.conflicts). Выберите пропуск или переименование."
            } else if let free = summary.freeBytes, free - CopyIO.reserve < summary.remainingBytes {
                summary.blocked = "Недостаточно места с учётом резерва 64 МиБ"
            }
        }
        if summary.sameVolume { warn("Источник и назначение находятся на одном томе") }
        summary.warnings = plan.summary.warnings
        plan.summary = summary
        return plan
    }

    private func matches(_ path: String, _ source: CopyStamp, target: String, data: stat,
                         checkpoint: CopyCheckpoint? = nil) throws -> Bool {
        guard data.st_mode & S_IFMT == S_IFREG, data.st_size <= source.size,
              checkpoint != nil || data.st_size == source.size else { return false }
        let fd = try CopyIO.readFile(path, expected: source)
        defer { close(fd) }
        let other = try CopyIO.readFile(target, expected: CopyStamp(data))
        defer { close(other) }
        let same = try CopyIO.compare(fd, other, length: data.st_size, expected: checkpoint) {
            try poll(path, offset: $0)
        }
        try CopyIO.check(fd, expected: source)
        try CopyIO.check(other, expected: CopyStamp(data))
        return same != nil
    }

    private func renamed(_ path: String, index: Int, folder: Bool) -> String {
        let name = path as NSString
        let ext = folder ? "" : name.pathExtension
        let stem = ext.isEmpty ? path : name.deletingPathExtension
        return "\(stem) (\(index))" + (ext.isEmpty ? "" : "." + ext)
    }

    // macOS may create or update ._name when opening name on exFAT. Don't
    // schedule these metadata files as independent transfers. Verify the pair,
    // AppleDouble magic/version and macOS signature, never just the prefix.
    private func isAppleDouble(_ name: String, _ entry: stat, in parent: Int32) throws -> Bool {
        guard name.hasPrefix("._"), name.count > 2, entry.st_mode & S_IFMT == S_IFREG,
              entry.st_size >= 26 else { return false }
        let base = String(name.dropFirst(2))
        guard base != ".", base != "..", let peer = try CopyIO.inspect(base, at: parent),
              peer.st_mode & S_IFMT == S_IFREG || peer.st_mode & S_IFMT == S_IFDIR else { return false }
        let fd = openat(parent, name, CopyIO.readFlags)
        guard fd >= 0 else { throw CopyFailure("Чтение \(name)", errno) }
        defer { close(fd) }
        try CopyIO.check(fd, expected: CopyStamp(entry))
        var header = [UInt8](repeating: 0, count: 16)
        try header.withUnsafeMutableBytes {
            try CopyIO.read(fd, buffer: $0.baseAddress!, offset: 0, count: $0.count)
        }
        return header == [0, 5, 0x16, 7, 0, 2, 0, 0] + Array("Mac OS X".utf8)
    }

    private func add(_ path: String, _ data: stat, into parent: String, skipping: Bool, depth: Int) throws {
        try poll(path)
        guard depth < 256 else { throw CopyFailure("Слишком много уровней вложенности — \(path)") }
        let folder = data.st_mode & S_IFMT == S_IFDIR
        guard folder || data.st_mode & S_IFMT == S_IFREG else {
            warn("Ссылка или специальный файл пропущен — \(path)")
            return
        }
        if folder {
            let id = CopyIdentity(data)
            guard !ancestors.contains(id) else { throw CopyFailure("Назначение внутри источника — \(path)") }
            guard visited.insert(id).inserted else { throw CopyFailure("Повторная папка — \(path)") }
            plan.summary.folders += 1
        } else {
            let (total, overflow) = plan.summary.bytes.addingReportingOverflow(data.st_size)
            guard !overflow, data.st_size >= 0 else { throw CopyFailure("Некорректный объём источников") }
            plan.summary.files += 1
            plan.summary.bytes = total
        }
        let base = (parent as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        let source = CopyStamp(data)
        let saved = request.options.resume ? checkpoints[path] : nil
        let checkpoint = saved.flatMap {
            $0.key == path && $0.requestID == request.id && $0.source == source ? $0 : nil
        }
        var target = base
        var skip = skipping
        var existing: stat?
        var partial: CopyCheckpoint?
        var partialStamp: CopyStamp?
        var index = 1
        // Naming is deterministic so a resumed renamed file is found again.
        while !skip {
            try poll(path)
            existing = try CopyIO.inspect(target)
            var planned = reserved.contains(target.lowercased())
            if plan.direct, !planned, existing == nil, !skipping {
                for name in CopyIO.metadataPeers((target as NSString).lastPathComponent) {
                    let peer = (parent as NSString).appendingPathComponent(name)
                    if try reserved.contains(peer.lowercased()) || CopyIO.inspect(peer) != nil {
                        if index == 1 { warn("Конфликт имён на exFAT. Сохраняем соседний файл \(peer).") }
                        planned = true
                        break
                    }
                }
            }
            if let other = existing, CopyIdentity(other) == source.id {
                throw CopyFailure("Источник совпадает с назначением — \(path)")
            }
            if !planned {
                guard let other = existing else { break }
                if folder && other.st_mode & S_IFMT == S_IFDIR {
                    if selectedFolders.contains(CopyIdentity(other)) {
                        throw CopyFailure("Назначение совпадает с исходной папкой — \(target)")
                    }
                    guard other.st_dev == plan.root.device else { throw CopyFailure("Вложенный том — \(target)") }
                    if access(target, W_OK | X_OK) != 0 { plan.summary.blocked = "Запись запрещена — \(target)" }
                    break
                }
                if plan.direct, !folder, let checkpoint, checkpoint.direct == true,
                   !checkpoint.completed, checkpoint.target == target,
                   other.st_nlink == 1, CopyIdentity(other) == checkpoint.identity,
                   checkpoint.savedStamp == CopyStamp(other), checkpoint.bytes == other.st_size,
                   try matches(path, source, target: target, data: other, checkpoint: checkpoint) {
                    partial = checkpoint
                    partialStamp = CopyStamp(other)
                    plan.summary.partialBytes += other.st_size
                    break
                }
                if !folder, request.options.skipVerified || checkpoint?.target == target,
                   try matches(path, source, target: target, data: other) {
                    plan.summary.existingFiles += 1
                    plan.summary.existingBytes += source.size
                    reserved.insert(target.lowercased())
                    return
                }
            }
            if index == 1 { plan.summary.conflicts += 1 }
            guard request.options.conflict == .rename else { skip = true; break }
            index += 1
            target = renamed(base, index: index, folder: folder)
        }
        if !skip { reserved.insert(target.lowercased()) }
        if folder {
            if !skip { plan.folders.append(CopyFolder(path: target, dates: data, existing: existing.map(CopyIdentity.init))) }
            let fd = try CopyIO.directory(path, expected: source.id)
            guard let dir = fdopendir(fd) else { let code = errno; close(fd); throw CopyFailure(path, code) }
            defer { closedir(dir) }
            var names: [String] = []
            while true {
                try poll(path)
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { throw CopyFailure("Просмотр \(path)", errno) }
                    break
                }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard let name, !name.isEmpty, !name.contains("/") else { throw CopyFailure("Некорректное имя в \(path)") }
                if name != "." && name != ".." { names.append(name) }
            }
            for name in names.sorted() {
                let child = (path as NSString).appendingPathComponent(name)
                guard let item = try CopyIO.inspect(name, at: fd) else { throw CopyFailure("Файл исчез — \(child)") }
                if item.st_dev != data.st_dev { warn("Вложенный том пропущен — \(child)"); continue }
                if try isAppleDouble(name, item, in: fd) { metadataFiles += 1; continue }
                try add(child, item, into: target, skipping: skip, depth: depth + 1)
            }
            return
        }
        if skip {
            plan.summary.skippedFiles += 1
            plan.summary.skippedBytes += source.size
            return
        }
        if fat32 && source.size > Int64(UInt32.max) { plan.summary.blocked = "Файл слишком велик для FAT32 — \(path)" }
        if access(path, R_OK) != 0 { plan.summary.blocked = "Чтение запрещено — \(path)" }
        if !plan.direct, let checkpoint, checkpoint.direct != true,
           !checkpoint.completed, checkpoint.target == target {
            let temp = (parent as NSString).appendingPathComponent(checkpoint.name)
            if let other = try CopyIO.inspect(temp), CopyIdentity(other) == checkpoint.identity, other.st_nlink == 1,
               try matches(path, source, target: temp, data: other, checkpoint: checkpoint) {
                partial = checkpoint
                partialStamp = CopyStamp(other)
                plan.summary.partialBytes += other.st_size
            } else { warn("Не удалось подтвердить временную копию. Начнём заново — \(temp)") }
        } else if !plan.direct, let saved, !saved.completed {
            warn("Параметры или исходный файл изменились. Старую временную копию сохранили — \(path)")
        }
        plan.items.append(CopyItem(path: path, source: source, target: target, partial: partial, partialStamp: partialStamp))
    }
}
