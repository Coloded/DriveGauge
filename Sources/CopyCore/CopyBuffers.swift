import Darwin
import Foundation

/// Keeps at most one read ahead of the writer. Each buffer is exclusively
/// owned by the reader or the writer until the corresponding wait / next().
final class CopyBuffers {
    private final class Block: @unchecked Sendable {
        let data = UnsafeMutableRawPointer.allocate(byteCount: CopyIO.block, alignment: 16384)
        let group = DispatchGroup()
        private var failure: Error?

        deinit { data.deallocate() }

        func start(_ fd: Int32, _ offset: Int64, _ count: Int) {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                do { try CopyIO.read(fd, buffer: self.data, offset: offset, count: count) }
                catch { self.failure = error }
            }
        }

        func wait() throws {
            group.wait()
            if let failure { throw failure }
        }
    }

    private let fd: Int32
    private let size: Int64
    private var current = Block()
    private var spare: Block?
    private var pending = false

    init(fd: Int32, size: Int64) {
        self.fd = fd
        self.size = size
    }

    // Drain even on cancellation. The caller must not close and reuse the FD
    // while the read-ahead request is still in flight.
    func drain() {
        if pending { spare?.group.wait() }
    }

    func next(offset: Int64, count: Int, prefetch: Bool) throws -> UnsafeMutableRawPointer {
        if pending, let next = spare {
            pending = false
            try next.wait()
            spare = current
            current = next
        } else {
            try CopyIO.read(fd, buffer: current.data, offset: offset, count: count)
        }
        let following = offset + Int64(count)
        if prefetch && following < size {
            if spare == nil { spare = Block() }
            spare?.start(fd, following, Int(min(size - following, Int64(CopyIO.block))))
            pending = true
        }
        return current.data
    }
}

/// A successful fsync is required at pause and completion. For long-running
/// files, amortize slow flushes rather than blocking the same drive every 3 s.
struct CopySyncPolicy {
    private var last: Double
    private var nextDelay: Double = 12
    private var lastOffset: Int64

    init(offset: Int64, now: Double) {
        lastOffset = offset
        last = now
    }

    func due(offset: Int64, now: Double) -> Bool {
        let elapsed = now - last
        return elapsed >= nextDelay || (elapsed >= 5 && offset - lastOffset >= 512 * 1_048_576)
    }

    mutating func record(offset: Int64, started: Double, finished: Double) {
        lastOffset = offset
        last = finished
        nextDelay = min(60, max(12, (finished - started) * 10))
    }
}
