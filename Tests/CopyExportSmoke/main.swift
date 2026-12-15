@testable import CopyCore
import Foundation
import PDFKit

@main
struct CopyExportSmoke {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivegauge-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        // This long path only exists in the report. The test never opens a source file.
        let source = root.appendingPathComponent(String(repeating: "Альбом", count: 70), isDirectory: true)
        var options = CopyOptions()
        options.verify = true
        var summary = CopySummary()
        summary.files = 13
        summary.bytes = 1_300_000_000
        summary.folders = 1
        summary.warnings = ["-1+2", "привет,\n=1+2"]
        let request = CopyRequest(sources: [source], destination: root, options: options,
                                  baselineRead: 150, baselineWrite: 120)
        var elapsed = 0.0
        let stats = CopyStats(request: request, summary: summary, now: { elapsed })
        let paths = ["=CMD()", " \t+234", "@1", "Лето, файл \"1\""]
        for i in 0...12 {
            elapsed = Double(i) + 0.25
            let path = paths[i % paths.count]
            stats.consume(.progress(path: path, size: 100_000_000, bytes: 100_000_000))
            stats.consume(.copied(path: path, size: 100_000_000, seconds: 0.9))
        }
        elapsed = 12.35
        stats.consume(.verifying("файл"))
        for _ in 1...13 { stats.consume(.verified(path: "файл", matched: true)) }
        elapsed = 13.50
        stats.consume(.verificationFinished)
        for i in 0...200 { stats.consume(.warning("Сообщение \(i) — длинное сообщение с кириллицей")) }
        let report = stats.report(state: .completed)
        let earlier = CopyStats(request: request, summary: summary).report(state: .paused)
        let other = CopyStats(request: CopyRequest(sources: [source], destination: root),
                              summary: summary).report(state: .stopped)
        precondition(CopyReportDetails.resumableIDs(in: [report, earlier, other]) == [other.id])
        precondition(CopyReportDetails.resumableIDs(in: [earlier, report, other]) == [earlier.id, other.id])
        precondition(CopyReportDetails(report: earlier).timeline.index(at: 0) == nil)
        let details = CopyReportDetails(report: report)
        precondition(details.timeline.index(at: 0) == 0 && details.timeline.index(at: 1) == 12)
        precondition(details.timeline.end(12) == 12.35 && details.timeline.file(3) == paths[3])
        precondition(details.verification.contains("совпадает") && details.comparison.contains("120 MB/s"))
        let pdfURL = root.appendingPathComponent("отчёт.pdf")
        let csvURL = root.appendingPathComponent("отчёт.csv")
        try await Task.detached {
            try CopyExport.pdf.write(report, to: pdfURL)
            try CopyExport.csv.write(report, to: csvURL)
        }.value
        guard let pdf = PDFDocument(url: pdfURL) else { fatalError("Invalid PDF") }
        let text = pdf.string ?? ""
        precondition(pdf.pageCount >= 4 && text.contains("Сообщение 200"))
        precondition(text.contains("Отчёт о копировании") && text.contains("Передано за запуск"))
        let csv = try String(contentsOf: csvURL, encoding: .utf8)
        precondition(csv.contains("Из них в готовых файлах") && csv.contains("Синхронизация (fsync)"))
        precondition(csv.components(separatedBy: "\"График\",").count == 14)
        precondition(csv.contains("\"Лето, файл \"\"1\"\"\""))
        precondition(csv.contains("\"'=CMD()\"") && csv.contains("\"' \t+234\""))
        precondition(csv.contains("\"'@1\"") && csv.contains("\"'-1+2\""))
        precondition(!csv.contains("\n=1+2"))
        do {
            try CopyExport.pdf.write(report, to: csvURL)
            fatalError("Unexpected overwrite")
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        let unchanged = try String(contentsOf: csvURL, encoding: .utf8)
        precondition(unchanged == csv)
        print("Copy report, PDF and CSV smoke: PASS")
    }
}
