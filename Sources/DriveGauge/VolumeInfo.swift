import Darwin
import Foundation
import IOKit
import IOKit.usb
import NetworkBenchmarkProtocol

enum FileSystemCapacity {
    static func snapshot(at url: URL) -> statfs? {
        var info = statfs()
        return url.path.withCString { statfs($0, &info) } == 0 ? info : nil
    }

    static func bytes(blocks: UInt64, size: UInt32) -> Int64? {
        guard size > 0 else { return nil }
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: UInt64(size))
        return overflow ? nil : Int64(exactly: bytes)
    }

    static func availableBytes(at url: URL) -> Int64? {
        snapshot(at: url).flatMap { bytes(blocks: $0.f_bavail, size: $0.f_bsize) }
    }

    static func totalBytes(at url: URL) -> Int64? {
        snapshot(at: url).flatMap { bytes(blocks: $0.f_blocks, size: $0.f_bsize) }
    }

    static func available(in info: statfs, values: URLResourceValues?) -> Int64? {
        guard let free = bytes(blocks: info.f_bavail, size: info.f_bsize) else { return nil }
        // A temporary benchmark cannot rely on reclaimable space. The separate
        // ImportantUsage budget can also be zero on a writable mounted volume.
        guard let reported = values?.volumeAvailableCapacity, reported >= 0 else { return free }
        return min(free, Int64(reported))
    }

    static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func mountID(_ info: statfs) -> String {
        "\(info.f_fsid.val.0):\(info.f_fsid.val.1)"
    }
}

struct VolumeInfo: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let name: String
    let format: String
    let fileSystemType: String?
    let totalBytes: Int64?
    let availableBytes: Int64?
    let isLocal: Bool
    let isInternal: Bool
    let isRemovable: Bool
    let isReadOnly: Bool
    // Valid only for the current mount. History still uses the persistent volume ID.
    var mountID: String? = nil
    var usbLinkMbps: Int? = nil

    var usb2Hint: String? {
        guard isLocal, !isInternal, usbLinkMbps == 480 else { return nil }
        return "Режим USB 2.0. Для быстрого SSD проверьте кабель и порт USB 3."
    }

    var kind: String {
        if !isLocal {
            guard let fileSystemType, !fileSystemType.isEmpty else { return "Сетевой" }
            return "Сетевой · \(fileSystemType.uppercased())"
        }
        if isInternal { return "Встроенный" }
        if let speed = usbLinkMbps {
            return speed < 1_000 ? "USB \(speed) Мбит/с" : "USB \(speed / 1_000) Гбит/с"
        }
        if isRemovable { return "USB / внешний" }
        return "Внешний"
    }

    var icon: String {
        if !isLocal { return "network" }
        if isInternal { return "internaldrive" }
        return "externaldrive"
    }

    var capacityText: String {
        guard let totalBytes else { return format }
        return ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    var freeText: String? {
        guard let availableBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
    }
}

enum VolumeScanner {
    static func usbMbps(deviceSpeed: Int) -> Int? {
        switch deviceSpeed {
        case kUSBDeviceSpeedHigh: return 480
        case kUSBDeviceSpeedSuper: return 5_000
        case kUSBDeviceSpeedSuperPlus: return 10_000
        case kUSBDeviceSpeedSuperPlusBy2: return 20_000
        default: return nil
        }
    }

    private static func usbLinkMbps(_ info: statfs) -> Int? {
        let source = FileSystemCapacity.string(info.f_mntfromname)
        guard source.hasPrefix("/dev/disk"),
              let matching = IOBSDNameMatching(kIOMainPortDefault, 0, String(source.dropFirst("/dev/".count)))
        else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        while entry != IO_OBJECT_NULL {
            let current = entry
            defer { IOObjectRelease(current) }
            if IOObjectConformsTo(current, "IOUSBHostDevice") != 0 {
                // Only this device's own USB.h "Device Speed" is relevant.
                // A missing value must never fall back to the upstream hub.
                let speed = IORegistryEntryCreateCFProperty(current, kUSBDevicePropertySpeed as CFString,
                                                            kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
                return speed.flatMap { usbMbps(deviceSpeed: $0) }
            }
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &entry) == KERN_SUCCESS else { return nil }
        }
        return nil
    }

    static func fileSystemType(at url: URL) -> String? {
        FileSystemCapacity.snapshot(at: url).map { FileSystemCapacity.string($0.f_fstypename) }
    }

    static func mountedVolumes(fileManager: FileManager = .default) -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRemovableKey,
            .volumeIsReadOnlyKey, .volumeIsBrowsableKey, .volumeUUIDStringKey
        ]

        let urls = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsBrowsable != false else { return nil }

            let name = values.volumeName ?? url.lastPathComponent
            let info = FileSystemCapacity.snapshot(at: url)
            let fsType = info.map { FileSystemCapacity.string($0.f_fstypename) }
            let isRemoteType = NetworkFileSystemClassification.isRemote(fsType)
            let target = url.path == "/" ? FileSystemCapacity.snapshot(at: fileManager.homeDirectoryForCurrentUser) : info
            let available = target.flatMap { FileSystemCapacity.available(in: $0, values: url.path == "/" ? nil : values) }
            let readOnly = target.map { ($0.f_flags & UInt32(MNT_RDONLY)) != 0 } ?? false
            let total = values.volumeTotalCapacity.flatMap { $0 > 0 ? Int64($0) : nil }
                ?? info.flatMap { FileSystemCapacity.bytes(blocks: $0.f_blocks, size: $0.f_bsize) }
            let local = info.map { ($0.f_flags & UInt32(MNT_LOCAL)) != 0 } ?? (values.volumeIsLocal == true)
            let isLocal = local && values.volumeIsLocal != false && !isRemoteType
            let isInternal = values.volumeIsInternal ?? false
            return VolumeInfo(
                id: values.volumeUUIDString ?? url.standardizedFileURL.path,
                url: url,
                name: name.isEmpty ? "Macintosh HD" : name,
                format: values.volumeLocalizedFormatDescription ?? "Файловая система",
                fileSystemType: fsType,
                totalBytes: total,
                availableBytes: available,
                isLocal: isLocal,
                isInternal: isInternal,
                isRemovable: values.volumeIsRemovable ?? false,
                isReadOnly: readOnly || (url.path != "/" && values.volumeIsReadOnly == true),
                mountID: info.map(FileSystemCapacity.mountID),
                usbLinkMbps: isLocal && !isInternal ? info.flatMap(usbLinkMbps) : nil
            )
        }
        .sorted {
            if $0.isInternal != $1.isInternal { return $0.isInternal }
            if $0.isLocal != $1.isLocal { return $0.isLocal }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
