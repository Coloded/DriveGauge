import CopyCore
import SwiftUI

struct CopyDashboard: View {
    @ObservedObject var model: CopyModel
    let volumes: [VolumeInfo]
    let selected: VolumeInfo?
    @State private var draft = CopyOptions()
    @State private var settings = false
    private typealias Format = CopyReportDetails

    var body: some View {
        HStack(spacing: 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("МАРШРУТ").tracking(1.4).font(.caption.bold()).foregroundStyle(.secondary)
                        Spacer()
                        Button { draft = model.options; settings = true } label: {
                            Label("Параметры", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.cyan)
                        .disabled(model.busy)
                    }
                    location(source: true)
                    location(source: false)
                    if model.destination == nil, let selected {
                        Button {
                            model.select([selected.url], source: false)
                        } label: {
                            Label("В корень тома «\(selected.name)»", systemImage: "externaldrive")
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.cyan)
                    }
                    if let s = model.summary { plan(s) }
                    if let issue = model.historyError { Text(issue).foregroundStyle(.red) }
                    if let previous = model.unfinished, model.sources.isEmpty && !model.busy {
                        Button { model.resume(previous) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Продолжить копирование", systemImage: "arrow.clockwise.circle")
                                    .foregroundStyle(.orange).font(.headline)
                                Text(previous.request.destination.path).lineLimit(1).truncationMode(.middle)
                                Text(Format(report: previous).started).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                    Divider()
                    Label(model.options.verify ? "С проверкой SHA-256" : "Проверка SHA-256 выключена",
                          systemImage: model.options.verify ? "checkmark.shield" : "info.circle")
                    Text("Оригиналы и существующие файлы сохраняются. Новые копии останутся в папке назначения.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.hasSelection && !model.busy {
                        HStack {
                            Button("Проверить заново", action: model.scan)
                            Spacer()
                            Button("Сбросить выбор", action: model.reset)
                        }
                    }
                }
                .font(.callout)
                .padding(18)
            }
            .frame(width: 350)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.07)))
            VStack(spacing: 12) {
                Speedometer(speed: speed, phase: model.phase, detail: detail, title: title)
                    .frame(minHeight: 222, maxHeight: 340)
                transfer
                VStack(spacing: 6) {
                    Text(message)
                        .font(.callout.weight(.medium))
                        .foregroundColor(model.problem == nil ? .secondary : .orange)
                        .lineLimit(3).truncationMode(.middle)
                        .multilineTextAlignment(.center)
                        .help(message)
                    if model.busy, let r = model.report, !r.currentPath.isEmpty {
                        Text(r.currentPath).lineLimit(1).truncationMode(.middle)
                            .font(.caption).foregroundStyle(.secondary).help(r.currentPath)
                    }
                }
                .frame(minHeight: 42)
                controls
            }
            .frame(maxWidth: 540)
        }
        .frame(maxWidth: 920, maxHeight: 705)
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .sheet(isPresented: $settings) {
            CopySettings(options: $draft) { model.setOptions(draft) }
        }
        .sheet(isPresented: $model.showsHistory) {
            CopyHistoryView(reports: model.history, onResume: model.resume)
        }
        .sheet(isPresented: $model.showsReport) {
            if let report = model.report { CopyReportView(report: report) }
        }
    }

    private func location(source: Bool) -> some View {
        let paths = source ? model.sources.prefix(20).map(\.path) : [model.destination?.path].compactMap { $0 }
        let count = source ? model.sources.count : paths.count
        return Button {
            model.choose(source: source, directory: selected?.url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: source ? "doc.on.doc" : "folder.badge.plus")
                    .font(.title2).foregroundStyle(source ? Color.cyan : .orange)
                VStack(alignment: .leading, spacing: 5) {
                    Text(source ? "Откуда" : "Куда").font(.headline)
                    Text(paths.first.map { count > 1 ? "\($0) и ещё \(count - 1)" : $0 }
                         ?? (source ? "Выберите или перетащите файлы и папки" : "Выберите или перетащите папку"))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .help(paths.prefix(20).joined(separator: "\n"))
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL),
                  source || urls.count == 1 else { return false }
            model.select(urls, source: source)
            return true
        }
    }

    @ViewBuilder private func plan(_ s: CopySummary) -> some View {
        VStack(spacing: 7) {
            LabeledContent("Файлов / папок", value: "\(s.files) / \(s.folders)")
            LabeledContent("Всего", value: Format.bytes(s.bytes))
            if s.existingFiles > 0 { LabeledContent("Совпадают", value: "\(s.existingFiles) · \(Format.bytes(s.existingBytes))") }
            if s.partialBytes > 0 { LabeledContent("Передано ранее", value: Format.bytes(s.partialBytes)) }
            if s.skippedFiles > 0 { LabeledContent("Пропусков", value: "\(s.skippedFiles)") }
            if s.conflicts > 0 { LabeledContent("Совпадений имён", value: "\(s.conflicts)") }
            LabeledContent("Осталось", value: Format.bytes(max(0, s.remainingBytes - (model.report?.copiedBytes ?? 0))))
            LabeledContent("Свободно до начала", value: s.freeBytes.map(Format.bytes) ?? "—")
        }
        .monospacedDigit()
        if s.conflicts > 0 && model.options.conflict == .ask && !model.busy {
            HStack {
                Button("Пропустить") { resolve(.skip) }
                Button("Переименовать копии") { resolve(.rename) }
            }
        }
        if s.isNetwork {
            Label("По сети", systemImage: "network").foregroundStyle(.secondary)
        }
        ForEach(Array(s.warnings.prefix(3).enumerated()), id: \.offset) { _, text in
            Text(text).font(.caption).foregroundStyle(.orange)
        }
    }

    private func resolve(_ conflict: CopyConflict) {
        var next = model.options
        next.conflict = conflict
        model.setOptions(next)
    }

    private var speed: Double {
        guard let r = model.report else { return 0 }
        return model.busy ? r.currentMBps : r.averageMBps
    }

    private var detail: String? {
        guard let r = model.report else { return nil }
        return "\(r.copiedBytes.formatted()) байт" + (model.busy && r.idleSeconds >= 3 ? "\nБез записи \(Int(r.idleSeconds)) с" : "")
    }

    private var title: String {
        if model.stopping { return "ОСТАНОВКА" }
        if model.scanning { return "ПРОВЕРКА" }
        if model.busy { return model.status.contains("SHA") ? "ПРОВЕРКА" : "КОПИРОВАНИЕ" }
        if model.report != nil { return "СРЕДНЯЯ" }
        return model.ready ? "ГОТОВО К СТАРТУ" : "ОЖИДАНИЕ"
    }

    private var message: String {
        if let problem = model.problem { return problem }
        if !model.status.isEmpty { return model.status }
        return "Выберите файлы и папку назначения"
    }

    private var transfer: some View {
        let r = model.report
        let size = model.summary?.remainingBytes ?? 0
        let progress = size > 0 ? min(100, Int(Double(r?.copiedBytes ?? 0) * 100 / Double(size))) : 0
        return VStack(spacing: 10) {
            HStack {
                Text("Передано").foregroundStyle(.secondary)
                Spacer()
                Text("\(Format.bytes(r?.copiedBytes ?? 0)) из \(Format.bytes(size))")
                if size > 0 { Text("\(progress)%").foregroundStyle(.cyan) }
            }
            Divider()
            HStack {
                metric("Файлов", "\(r?.copiedFiles ?? 0) / \((model.summary?.files ?? 0) - (model.summary?.skippedFiles ?? 0) - (model.summary?.existingFiles ?? 0))")
                metric("Файлов/с", r.map { Format.number($0.filesPerSecond, places: 1) } ?? "—")
                metric("Средняя, MB/s", SpeedDisplay.make(r?.averageMBps).value)
            }
            HStack {
                metric("Прошло", r.map { Format.duration($0.copySeconds + $0.verificationSeconds) } ?? "—")
                metric("Осталось", model.busy ? (r?.etaSeconds.map(Format.duration) ?? "—") : "—")
                metric("Повторы / ошибки", "\(r?.retryCount ?? 0) / \(r?.errorCount ?? 0)")
            }
        }
        .font(.callout.weight(.semibold))
        .monospacedDigit()
        .padding(15)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.bold())
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if model.busy {
                if !model.scanning && model.options.resume {
                    action("Пауза", "pause.fill", .orange) { model.stop(pause: true) }
                }
                action("Остановить", "stop.fill", .red) { model.stop(pause: false) }
            } else {
                if model.report != nil {
                    action("Отчёт", "chart.xyaxis.line", .white) { model.showsReport = true }
                }
                if model.report?.state == .completed {
                    action("Новая задача", "plus", .cyan, model.reset)
                } else {
                    action(model.canContinue ? "Продолжить" : "Копировать", "play.fill", .cyan) {
                        model.start(volumes: volumes)
                    }
                    .disabled(!model.ready && !(model.canContinue && model.report != nil))
                }
            }
        }
        .disabled(model.stopping)
    }

    private func action(_ label: String, _ symbol: String, _ color: Color, _ execute: @escaping () -> Void) -> some View {
        Button(action: execute) {
            Label(label, systemImage: symbol)
                .font(.headline).foregroundStyle(.black)
                .padding(.horizontal, 20).frame(height: 44)
                .background(color, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct CopySettings: View {
    @Binding var options: CopyOptions
    let apply: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("Параметры копирования").font(.title2.bold())
            Form {
                Section {
                    Toggle("Докопировать прерванные файлы", isOn: $options.resume)
                    Toggle("Пропускать идентичные файлы после сверки", isOn: $options.skipVerified)
                    Toggle("Сохранять даты изменения", isOn: $options.preserveDates)
                    Toggle("Проверить копии по SHA-256", isOn: $options.verify)
                    Picker("Если имя занято", selection: $options.conflict) {
                        Text("Спросить до начала").tag(CopyConflict.ask)
                        Text("Пропустить").tag(CopyConflict.skip)
                        Text("Переименовать копию").tag(CopyConflict.rename)
                    }
                }
                Section {
                    Picker("Параллельные файлы", selection: $options.threads) {
                        Text("Автоматически").tag(0)
                        ForEach([1, 2, 4, 8], id: \.self) { Text(String($0)).tag($0) }
                    }
                    Picker("Ограничение скорости", selection: $options.limitMBps) {
                        Text("Нет").tag(0)
                        ForEach([1, 5, 10, 25, 50, 100, 250, 500], id: \.self) { Text("\($0) MB/s").tag($0) }
                    }
                    Stepper("Повторов при сбое — \(options.retries)", value: $options.retries, in: 0...5)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Применить") { dismiss(); apply() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480, height: 465)
    }
}
