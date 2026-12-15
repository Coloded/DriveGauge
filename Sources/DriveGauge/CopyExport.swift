import CopyCore
import CoreGraphics
import CoreText
import Foundation

enum CopyExport: String, CaseIterable, Sendable {
    case pdf, csv

    func write(_ report: CopyReport, to url: URL) throws {
        let details = CopyReportDetails(report: report)
        let data: Data
        switch self {
        case .pdf: data = try CopyPDF().render(details)
        case .csv: data = Self.csvData(details)
        }
        // A report must never replace a source, a destination or an older export.
        try data.write(to: url, options: .withoutOverwriting)
    }

    private static func csvField(_ field: String) -> String {
        let clean = field.components(separatedBy: .newlines).joined(separator: " ")
        let visible = clean.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        let protect = visible.first.map { "=+-@＝＋－＠".contains($0) } ?? false
        return "\"" + (protect ? "'" : "") + clean.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func csvData(_ details: CopyReportDetails) -> Data {
        let report = details.report
        var csv = "\u{FEFF}"
        func row(_ fields: [String]) {
            csv += fields.map(csvField).joined(separator: ",") + "\r\n"
        }
        row(["Раздел", "Название", "Значение", "Единица", "Файлов", "Байт", "MB/s", "Мбит/с", "Путь"])
        func info(_ label: String, _ value: String, _ unit: String = "") {
            row(["Итог", label, value, unit, "", "", "", "", ""])
        }
        func speed(_ section: String, _ label: String, _ rate: Double?,
                   count: String = "", bytes: String = "", time: String = "", file: String = "") {
            row([section, label, time, time.isEmpty ? "" : "с", count, bytes,
                 rate.map { String($0) } ?? "", rate.map { String($0 * 8) } ?? "", file])
        }
        info("Попытка", report.id.uuidString)
        info("Дата", ISO8601DateFormatter().string(from: report.started))
        info("Состояние", CopyReportDetails.state(report.state))
        for source in report.request.sources { info("Откуда", source.path) }
        info("Куда", report.request.destination.path)
        let summary = report.summary
        speed("Объём", "Всего", nil, count: String(summary.files), bytes: String(summary.bytes))
        speed("Объём", "Передано", report.averageMBps, count: String(report.copiedFiles), bytes: String(report.copiedBytes))
        if let completed = report.completedBytes {
            speed("Объём", "Из них в готовых файлах", nil, count: String(report.copiedFiles), bytes: String(completed))
        }
        speed("Объём", "Завершено ранее", nil, count: String(summary.existingFiles), bytes: String(summary.existingBytes))
        speed("Объём", "Передано частично ранее", nil, bytes: String(summary.partialBytes))
        speed("Объём", "Пропущено", nil, count: String(summary.skippedFiles), bytes: String(summary.skippedBytes))
        info("Папки", String(summary.folders))
        info("Общее время", String(report.copySeconds + report.verificationSeconds), "с")
        info("Время копирования", String(report.copySeconds), "с")
        if let seconds = report.syncSeconds { info("Синхронизация (fsync)", String(seconds), "с") }
        info("Производительность", String(report.filesPerSecond), "файлов/с")
        info("Число простоев", String(report.stallCount))
        info("Время простоя", String(report.stallSeconds), "с")
        info("Ошибки", String(report.errorCount))
        info("Повторы", String(report.retryCount))
        info("Предупреждения", String(report.warningCount))
        info("Проверка SHA-256", details.verification)
        info("Проверено", String(report.verifiedFiles), "файлов")
        info("Ошибки проверки", String(report.verificationErrors))
        info("Время проверки", String(report.verificationSeconds), "с")
        for (label, rate) in details.speeds { speed("Скорость", label, rate) }
        for (label, groups) in [("Размер", report.bySize), ("Тип", report.byType)] {
            for group in groups {
                speed(label, group.id, group.averageMBps, count: String(group.files), bytes: String(group.bytes))
            }
        }
        info("Стабильность", details.stability)
        if let percent = report.variationPercent { info("Коэффициент вариации", String(percent), "%") }
        speed("Тест диска", "Чтение источника", report.request.baselineRead)
        speed("Тест диска", "Запись приёмника", report.request.baselineWrite)
        info("Сравнение с тестами", details.comparison)
        info("Вывод", details.conclusion)
        for message in report.messages { info("Сообщение", message) }
        let timeline = details.timeline
        for index in timeline.values.indices {
            speed("График", "Конец интервала", timeline.values[index],
                  time: String(timeline.end(index)), file: timeline.file(index))
        }
        return Data(csv.utf8)
    }
}

// Draw Core Text lines directly in the PDF so Cyrillic remains selectable.
private final class CopyPDF {
    private let data = NSMutableData()
    private let context: CGContext
    private let margin: CGFloat = 38
    private let width: CGFloat = 519
    private var page = 0
    private var y: CGFloat = 0
    private let accent = CGColor(red: 0.02, green: 0.37, blue: 0.49, alpha: 1)

    init() throws {
        var paper = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &paper, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        self.context = context
    }

    private func startPage() {
        if page > 0 { context.endPDFPage() }
        page += 1
        context.beginPDFPage(nil)
        y = 798
        text("DriveGauge   /   Отчёт о копировании                                         Страница \(page)", size: 12, bold: true)
        y -= 10
    }

    private func space(_ height: CGFloat) {
        if y - height < margin { startPage() }
    }

    private func text(_ value: String, size: CGFloat = 10.5, bold: Bool = false) {
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): bold ? accent : CGColor(gray: 0.13, alpha: 1)
        ]
        let content = NSAttributedString(string: value, attributes: attributes)
        let setter = CTTypesetterCreateWithAttributedString(content)
        var index = 0
        while index < content.length {
            let count = CTTypesetterSuggestLineBreak(setter, index, width)
            guard count > 0 else { break }
            space(size + 5)
            let line = CTTypesetterCreateLine(setter, CFRange(location: index, length: count))
            context.textPosition = CGPoint(x: margin, y: y)
            CTLineDraw(line, context)
            index += count
            y -= size + 5
        }
    }

    private func section(_ title: String) {
        space(50)
        y -= 8
        text(title, size: 13, bold: true)
    }

    private func plot(_ series: CopyReportTimeline) {
        guard !series.values.isEmpty, series.seconds > 0 else { return }
        space(144)
        section("Скорость по времени")
        text("Пик на графике \(CopyReportDetails.number(series.peak)) MB/s · интервал до \(CopyReportDetails.duration(series.step))")
        let base = y - 78
        context.setStrokeColor(CGColor(gray: 0.78, alpha: 1))
        context.setLineWidth(0.5)
        context.stroke(CGRect(x: margin, y: base, width: width, height: 74))
        context.setStrokeColor(accent)
        context.setLineWidth(1.2)
        for index in series.values.indices {
            let x = margin + width * series.end(index) / series.seconds
            let height = 72 * series.values[index] / max(series.peak, 0.000_001)
            if index == 0 { context.move(to: CGPoint(x: margin, y: base + height)) }
            context.addLine(to: CGPoint(x: x, y: base + height))
        }
        context.strokePath()
        y = base - 14
        text("0 с → \(CopyReportDetails.duration(series.seconds))")
    }

    func render(_ details: CopyReportDetails) -> Data {
        let report = details.report
        startPage()
        text("\(details.started) · \(CopyReportDetails.state(report.state))", size: 15, bold: true)
        for source in report.request.sources { text("Откуда   \(source.path)") }
        text("Куда   \(report.request.destination.path)")
        section("Итог")
        text(details.conclusion)
        for (label, value) in details.transfer { text("\(label)   \(value)") }
        section("Скорость")
        for (label, rate) in details.speeds { text("\(label)   \(CopyReportDetails.speed(rate))") }
        text(CopyReportDetails.speedsNote)
        plot(details.timeline)
        section("Проверка целостности")
        for (label, value) in details.integrity { text("\(label)   \(value)") }
        section("Стабильность крупных файлов")
        text(details.stability)
        text(CopyReportDetails.stabilityNote)
        section("Сравнение с тестами дисков")
        text(details.comparison)
        for (label, groups) in [("По размеру", report.bySize), ("По типу", report.byType)] where groups.contains(where: { $0.files > 0 }) {
            section(label)
            for group in groups where group.files > 0 {
                text("\(group.id)   Файлов \(group.files) · \(CopyReportDetails.exactBytes(group.bytes)) · \(CopyReportDetails.speed(group.averageMBps))")
            }
        }
        if report.copiedFiles > 0 { text(CopyReportDetails.groupsNote) }
        if !report.messages.isEmpty {
            section("Последние сообщения")
            for message in report.messages { text(message) }
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
