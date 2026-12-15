import CryptoKit
import Darwin
import Foundation

struct CopyFailure: LocalizedError {
    let message: String
    let code: Int32?
    init(_ message: String, _ code: Int32? = nil) {
        self.message = message
        self.code = code
    }
    var errorDescription: String? {
        guard let code else { return message }
        return message + " — " + String(cString: strerror(code))
    }
    var retryable: Bool {
        guard let code else { return false }
        return [EINTR, EAGAIN, EIO, EBUSY, ETIMEDOUT, ECONNRESET, ENETDOWN, ENETUNREACH,
                ECONNABORTED, ENOTCONN, EHOSTUNREACH].contains(code)
    }
}

// A filesystem without atomic no-replace semantics cannot safely publish any
// further files either. Stop the task instead of leaving a whole tree of parts.
struct CopyPublishError: LocalizedError {
    let path: String
    let code: Int32
    var errorDescription: String? {
        "Файловая система не поддерживает безопасное переименование без перезаписи " +
        "(RENAME_EXCL, код \(code)). Копирование остановлено. Временный файл сохранён — \(path)"
    }
}

struct CopyIdentityError: LocalizedError {
    let path: String
    let reason: String
    var errorDescription: String? {
        "Копирование остановлено. Не удалось подтвердить файл — \(path). \(reason)"
    }
}

struct CopyIdentity: Codable, Equatable, Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
    }
}

struct CopyStamp: Codable, Equatable, Sendable {
    let id: CopyIdentity
    let size: Int64
    let modified: Int
    let nanos: Int
    let changed: Int
    let changedNanos: Int

    init(_ info: stat) {
        id = CopyIdentity(info)
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

enum CopyIO {
    static let reserve: Int64 = 64 * 1024 * 1024
    static let block = 1024 * 1024
    static let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY
    static let readFlags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY

    static func path(_ url: URL) throws -> String {
        var path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw CopyFailure("Неверный путь") }
        // The system itself returns /var/folders as its temporary directory.
        // Expand only these fixed macOS aliases, never resolve arbitrary links.
        for alias in ["/var", "/tmp"] where path == alias || path.hasPrefix(alias + "/") {
            path = "/private" + path
        }
        return path
    }

    static func directory(_ path: String, expected: CopyIdentity? = nil) throws -> Int32 {
        let fd = open(path, directoryFlags)
        guard fd >= 0 else { throw CopyFailure("Открытие папки \(path)", errno) }
        if let expected, (try? CopyIdentity(info(fd))) != expected {
            close(fd)
            throw CopyFailure("Папка была заменена — \(path)")
        }
        return fd
    }

    static func info(_ fd: Int32) throws -> stat {
        var result = stat()
        guard fstat(fd, &result) == 0 else { throw CopyFailure("Проверка открытого файла", errno) }
        return result
    }

    static func inspect(_ path: String, at fd: Int32 = AT_FDCWD) throws -> stat? {
        var result = stat()
        if fstatat(fd, path, &result, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0 {
            return result
        }
        if errno == ENOENT { return nil }
        throw CopyFailure("Проверка \(path)", errno)
    }

    // macOS may replace ._foo as a side effect of creating foo on exFAT.
    // Reserve both namespaces, including a user file named ._foo.
    static func metadataPeers(_ name: String) -> [String] {
        var peers = name.utf16.count <= 253 ? ["._" + name] : []
        if name.hasPrefix("._") {
            let base = String(name.dropFirst(2))
            if !base.isEmpty && base != "." && base != ".." { peers.append(base) }
        }
        return peers
    }

    static func checkMetadataPeers(_ name: String, at parent: Int32, path: String) throws {
        for peer in metadataPeers(name) where try inspect(peer, at: parent) != nil {
            throw CopyFailure("Копия не создана — \(path). Запись может изменить соседний файл \(peer).")
        }
    }

    static func readFile(_ path: String, expected: CopyStamp) throws -> Int32 {
        let fd = open(path, readFlags)
        guard fd >= 0 else { throw CopyFailure("Чтение \(path)", errno) }
        do {
            try check(fd, expected: expected)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func check(_ fd: Int32, expected: CopyStamp) throws {
        let data = try info(fd)
        guard data.st_mode & S_IFMT == S_IFREG, CopyStamp(data) == expected else {
            throw CopyFailure("Файл изменился после проверки")
        }
    }

    static func disk(_ fd: Int32) throws -> statfs {
        var data = statfs()
        guard fstatfs(fd, &data) == 0 else { throw CopyFailure("Проверка файловой системы", errno) }
        return data
    }

    static func available(_ fd: Int32) throws -> Int64 {
        let data = try disk(fd)
        guard data.f_flags & UInt32(MNT_RDONLY) == 0 else { throw CopyFailure("Том доступен только для чтения") }
        let (bytes, overflow) = data.f_bavail.multipliedReportingOverflow(by: UInt64(data.f_bsize))
        guard !overflow, data.f_bsize > 0, let count = Int64(exactly: bytes) else {
            throw CopyFailure("Не удалось определить свободное место")
        }
        return count
    }

    static func checkSpace(_ fd: Int32, bytes: Int64) throws {
        guard try available(fd) - reserve >= bytes else {
            throw CopyFailure("Недостаточно места с учётом резерва 64 МиБ", ENOSPC)
        }
    }

    static func read(_ fd: Int32, buffer: UnsafeMutableRawPointer, offset: Int64, count: Int) throws {
        var position = 0
        while position < count {
            let n = pread(fd, buffer.advanced(by: position), count - position, offset + Int64(position))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw CopyFailure("Ошибка чтения", n == 0 ? EIO : errno) }
            position += n
        }
    }

    static func sync(_ fd: Int32) throws {
        while fsync(fd) != 0 {
            if errno != EINTR { throw CopyFailure("Синхронизация файла", errno) }
        }
    }

    // On exFAT the inode assigned to an empty file can change after the first
    // write or a date update. Only refresh it from the original OPEN descriptor,
    // and only if the no-follow lookup still names that descriptor's file.
    static func confirmed(_ fd: Int32, in parent: Int32, name: String, path: String,
                          original: CopyIdentity, size: Int64, direct: Bool) throws -> CopyStamp {
        let current = try info(fd)
        let id = CopyIdentity(current)
        guard current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1, current.st_ino != 0,
              current.st_size == size, id.device == original.device, direct || id == original else {
            throw CopyIdentityError(path: path, reason: "Изменились размер, тип или идентификатор открытой копии.")
        }
        guard let entry = try inspect(name, at: parent), entry.st_nlink == 1,
              entry.st_mode & S_IFMT == S_IFREG, CopyIdentity(entry) == id, entry.st_size == size else {
            throw CopyIdentityError(path: path, reason: "Имя и открытая копия больше не совпадают.")
        }
        return CopyStamp(current)
    }

    static func publish(_ fd: Int32, parent: String, name: String, as target: String) throws {
        if renameatx_np(fd, name, fd, target, UInt32(RENAME_EXCL)) != 0 {
            throw publishError(errno, parent: parent, name: name, target: target)
        }
    }

    static func publishError(_ code: Int32, parent: String, name: String, target: String) -> Error {
        if [ENOSYS, ENOTSUP, EOPNOTSUPP, EINVAL].contains(code) {
            return CopyPublishError(path: (parent as NSString).appendingPathComponent(name), code: code)
        }
        return CopyFailure("Безопасное переименование \(name) в \(target)", code)
    }

    static func setDates(_ fd: Int32, from data: stat) -> Bool {
        var fields = attrlist()
        fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        fields.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var birth = data.st_birthtimespec
        let created = fsetattrlist(fd, &fields, &birth, MemoryLayout<timespec>.size, 0) == 0
        let times = [data.st_atimespec, data.st_mtimespec]
        return futimens(fd, times) == 0 && created
    }

    static func digest(_ hash: SHA256) -> Data {
        Data(hash.finalize())
    }

    // Hash both open descriptors, bounded to the checkpoint length if resuming.
    // The returned SHA state continues with the next byte after a valid prefix.
    static func compare(_ source: Int32, _ target: Int32, length: Int64,
                        expected: CopyCheckpoint? = nil,
                        poll: (Int64) throws -> Void) throws -> SHA256? {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 16384)
        defer { buffer.deallocate() }
        var a = SHA256(), b = SHA256()
        var offset: Int64 = 0
        guard length >= 0 else { throw CopyFailure("Некорректный размер файла") }
        if let expected {
            guard expected.bytes >= 0, expected.bytes <= length else { return nil }
            if expected.bytes == 0, digest(a) != expected.digest { return nil }
        }
        while offset < length {
            try poll(offset)
            let boundary = expected.map { offset < $0.bytes ? $0.bytes : length } ?? length
            let count = Int(min(Int64(block), boundary - offset))
            let bytes = UnsafeRawBufferPointer(start: buffer, count: count)
            try read(source, buffer: buffer, offset: offset, count: count)
            a.update(bufferPointer: bytes)
            try read(target, buffer: buffer, offset: offset, count: count)
            b.update(bufferPointer: bytes)
            offset += Int64(count)
            if let expected, offset == expected.bytes,
               digest(a) != expected.digest || digest(b) != expected.digest { return nil }
        }
        return digest(a) == digest(b) ? a : nil
    }
}
