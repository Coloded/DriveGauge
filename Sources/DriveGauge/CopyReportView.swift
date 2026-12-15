import AppKit
import CopyCore
import SwiftUI
import UniformTypeIdentifiers

struct CopyReportView: View {
    let report: CopyReport
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var exportError: String?
    @State private var exportedURL: URL?

    private var details: CopyReportDetails { .init(report: report) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Отчёт о копировании").font(.title2.bold())
                    Text("\(details.started) · \(CopyReportDetails.state(report.state))")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if exporting {
                    Text("Сохраняем отчёт…").foregroundStyle(.secondary)
                } else if let url = exportedURL {
                    Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.link)
                }
                ForEach(CopyExport.allCases, id: \.self) { format in
                    Button { save(format) } label: {
                        Label(format.rawValue.uppercased(), systemImage: "square.and.arrow.down")
                    }
                    .disabled(exporting)
                }
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(22)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    routes
                    speeds
                    panel("Скорость по времени", icon: "chart.xyaxis.line") {
                        CopyReportChart(timeline: details.timeline)
                    }
                    panel("Итог", icon: "text.alignleft") {
                        Text(details.conclusion)
                        Text(details.comparison).foregroundStyle(.secondary)
                    }
                    panel("Передача", icon: "arrow.left.arrow.right") { rows(details.transfer) }
                    panel("Проверка целостности", icon: "checkmark.shield") { rows(details.integrity) }
                    panel("Стабильность крупных файлов", icon: "waveform.path.ecg") {
                        Text(details.stability)
                        Text(CopyReportDetails.stabilityNote).foregroundStyle(.secondary)
                    }
                    if report.copiedFiles > 0 && (!report.bySize.isEmpty || !report.byType.isEmpty) {
                        panel("По размеру и типу", icon: "folder") {
                            groups("Размер", report.bySize)
                            groups("Тип", report.byType)
                            Text(CopyReportDetails.groupsNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !report.messages.isEmpty {
                        panel("Последние сообщения", icon: "list.bullet") {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(report.messages.indices, id: \.self) { index in
                                    Text(report.messages[index]).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                .padding(22)
            }
        }
        .frame(width: 900, height: 640)
        .alert("Не удалось сохранить отчёт", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(exportError ?? "") }
    }

    private var routes: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow(alignment: .top) {
                Text("Откуда").foregroundStyle(.secondary)
                if report.request.sources.count > 1 {
                    DisclosureGroup("Выбрано объектов · \(report.request.sources.count)") {
                        LazyVStack(alignment: .leading) {
                            ForEach(report.request.sources.indices, id: \.self) {
                                Text(report.request.sources[$0].path).textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    Text(report.request.sources.first?.path ?? "—").textSelection(.enabled)
                }
            }
            GridRow(alignment: .top) {
                Text("Куда").foregroundStyle(.secondary)
                Text(report.request.destination.path).textSelection(.enabled)
            }
        }
    }

    private var speeds: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ForEach(details.speeds, id: \.0) { label, rate in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label).font(.caption).foregroundStyle(.secondary)
                        Text(rate.map { CopyReportDetails.number($0) + " MB/s" } ?? "—")
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(label == "Средняя" ? Color.cyan : .primary)
                        Text(rate.map { CopyReportDetails.number($0 * 8) + " Мбит/с" } ?? "—")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
                }
            }
            Text(CopyReportDetails.speedsNote).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func panel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.045)))
    }

    private func rows(_ values: CopyReportDetails.Rows) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 30, verticalSpacing: 6) {
            ForEach(values, id: \.0) { label, value in
                GridRow {
                    Text(label).foregroundStyle(.secondary)
                    Text(value).monospacedDigit().textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private func groups(_ label: String, _ groups: [CopyGroup]) -> some View {
        let rows = groups.filter { $0.files > 0 }
        if !rows.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
                GridRow {
                    Text(label).frame(width: 160, alignment: .leading)
                    Text("Файлов")
                    Text("Передано").frame(width: 120, alignment: .leading)
                    Text("Средняя скорость")
                }
                .font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(rows) { group in
                    GridRow {
                        Text(group.id)
                        Text(group.files.formatted())
                        Text(CopyReportDetails.bytes(group.bytes))
                        Text(CopyReportDetails.speed(group.averageMBps))
                    }
                    .monospacedDigit()
                }
            }
        }
    }

    @MainActor private func save(_ format: CopyExport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .pdf ? .pdf : .commaSeparatedText]
        panel.nameFieldStringValue = "DriveGauge-\(report.id.uuidString.prefix(8)).\(format.rawValue)"
        panel.canCreateDirectories = true
        panel.message = "Выберите новое имя файла. В отчёт входят пути к исходным и скопированным данным."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            exporting = true
            exportedURL = nil
            Task { @MainActor in
                defer { exporting = false }
                do {
                    let value = report
                    try await Task.detached(priority: .utility) { try format.write(value, to: url) }.value
                    exportedURL = url
                } catch {
                    exportError = (error as? CocoaError)?.code == .fileWriteFileExists
                        ? "Файл уже существует. Выберите другое имя."
                        : error.localizedDescription
                }
            }
        }
    }
}

struct CopyHistoryView: View {
    let reports: [CopyReport]
    let onResume: (CopyReport) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: CopyReport?

    var body: some View {
        let resumable = CopyReportDetails.resumableIDs(in: reports)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("История копирования").font(.title2.bold())
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if reports.isEmpty {
                Text("Здесь появятся отчёты о копировании")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(reports) { report in
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("\(report.started.formatted(date: .abbreviated, time: .standard)) · \(CopyReportDetails.state(report.state))")
                                        .font(.headline)
                                    let source = report.request.sources.first?.lastPathComponent ?? "—"
                                    let extra = report.request.sources.count > 1 ? " +\(report.request.sources.count - 1)" : ""
                                    Text("\(source)\(extra) → \(report.request.destination.path)")
                                        .lineLimit(1).truncationMode(.middle)
                                    Text("\(CopyReportDetails.bytes(report.copiedBytes)) · \(CopyReportDetails.duration(report.copySeconds)) · \(CopyReportDetails.number(report.averageMBps)) MB/s")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if resumable.contains(report.id) {
                                    Button("Продолжить") {
                                        dismiss()
                                        onResume(report)
                                    }
                                }
                                Button("Отчёт") { selected = report }
                            }
                            .padding(13)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 800, height: 540)
        .sheet(item: $selected) { report in CopyReportView(report: report) }
    }
}
