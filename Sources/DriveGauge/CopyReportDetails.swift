import CopyCore
import Foundation

// The UI and both exports use the same labels, units and interpretation.
struct CopyReportDetails {
    let report: CopyReport

    static func number(_ number: Double, places: Int = 2) -> String {
        guard number.isFinite else { return "—" }
        if number > 0 && number < 0.001 { return "<0.001" }
        return number.formatted(.number.grouping(.never).precision(.fractionLength(0...(number < 1 ? 3 : places))))
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
        if seconds < 60 { return number(seconds) + " с" }
        let whole = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }

    static func bytes(_ value: Int64) -> String {
        if value == 0 { return "0 байт" }
        return value.formatted(.byteCount(style: .decimal).locale(Locale(identifier: "ru_RU")))
    }

    static func exactBytes(_ value: Int64) -> String {
        value < 1_000 ? "\(value.formatted()) Б" : "\(bytes(value)) · \(value.formatted()) Б"
    }

    static func percent(_ value: Int64, of total: Int64) -> String {
        guard total > 0 else { return "—" }
        if value <= 0 { return "0%" }
        if value >= total { return "100%" }
        let percent = Double(value) * 100 / Double(total)
        if percent < 0.01 { return "<0,01%" }
        if percent > 99.99 { return ">99,99%" }
        return percent.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "ru_RU"))) + "%"
    }

    static func action(_ action: CopyAction) -> String {
        switch action {
        case .reading: return "Чтение"
        case .writing: return "Запись"
        case .syncing: return "Синхронизация (fsync)"
        case .checking: return "Проверка SHA-256"
        case .publishing: return "Завершение файла"
        case .waiting: return "Ожидание"
        case .retrying: return "Ожидание повтора"
        case .throttling: return "Лимит скорости"
        }
    }

    static func speed(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\(number(value)) MB/s · \(number(value * 8)) Мбит/с"
    }

    static func state(_ state: CopyState) -> String {
        switch state {
        case .completed: return "Завершено"
        case .stopped: return "Остановлено"
        case .failed: return "Ошибка"
        case .running: return "Не завершено"
        case .paused: return "На паузе"
        }
    }

    // The store returns newest attempts first by SQLite rowid. The wall clock
    // can move backwards between a paused attempt and its completion.
    static func resumableIDs(in reports: [CopyReport]) -> Set<UUID> {
        var tasks = Set<UUID>()
        var result = Set<UUID>()
        for report in reports where tasks.insert(report.request.id).inserted && report.state != .completed {
            result.insert(report.id)
        }
        return result
    }

    var started: String { report.started.formatted(date: .abbreviated, time: .standard) }

    var speeds: [(String, Double?)] {
        guard report.copiedBytes > 0 else {
            return [("Средняя", nil), ("Медиана", nil), ("Минимум", nil), ("Максимум", nil)]
        }
        return [
            ("Средняя", report.copySeconds > 0 ? report.averageMBps : nil),
            ("Медиана", report.medianMBps), ("Минимум", report.minMBps), ("Максимум", report.maxMBps)
        ]
    }

    var comparison: String {
        let request = report.request
        guard let read = request.baselineRead, let write = request.baselineWrite,
              min(read, write) > 0, !report.summary.sameVolume, report.copiedBytes > 0 else {
            return "Для сравнения нужны замеры чтения источника и записи приёмника на разных томах за последние 30 дней и измеренная скорость копирования."
        }
        let reference = min(read, write)
        let ratio = report.averageMBps / reference * 100
        return "Чтение источника \(Self.number(read)) MB/s, запись приёмника \(Self.number(write)) MB/s. Средняя скорость копирования составила \(Self.number(ratio, places: 1))% от меньшего из этих результатов. На разницу влияют кэш, размер файлов и параллельность."
    }

    var stability: String {
        guard let value = report.variationPercent else { return "Недостаточно крупных файлов для оценки разброса скорости." }
        return "\(report.stability) · коэффициент вариации \(Self.number(value))%"
    }

    var conclusion: String {
        var notes = [String]()
        if report.state != .completed { notes.append("Отчёт отражает незавершённую попытку.") }
        if report.errorCount > 0 || report.verificationErrors > 0 {
            notes.append("Обнаружены ошибки. Проверьте сообщения перед использованием копии.")
        } else if report.copiedBytes == 0 {
            notes.append("Новых данных не передано. Оценить скорость нельзя.")
        } else {
            notes.append("За \(Self.duration(report.copySeconds)) передано \(Self.bytes(report.copiedBytes)) со средней скоростью \(Self.number(report.averageMBps)) MB/s.")
        }
        if report.stallCount > 0 {
            notes.append("Возможные простои от 3 с заняли \(Self.duration(report.stallSeconds)).")
        }
        if report.summary.sameVolume { notes.append("Источник и приёмник используют один том.") }
        if report.request.options.limitMBps > 0 {
            notes.append("Установлен предел \(report.request.options.limitMBps) MB/s.")
        }
        return notes.joined(separator: " ")
    }

    var verification: String {
        guard report.request.options.verify else { return "Проверка после копирования выключена" }
        if report.verificationErrors > 0 { return "Есть ошибки проверки SHA-256" }
        guard report.verifiedFiles > 0 else { return "Нет результатов сравнения SHA-256" }
        if report.verifiedFiles < report.copiedFiles { return "Сравнение SHA-256 завершено частично" }
        return "SHA-256 совпадает у проверенных файлов"
    }

    typealias Rows = [(String, String)]

    var transfer: Rows {
        let summary = report.summary
        var rows: Rows = [
            ("Всего", Self.exactBytes(summary.bytes)),
            ("Файлов / папок", "\(summary.files) / \(summary.folders)"),
            ("Передано за запуск", Self.exactBytes(report.copiedBytes))
        ]
        if let completed = report.completedBytes {
            rows.append(("Из них в готовых файлах", Self.exactBytes(completed)))
        }
        rows += [
            ("Готово файлов за запуск", "\(report.copiedFiles) из \(summary.remainingFiles)"),
            ("Завершено ранее", "\(Self.exactBytes(summary.existingBytes)) · файлов \(summary.existingFiles)"),
            ("Ранее передано частично", Self.exactBytes(summary.partialBytes)),
            ("Пропущено", "\(Self.exactBytes(summary.skippedBytes)) · файлов \(summary.skippedFiles)"),
            ("Общее время", Self.duration(report.copySeconds + report.verificationSeconds)),
            ("Копирование", Self.duration(report.copySeconds)),
            ("Производительность", "\(Self.number(report.filesPerSecond)) файлов/с")
        ]
        if let sync = report.syncSeconds {
            rows.append(("Синхронизация (fsync)", "\(Self.duration(sync)) в составе копирования"))
        }
        rows += [
            ("Возможные простои от 3 с", "\(report.stallCount) · \(Self.duration(report.stallSeconds))"),
            ("Ошибки и повторы", "Ошибок \(report.errorCount) · повторов \(report.retryCount) · предупреждений \(report.warningCount)")
        ]
        return rows
    }

    var integrity: Rows {
        [
            ("Сравнение SHA-256", verification),
            ("Проверено", "Файлов \(report.verifiedFiles) · несовпадений \(report.verificationErrors)"),
            ("Время проверки", Self.duration(report.verificationSeconds))
        ]
    }

    var timeline: CopyReportTimeline {
        CopyReportTimeline(values: report.copiedBytes > 0 ? report.speedSamples : [], files: report.sampleFiles,
                           step: report.sampleSeconds, seconds: report.copySeconds)
    }

    static let groupsNote = "Для завершённых файлов скорость равна объёму новых данных, делённому на сумму времён отдельных файлов. При параллельном копировании она отличается от общей скорости."
    static let stabilityNote = "Оценка учитывает файлы, для которых за эту попытку передано от 100 МБ. Чем меньше коэффициент вариации, тем стабильнее скорость."
    static let speedsNote = "Средняя скорость учитывает время копирования без пауз и финальной проверки SHA-256. Минимум, максимум и медиана рассчитаны по полным интервалам графика, если они есть. В длительных операциях интервалы объединяются."
}

struct CopyReportTimeline {
    let values: [Double]
    let files: [String]
    let step: Double
    let seconds: Double
    var peak: Double { values.max() ?? 0 }

    func end(_ index: Int) -> Double {
        min(seconds, Double(index + 1) * step)
    }

    func file(_ index: Int) -> String {
        files.indices.contains(index) ? files[index] : ""
    }

    func index(at fraction: Double) -> Int? {
        guard !values.isEmpty, step > 0, seconds > 0, fraction.isFinite else { return nil }
        let bucket = ceil(max(0, fraction) * seconds / step)
        return max(0, Int(min(Double(values.count), bucket)) - 1)
    }
}
