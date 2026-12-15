import CopyCore
import Foundation

@main
struct WorkerSmoke {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let database = root.appendingPathComponent("History.sqlite")
        let file = root.appendingPathComponent("Видео.mov")
        let out = root.appendingPathComponent("destination", isDirectory: true)
        let copy = out.appendingPathComponent(file.lastPathComponent)
        let fm = FileManager.default
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        let bytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        var contents = Data()
        for _ in 0..<3072 { contents.append(bytes) }
        try contents.write(to: file)
        var options = CopyOptions()
        options.limitMBps = 5
        options.verify = true

        func launch(_ command: CopyCommand, pause: Bool = false) throws -> CopyMessage {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
            process.environment = ["DRIVEGAUGE_COPY_TEST_DB": database.path]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            var data = try JSONEncoder().encode(command)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
            var buffer = Data()
            var didPause = false
            var terminal: CopyMessage?
            while true {
                let fragment = output.fileHandleForReading.availableData
                if fragment.isEmpty { break }
                buffer.append(fragment)
                while let index = buffer.firstIndex(of: 10) {
                    let event = try JSONDecoder().decode(CopyMessage.self, from: buffer[..<index])
                    buffer.removeSubrange(...index)
                    switch event {
                    case let .progress(report):
                        if pause && !didPause && report.copiedBytes > 0 {
                            precondition(report.currentMBps > 0)
                            try input.fileHandleForWriting.write(contentsOf: Data("pause\n".utf8))
                            didPause = true
                        }
                    case .status: break
                    case let .failed(message): fatalError(message)
                    default: terminal = event
                    }
                }
            }
            process.waitUntilExit()
            precondition(process.terminationStatus == 0 && (!pause || didPause))
            return terminal!
        }

        let task = CopyRequest(sources: [file], destination: out, options: options)
        guard case let .planned(pinned, plan) = try launch(CopyCommand(request: task)) else { fatalError() }
        precondition(plan.blocked == nil && plan.remainingBytes == contents.count)
        precondition(!fm.fileExists(atPath: copy.path))
        guard case let .finished(first) = try launch(CopyCommand(request: pinned, confirmation: plan), pause: true)
            else { fatalError() }
        precondition(first.state == .paused && first.copiedBytes > 0 && first.copiedBytes < contents.count)
        precondition(!fm.fileExists(atPath: copy.path))
        let pending = try CopyStore(databaseURL: database).unfinished()
        precondition(pending.count == 1 && pending.first?.request.id == task.id)
        var restored = pending[0].request
        restored.options.limitMBps = 0
        guard case let .planned(again, rest) = try launch(CopyCommand(request: restored)) else { fatalError() }
        precondition(rest.partialBytes == first.copiedBytes)
        guard case let .finished(second) = try launch(CopyCommand(request: again, confirmation: rest)) else { fatalError() }
        precondition(second.state == .completed && second.verifiedFiles == 1 && second.verificationErrors == 0)
        precondition(first.copiedBytes + second.copiedBytes == contents.count)
        let sourceContent = try Data(contentsOf: file), copiedContent = try Data(contentsOf: copy)
        precondition(sourceContent == contents && copiedContent == contents)
        let history = try CopyStore(databaseURL: database).history()
        let unfinished = try CopyStore(databaseURL: database).unfinished()
        precondition(history.count == 2 && history[0].id == second.id && unfinished.isEmpty)
        guard case let .planned(_, matched) = try launch(CopyCommand(request: task)) else { fatalError() }
        precondition(matched.existingFiles == 1 && matched.remainingBytes == 0)

        // If a conflict appears after the user confirmed, the worker must decline to copy.
        let other = root.appendingPathComponent("new.txt")
        try Data("source".utf8).write(to: other)
        let request = CopyRequest(sources: [other], destination: out)
        guard case let .planned(checked, approved) = try launch(CopyCommand(request: request)) else { fatalError() }
        let target = out.appendingPathComponent("new.txt")
        try Data("existing".utf8).write(to: target)
        guard case let .planned(_, conflict) = try launch(CopyCommand(request: checked, confirmation: approved))
            else { fatalError("Conflict was not detected") }
        let retained = try Data(contentsOf: target)
        precondition(conflict.blocked != nil && retained == Data("existing".utf8))
        print("Copy worker PASS: preflight, live bytes, pause, independent restart, resume, SHA-256, history, late conflict")
    }
}
