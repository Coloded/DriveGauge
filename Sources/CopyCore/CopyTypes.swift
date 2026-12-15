import Foundation

public enum CopyConflict: String, Codable, CaseIterable, Sendable {
    case ask, skip, rename
}

public struct CopyOptions: Codable, Equatable, Sendable {
    public var resume = true
    public var skipVerified = true
    public var preserveDates = true
    public var verify = false
    public var retries = 3
    public var threads = 0
    public var limitMBps = 0
    public var conflict: CopyConflict = .ask
    public init() {}
}

public struct CopyRequest: Codable, Sendable, Identifiable {
    public let id: UUID
    public var sources: [URL]
    public var destination: URL
    public var options: CopyOptions
    public var baselineRead: Double?
    public var baselineWrite: Double?
    // Pin mounts across preflight, transfer and subsequent launches.
    var volumeKeys: [String]?

    public init(id: UUID = UUID(), sources: [URL], destination: URL, options: CopyOptions = .init(),
                baselineRead: Double? = nil, baselineWrite: Double? = nil) {
        self.id = id
        self.sources = sources
        self.destination = destination
        self.options = options
        self.baselineRead = baselineRead
        self.baselineWrite = baselineWrite
    }
}

public struct CopySummary: Codable, Sendable {
    public var files = 0
    public var folders = 0
    public var bytes: Int64 = 0
    public var existingFiles = 0
    public var existingBytes: Int64 = 0
    public var partialBytes: Int64 = 0
    public var skippedFiles = 0
    public var skippedBytes: Int64 = 0
    public var conflicts = 0
    public var freeBytes: Int64?
    public var isNetwork = false
    public var sameVolume = false
    public var directWrite: Bool?
    public var warnings: [String] = []
    public var blocked: String?
    public var remainingBytes: Int64 { max(0, bytes - existingBytes - partialBytes - skippedBytes) }
    public var remainingFiles: Int { max(0, files - existingFiles - skippedFiles) }
    public init() {}
}

public enum CopyState: String, Codable, Sendable {
    case running, paused, stopped, completed, failed
}

public enum CopyAction: String, Codable, Sendable {
    case reading, writing, syncing, checking, publishing, waiting, retrying, throttling
}

public struct CopyActivity: Codable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let action: CopyAction
    public let seconds: Double
}

enum CopyEvent: Sendable {
    case status(String)
    case workers(Int)
    case stage(path: String, action: CopyAction)
    case stageEnded(path: String)
    case checkpoint(CopyCheckpoint)
    case progress(path: String, size: Int64, bytes: Int64)
    case copied(path: String, size: Int64, seconds: Double)
    case retry(String)
    case error(String)
    case warning(String)
    case verifying(String)
    case verified(path: String, matched: Bool)
    case verificationFinished
}
