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
        guard let path = ProcessInfo.processInfo.environment["DRIVEGAUGE_COPY_TEST_DB"] else { fatalError() }
        let database = URL(fileURLWithPath: path)
        let root = database.deletingLastPathComponent()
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
        model.stop(pause: true)
        try await wait { !model.busy && model.unfinished != nil }
        precondition(model.report?.state == .paused && model.canContinue)
        model.start(volumes: [])
        try await wait { !model.busy }
        precondition(model.report?.state == .completed && model.showsReport, model.problem ?? model.status)
        let actual = try Data(contentsOf: file)
        precondition(actual == data)
        let restored = CopyModel(databaseURL: database)
        try await wait { restored.history.count == 2 }
        precondition(restored.unfinished == nil && restored.history.first?.verifiedFiles == 1)
        if let png = ProcessInfo.processInfo.environment["DRIVEGAUGE_TEST_PREVIEW"] {
            model.showsReport = false
            let dashboard = CopyDashboard(model: model, volumes: [], selected: nil)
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
        print("Copy dashboard PASS: source → preflight → progress → pause → continue → report → restored history")
    }
}
