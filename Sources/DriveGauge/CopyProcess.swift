import CopyCore
import Foundation

/// One child per preflight or copy. No file on the selected disks is opened by the UI.
final class CopyProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let control = DispatchQueue(label: "DriveGauge.CopyControl")
    private var ending: String?
    private var ready = false
    private var lastActivity = ProcessInfo.processInfo.systemUptime
    private var timedOut = false
    // Access only on control. A dead network mount can keep read/waitpid
    // blocked even after SIGKILL. Return the UI once, ignore any late reply.
    private var finished = false
    private var lastProgress = ""
    private let receive: @MainActor @Sendable (CopyMessage) -> Void

    init(receive: @escaping @MainActor @Sendable (CopyMessage) -> Void) {
        self.receive = receive
    }

    private func post(_ message: CopyMessage) {
        guard !finished else { return }
        switch message {
        case .progress, .status: break
        default: finished = true
        }
        DispatchQueue.main.async { self.receive(message) }
    }

    func stop(pause: Bool) {
        control.async { self.requestStop(pause ? "pause" : "stop") }
    }

    private func requestStop(_ reason: String) {
        guard ending == nil && !finished else { return }
        ending = reason
        if ready { signalEnd() }
    }

    private func signalEnd() {
        guard let ending else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data((ending + "\n").utf8))
        // A healthy but slow USB drive can spend more than eight seconds
        // flushing cached writes. Keep the normal I/O timeout for a pause.
        let timeout: TimeInterval = ending == "pause" ? 90 : 8
        control.asyncAfter(deadline: .now() + timeout) { [self] in
            if !finished && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                post(.failed("Диск не ответил. Продолжить с последнего байта может быть невозможно. Проверьте копии в папке назначения."))
            }
        }
    }

    func start(_ makeCommand: @escaping @Sendable () -> CopyCommand) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let cmd = makeCommand()
                var data = try JSONEncoder().encode(cmd)
                data.append(10)
                let app = Bundle.main
                let url = app.bundleURL.pathExtension == "app"
                    ? app.bundleURL.appendingPathComponent("Contents/Helpers/DriveGaugeCopyWorker")
                    : app.bundleURL.appendingPathComponent("DriveGaugeCopyWorker")
                process.executableURL = url
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                try process.run()
                defer { try? input.fileHandleForWriting.close() }
                try input.fileHandleForWriting.write(contentsOf: data)
                control.sync {
                    ready = true
                    if ending != nil { signalEnd() }
                }
                let timer = DispatchSource.makeTimerSource(queue: control)
                timer.schedule(deadline: .now() + 1, repeating: 1)
                timer.setEventHandler { [self] in
                    if ending == nil && process.isRunning &&
                        ProcessInfo.processInfo.systemUptime - lastActivity > 90 {
                        timedOut = true
                        requestStop("stop")
                    }
                }
                timer.resume()
                defer { timer.cancel() }
                var buffer = Data()
                var result: CopyMessage?
                let decoder = JSONDecoder()
                // FileHandle.read(upToCount:) can wait for an entire buffer on a pipe.
                // Drain each kernel read immediately, including short progress packets.
                var bytes = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n >= 0 else { throw POSIXError(.EIO) }
                    if n == 0 { break }
                    buffer.append(contentsOf: bytes.prefix(n))
                    while let i = buffer.firstIndex(of: 10) {
                        let message = try decoder.decode(CopyMessage.self, from: buffer[..<i])
                        buffer.removeSubrange(...i)
                        switch message {
                        case .status, .progress:
                            control.sync {
                                post(message)
                                if case .progress(let report) = message {
                                    let stages = report.activeFiles?.map { $0.path + "|" + $0.action.rawValue } ?? []
                                    let key = "\(report.copiedBytes)|\(report.copiedFiles)|\(report.verifiedFiles)|\(report.status)|\(report.retryCount)|\(report.errorCount)|\(stages)"
                                    guard key != lastProgress else { return }
                                    lastProgress = key
                                }
                                lastActivity = ProcessInfo.processInfo.systemUptime
                            }
                        case .planned, .finished, .failed:
                            result = message
                        }
                    }
                }
                process.waitUntilExit()
                control.sync {
                    if timedOut {
                        post(.failed("90 с без прогресса. Проверьте соединение и продолжите задачу из истории."))
                    } else if let result, process.terminationStatus == 0 {
                        post(result)
                    } else {
                        post(.failed("Процесс копирования прерван. Можно продолжить из истории."))
                    }
                }
            } catch {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                control.sync { post(.failed("Ошибка процесса копирования. \(error.localizedDescription)")) }
            }
        }
    }
}
