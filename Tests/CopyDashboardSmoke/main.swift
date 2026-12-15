import CopyCore
import SwiftUI

@main
struct CopyDashboardSmoke {
    @MainActor static func wait(for condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        fatalError("Copy UI did not reach expected state in 15 seconds")
    }

    @MainActor static func main() async throws {
        precondition(CopyReportDetails.percent(65, of: 10_000) == "0,65%")
        precondition(CopyReportDetails.percent(1, of: 100_000) == "<0,01%")
        precondition(CopyReportDetails.percent(99_999, of: 100_000) == ">99,99%")
        precondition(CopyReportDetails.percent(100, of: 100) == "100%")
        precondition(CopyReportDetails.percent(0, of: 0) == "—")
        guard let path = ProcessInfo.processInfo.environment["DRIVEGAUGE_COPY_TEST_DB"] else { fatalError() }
        let database = URL(fileURLWithPath: path)
        let root = database.deletingLastPathComponent()
        let sampleVolume = VolumeInfo(id: "test", url: root, name: "Тестовый SSD", format: "ExFAT",
                                      fileSystemType: "exfat", totalBytes: nil, availableBytes: nil,
                                      isLocal: true, isInternal: false, isRemovable: true, isReadOnly: false,
                                      usbLinkMbps: 480)
        let nested = root.appendingPathComponent("nested")
        let nestedVolume = VolumeInfo(id: "nested", url: nested, name: "Вложенный", format: "APFS",
                                      fileSystemType: "apfs", totalBytes: nil, availableBytes: nil,
                                      isLocal: true, isInternal: false, isRemovable: true, isReadOnly: false,
                                      usbLinkMbps: 5_000)
        precondition(CopyModel.volume(for: nested, in: [sampleVolume, nestedVolume])?.id == "nested")
        precondition(CopyModel.volume(for: root.appendingPathComponent("nested2"), in: [nestedVolume]) == nil)
        let input = root.appendingPathComponent("Видеофайл.mp4")
        let folder = root.appendingPathComponent("Папка", isDirectory: true)
        let file = folder.appendingPathComponent(input.lastPathComponent)
        let data = Data(repeating: 0x4d, count: 8 * 1024 * 1024)
        try data.write(to: input, options: .withoutOverwriting)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let model = CopyModel(databaseURL: database)
        var options = CopyOptions()
        options.limitMBps = 5
        options.verify = true
        model.setOptions(options)
        model.select([input], source: true)
        precondition(!model.ready)
        model.select([folder], source: false)
        try await wait { !model.busy }
        precondition(model.ready, model.problem ?? "Not ready")
        model.start(volumes: [])
        try await wait { model.busy && (model.report?.copiedBytes ?? 0) > 0 }
        precondition(model.report!.currentMBps > 0)
        precondition(model.report?.workerCount == 1 && model.activeFiles.count == 1)
        precondition(model.report?.completedBytes == 0 && model.report?.copiedFiles == 0)
        model.stop(pause: true)
        precondition(model.pausing && model.stopping)
        try await wait { !model.busy && model.unfinished != nil }
        precondition(model.report?.state == .paused && model.canContinue && !model.pausing)
        precondition(model.activeFiles.isEmpty && model.report?.currentMBps == 0)
        model.start(volumes: [])
        try await wait { !model.busy }
        precondition(model.report?.state == .completed && model.showsReport, model.problem ?? model.status)
        let actual = try Data(contentsOf: file)
        precondition(actual == data)
        let restored = CopyModel(databaseURL: database)
        try await wait { restored.history.count == 2 }
        precondition(restored.unfinished == nil && restored.history.first?.verifiedFiles == 1)
        precondition(restored.history.first?.completedBytes == model.report?.copiedBytes)
        precondition(restored.history.first?.syncSeconds != nil)
        try await preview(model, key: "DRIVEGAUGE_TEST_PREVIEW")
        // A manual limit applies to the whole queue, including large files.
        let photo = root.appendingPathComponent("Фото.jpg")
        let output = root.appendingPathComponent("Смешанные", isDirectory: true)
        try data.prefix(4 * 1024 * 1024).write(to: photo, options: .withoutOverwriting)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        options.threads = 2
        restored.setOptions(options)
        restored.select([input, photo], source: true)
        restored.select([output], source: false)
        try await wait { restored.ready }
        restored.start(volumes: [])
        try await wait { restored.activeFiles.count == 2 && (restored.report?.copiedBytes ?? 0) > 0 }
        precondition(restored.report?.workerCount == 2)
        precondition(Set(restored.activeFiles.map { ($0.path as NSString).lastPathComponent }) == ["Видеофайл.mp4", "Фото.jpg"])
        try await preview(restored, key: "DRIVEGAUGE_TEST_LIVE_PREVIEW", volumes: [sampleVolume])
        try await wait { !restored.busy }
        precondition(restored.report?.state == .completed && restored.report?.copiedFiles == 2)
        precondition(restored.report?.completedBytes == 12 * 1024 * 1024)
        print("Copy dashboard PASS: preflight, progress, pause, continue, report, history, concurrent files")
    }

    @MainActor static func preview(_ model: CopyModel, key: String, volumes: [VolumeInfo] = []) async throws {
        if let png = ProcessInfo.processInfo.environment[key] {
            model.showsReport = false
            let dashboard = CopyDashboard(model: model, volumes: volumes, selected: nil)
                .frame(width: 880, height: 630)
                .background(Color(red: 0.035, green: 0.043, blue: 0.055))
                .environment(\.colorScheme, .dark)
            _ = NSApplication.shared
            let view = NSHostingView(rootView: dashboard)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 630),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            window.display()
            try await Task.sleep(nanoseconds: 300_000_000)
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError() }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: png))
        }
    }
}
