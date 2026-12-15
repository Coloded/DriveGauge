import AppKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = BenchmarkModel()
    @StateObject private var copy = CopyModel()
    @State private var copying = false
    @State private var showsSMART = false
    @State private var showsResults = false
    @State private var showsHistory = false

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.043, blue: 0.055).ignoresSafeArea()
            HStack(spacing: 0) {
                sidebar
                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .frame(width: 1)
                dashboard
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didMountNotification)) { _ in
            model.refreshVolumes()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            model.refreshVolumes()
        }
        .sheet(isPresented: $showsSMART) {
            SMARTDetailView(info: model.smartInfo, isLoading: model.isLoadingSMART)
        }
        .sheet(isPresented: $showsResults) {
            BenchmarkResultsView(result: model.result)
        }
        .sheet(isPresented: $showsHistory) {
            TestHistoryView(
                records: model.testHistory,
                selectedID: model.selectedHistoryID,
                error: model.historyError,
                canLoadMore: model.historyOffset < model.historyCount,
                loadMore: model.loadMoreHistory
            ) { record in
                model.selectHistory(record)
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("DriveGauge")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                Spacer()
                Button(action: model.refreshVolumes) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Обновить список дисков")
                .disabled(model.isRunning)
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 22)

            Text("ДИСКИ И ТОМА")
                .font(.caption2.weight(.bold))
                .tracking(1.4)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.bottom, 9)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(model.volumes) { volume in
                        VolumeRow(
                            volume: volume,
                            isSelected: model.selectedVolumeID == volume.id
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.selectVolume(volume.id)
                        }
                    }
                }
                .padding(.horizontal, 10)
            }

            if model.volumes.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.questionmark")
                        .font(.largeTitle)
                    Text("Диски не найдены")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if model.selectedVolume != nil {
                SMARTSidebarCard(info: model.smartInfo, isLoading: model.isLoadingSMART) {
                    showsSMART = true
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

                HistorySidebarCard(
                    latest: model.testHistory.first,
                    count: model.historyCount,
                    error: model.historyError
                ) {
                    showsHistory = true
                }
                .disabled(model.isRunning)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !copying, copy.unfinished != nil {
                    Button {
                        copying = true
                        copy.showsHistory = true
                    } label: {
                        Label("Незавершённое копирование", systemImage: "pause.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                    .disabled(model.isRunning)
                }
                Button {
                    UpdateController.shared.checkForUpdates()
                } label: {
                    Label("Проверить обновления", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.cyan)
                .disabled(copy.busy || model.isRunning)
                Label("Сетевые диски появятся после подключения в Finder", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("DriveGauge · сборка \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(18)
        }
        .frame(width: 300)
        .background(Color.white.opacity(0.025))
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            header
            if copying {
                CopyDashboard(model: copy, volumes: model.volumes, selected: model.selectedVolume)
            } else {
                benchmark
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var benchmark: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 10)

            HStack(alignment: .top, spacing: 18) {
                TestHistoryPanel(
                    mode: model.benchmarkMode,
                    isNetwork: isNetwork,
                    metrics: model.completedMetrics,
                    phase: model.phase,
                    currentSpeed: model.currentSpeed
                )
                .frame(width: 290)

                VStack(spacing: 12) {
                    Speedometer(
                        speed: model.currentSpeed,
                        phase: model.phase,
                        detail: speedometerDetail
                    )
                        .frame(maxWidth: 520, maxHeight: 350)

                    HStack(spacing: 12) {
                        ResultCard(
                            title: "ЗАПИСЬ",
                            value: model.writeSpeed,
                            color: .orange,
                            isActive: model.phase == .writing,
                            progress: model.phase == .writing ? model.progress : nil,
                            icon: "arrow.down.to.line"
                        )
                        ResultCard(
                            title: "ЧТЕНИЕ",
                            value: model.readSpeed,
                            color: .cyan,
                            isActive: model.phase == .reading,
                            progress: model.phase == .reading ? model.progress : nil,
                            icon: "arrow.up.to.line"
                        )
                    }

                    CapabilityPanel(
                        writeSpeed: model.result?.recommendationWriteMBps,
                        readSpeed: model.result?.recommendationReadMBps,
                        isNetwork: isNetwork
                    )
                }
                .frame(maxWidth: 520)
            }
            .frame(maxWidth: 880, maxHeight: 555)
            .padding(.horizontal, 24)

            Spacer(minLength: 12)
            controls
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isNetwork: Bool { model.selectedVolume?.isLocal == false }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(copying ? "Копирование" : (model.selectedVolume?.name ?? "Выберите диск"))
                    .font(.system(size: 25, weight: .bold, design: .rounded))
                    .lineLimit(1)
                if copying {
                    Text("Измерение на ваших файлах")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let volume = model.selectedVolume {
                    HStack(spacing: 7) {
                        VolumeDescription(volume: volume)
                        if let free = volume.freeText {
                            Text("·")
                            Text("свободно \(free)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Picker("Режим", selection: Binding(
                get: { copying ? "copy" : model.benchmarkMode.rawValue },
                set: { value in
                    copying = value == "copy"
                    if let mode = BenchmarkMode(rawValue: value) {
                        model.configure(mode: mode, size: model.testSize)
                    }
                }
            )) {
                ForEach(BenchmarkMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue).disabled(isNetwork && mode != .standard)
                }
                Text("Копировать").tag("copy")
            }
            .pickerStyle(.menu)
            .frame(width: 185)
            .disabled(model.isRunning || copy.busy)
            .help(copying ? "Копирование файлов с измерением скорости" : (isNetwork ? "Стандартный тест с адаптивным объёмом или копирование" : model.benchmarkMode.detail))

            if copying {
                Button {
                    copy.loadHistory()
                    copy.showsHistory = true
                } label: {
                    Label("История копирования", systemImage: "clock.arrow.circlepath")
                }
                .disabled(copy.busy)
            } else {
                sizePicker
            }
        }
        .padding(.horizontal, 30)
        .padding(.top, 23)
    }

    private var sizePicker: some View {
            Picker(isNetwork ? "Лимит" : "Размер", selection: Binding(
                get: { model.testSize },
                set: { model.configure(mode: model.benchmarkMode, size: $0) }
            )) {
                ForEach(TestSize.allCases) { size in
                    Text(size.title).tag(size)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
            .disabled(model.isRunning)
    }

    private var controls: some View {
        VStack(spacing: 9) {
            Button(action: model.toggleTest) {
                HStack(spacing: 9) {
                    Image(systemName: model.isRunning ? "stop.fill" : "play.fill")
                    Text(model.phase == .stopping ? "ОСТАНОВКА…" : model.isRunning ? "ОСТАНОВИТЬ" : "НАЧАТЬ ТЕСТ")
                }
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .tracking(0.7)
                .frame(width: 205, height: 48)
                .background(
                    Capsule().fill(
                        model.isRunning
                            ? Color.red
                            : (model.startBlockReason == nil ? Color.cyan : Color.gray.opacity(0.35))
                    )
                )
                .foregroundStyle(Color(red: 0.03, green: 0.045, blue: 0.055))
                .shadow(color: (model.isRunning ? Color.red : Color.cyan).opacity(0.25), radius: 18)
                .opacity(!model.isRunning && model.startBlockReason != nil ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            .disabled(model.phase == .stopping || (!model.isRunning && model.startBlockReason != nil))

            if case let .failed(message) = model.phase {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            } else if !model.isRunning, let reason = model.startBlockReason {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            } else {
                Text(statusCaption)
                    .font(.caption)
                    .foregroundStyle(model.isRunning ? .secondary : .tertiary)
            }

            if model.result != nil {
                Button("Подробные результаты") { showsResults = true }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private var statusCaption: String {
        let percentage = Int((model.progress * 100).rounded())
        switch model.phase {
        case .preparing:
            return model.currentStage.isEmpty ? "Подготавливаем тестовый файл \(model.testSize.title)…" : model.currentStage
        case .writing:
            return "\(model.currentStage) • запись \(percentage)%\(timingText)"
        case .reading:
            return "\(model.currentStage) • чтение \(percentage)%\(timingText)"
        case .stopping:
            return model.currentStage
        case .finished:
            if isNetwork { return "\(model.currentStage) • Mac → сеть → сервер → файловая система" }
            return "\(model.currentStage) • \(model.benchmarkMode.title) • \(model.testSize.title)"
        default:
            if !model.currentStage.isEmpty { return model.currentStage }
            return isNetwork
                ? "Mac → сеть → сервер → файловая система • адаптивный объём до \(model.testSize.title)"
                : "Будет создан и автоматически удалён временный файл \(model.testSize.title)"
        }
    }

    private var speedometerDetail: String? {
        switch model.phase {
        case .preparing:
            return model.currentStage + timingText
        case .writing:
            return "Записано \(transferredText)"
        case .reading:
            return "Прочитано \(transferredText)"
        case .stopping:
            return model.currentStage
        case .finished:
            guard let primary = model.completedMetrics.first else { return nil }
            if primary.id == "network-adaptive" {
                return "Прочитано \(model.transferredBytes.formatted()) байт"
            }
            guard model.completedMetrics.count > 1 else { return nil }
            return "Чтение · \(primary.blockSize == 4_096 ? "RND 4K" : "SEQ 1M") · QD\(primary.queueDepth)"
        default:
            return nil
        }
    }

    private var transferredText: String {
        let completed = model.transferredBytes.formatted(
            .number.grouping(.automatic).locale(Locale(identifier: "ru_RU"))
        )
        let total = model.transferTotalBytes.formatted(
            .number.grouping(.automatic).locale(Locale(identifier: "ru_RU"))
        )
        return "\(completed)\nиз \(total) байт"
    }

    private var timingText: String {
        if let idle = model.idleSeconds, idle >= 3 { return " · нет передачи \(Int(idle)) с" }
        guard let elapsed = model.elapsedSeconds, model.phase == .writing || model.phase == .reading else { return "" }
        let duration = " · \(Int(elapsed)) с" + (model.phaseLimitSeconds.map { " · лимит \(Int($0)) с" } ?? "")
        let remainingBytes = max(0, model.transferTotalBytes - model.transferredBytes)
        guard model.currentSpeed > 0, remainingBytes > 0 else { return duration }
        var remaining = (Double(remainingBytes) / 1_000_000 / model.currentSpeed).rounded()
        if let limit = model.phaseLimitSeconds { remaining = min(remaining, (limit - elapsed).rounded(.up)) }
        guard remaining.isFinite, remaining > 0, remaining < 86_400 else { return duration }
        return duration + " · осталось ≈\(Int(remaining)) с"
    }
}

private struct TestHistoryPanel: View {
    struct Profile: Identifiable {
        let id: String
        let shortTitle: String
        let random: Bool

        var subtitle: String {
            if id == "network-adaptive" { return "Адаптивный объём" }
            if random { return "Отзывчивость и мелкие файлы" }
            return id == "seq-q8" ? "Пиковая пропускная способность" : "Большие файлы и видео"
        }
    }

    let mode: BenchmarkMode
    let isNetwork: Bool
    let metrics: [BenchmarkMetric]
    let phase: BenchmarkPhase
    let currentSpeed: Double

    private var profiles: [Profile] {
        // History may contain pre-adaptive network runs with the original local profiles.
        if metrics.contains(where: { $0.id == "network-adaptive" }) || (isNetwork && metrics.isEmpty) {
            return [.init(id: "network-adaptive", shortTitle: "Сеть · 1 МиБ · QD1", random: false)]
        }
        return BenchmarkEngine.workloads(for: mode).map { workload in
            let name = workload.random ? "RND 4K" : "SEQ 1M"
            return Profile(id: workload.id, shortTitle: "\(name) · QD\(workload.queueDepth)", random: workload.random)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("РЕЗУЛЬТАТЫ ТЕСТОВ")
                        .font(.caption2.bold())
                        .tracking(1.2)
                    Text("Каждый способ измеряется отдельно")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(metrics.count)/\(profiles.count)")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(15)

            Divider().opacity(0.35)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        profileRow(profile, number: index + 1)
                    }
                }
                .padding(10)
            }
        }
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 17).fill(Color.white.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 17).stroke(Color.white.opacity(0.06), lineWidth: 1))
    }

    @ViewBuilder
    private func profileRow(_ profile: Profile, number: Int) -> some View {
        let metric = metrics.first(where: { $0.id == profile.id })
        let active = metric == nil && number == metrics.count + 1 && (phase == .writing || phase == .reading)

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(metric != nil ? Color.green.opacity(0.18) : (active ? Color.cyan.opacity(0.18) : Color.white.opacity(0.055)))
                        .frame(width: 27, height: 27)
                    if metric != nil {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.green)
                    } else {
                        Text("\(number)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(active ? .cyan : .secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.shortTitle)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                    Text(profile.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if active {
                    Text(phase == .writing ? "ЗАПИСЬ" : "ЧТЕНИЕ")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(phase == .writing ? .orange : .cyan)
                }
            }

            if let metric {
                HStack(spacing: 8) {
                    historyValue("ЗАПИСЬ", metric.writeMBps, metric.writeIOPS, .orange, profile.random)
                    historyValue("ЧТЕНИЕ", metric.readMBps, metric.readIOPS, .cyan, profile.random)
                }
            } else if active {
                let display = SpeedDisplay.make(currentSpeed)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(display.value)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(display.unit).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("выполняется")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(isFinished ? "Не выполнялся" : "Ожидает")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(active ? Color.cyan.opacity(0.055) : Color.white.opacity(metric == nil ? 0.018 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(active ? Color.cyan.opacity(0.32) : Color.white.opacity(0.04), lineWidth: 1)
        )
    }

    private func historyValue(
        _ title: String, _ speed: Double, _ iops: Double,
        _ color: Color, _ showsIOPS: Bool
    ) -> some View {
        let display = SpeedDisplay.make(speed)
        return VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 8, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(color)
            Text("\(display.value) \(display.unit)")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .monospacedDigit()
            if showsIOPS {
                Text(String(format: "%.0f IOPS", iops))
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.07)))
    }

    private var isFinished: Bool {
        if case .finished = phase { return true }
        if case .failed = phase { return true }
        return false
    }
}

private struct CapabilityPanel: View {
    let writeSpeed: Double?
    let readSpeed: Double?
    let isNetwork: Bool

    var body: some View {
        Group {
            if let writeSpeed, let readSpeed {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("ВИДЕО · ОЦЕНКА", systemImage: "info.circle")
                            .font(.caption2.weight(.bold))
                            .tracking(0.7)
                        Text(isNetwork ? "Для сети с запасом 20%" : "Для диска с запасом 20%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider().frame(height: 44)

                    CapabilityValue(
                        icon: "play.rectangle.fill",
                        label: "ПРОСМОТР",
                        value: VideoThroughput(megabytesPerSecond: readSpeed),
                        color: .cyan
                    )
                    .frame(maxWidth: .infinity)

                    Divider().frame(height: 44)

                    CapabilityValue(
                        icon: "film.stack.fill",
                        label: "ЗАПИСЬ ВИДЕО",
                        value: VideoThroughput(megabytesPerSecond: writeSpeed),
                        color: .orange
                    )
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 17)
                .help("Сравните битрейт видео с 80% измеренной последовательной скорости в Мбит/с. Примеры условны. Важны пики битрейта, кодек и мощность Mac. Просмотр и запись оценены по отдельности.")
            } else {
                HStack(spacing: 11) {
                    Image(systemName: "sparkles.tv")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ВИДЕО · ОЦЕНКА")
                            .font(.caption2.weight(.bold))
                            .tracking(1.1)
                        Text(isNetwork ? "Рекомендации появятся после сетевого теста" : "Для оценки нужен стандартный или полный тест")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 17)
            }
        }
        .frame(height: 68)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.035)))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.055), lineWidth: 1)
        )
    }

}

private struct CapabilityValue: View {
    let icon: String
    let label: String
    let value: VideoThroughput
    let color: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(.secondary)
                Text(value.title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let example = value.example {
                    Text(example)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
    }
}

private struct VolumeDescription: View {
    let volume: VolumeInfo

    var body: some View {
        HStack(spacing: 6) {
            if let hint = volume.usb2Hint {
                Text(volume.kind).foregroundStyle(.orange).help(hint)
            } else {
                Text(volume.kind)
            }
            Text("·")
            Text(volume.capacityText)
        }
        .lineLimit(1)
    }
}

private struct VolumeRow: View {
    let volume: VolumeInfo
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(isSelected ? Color.cyan.opacity(0.16) : Color.white.opacity(0.055))
                    .frame(width: 38, height: 38)
                Image(systemName: volume.icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? .cyan : .secondary)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(volume.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if volume.isReadOnly {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }
                VolumeDescription(volume: volume)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? Color.white.opacity(0.075) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isSelected ? Color.cyan.opacity(0.24) : Color.clear, lineWidth: 1)
        )
    }
}

private struct ResultCard: View {
    let title: String
    let value: Double?
    let color: Color
    let isActive: Bool
    let progress: Double?
    let icon: String

    private var speedDisplay: SpeedDisplay { .make(value) }

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 38, height: 38)
                .background(Circle().fill(color.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2.weight(.bold))
                    .tracking(1.2)
                    .foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(speedDisplay.value)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                    Text(speedDisplay.unit)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let progress {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 17)
        .frame(height: 76)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.045)))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(isActive ? color.opacity(0.4) : Color.white.opacity(0.055), lineWidth: 1)
        )
    }
}

private struct SMARTSidebarCard: View {
    let info: SMARTInfo?
    let isLoading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: healthIcon)
                    .foregroundStyle(healthColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SMART И ЗДОРОВЬЕ")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(1)
                        .foregroundStyle(.secondary)
                    Text(isLoading ? "Чтение данных…" : (info?.status ?? "Нет данных"))
                        .font(.caption.weight(.semibold))
                    if let remaining = info?.remainingLife {
                        Text("Ресурс SSD: \(remaining)%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.045)))
        }
        .buttonStyle(.plain)
    }

    private var healthIcon: String {
        guard let health = info?.health else { return "waveform.path.ecg" }
        switch health {
        case .healthy: return "checkmark.shield.fill"
        case .limited: return "questionmark.diamond.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failing: return "xmark.octagon.fill"
        case .unsupported: return "questionmark.circle"
        }
    }

    private var healthColor: Color {
        guard let health = info?.health else { return .secondary }
        switch health {
        case .healthy: return .green
        case .limited: return .orange
        case .warning: return .orange
        case .failing: return .red
        case .unsupported: return .secondary
        }
    }
}

private struct HistorySidebarCard: View {
    let latest: StoredBenchmark?
    let count: Int
    let error: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ИСТОРИЯ ТЕСТОВ")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(1)
                        .foregroundStyle(.secondary)
                    if let error {
                        Text(error).lineLimit(1).foregroundStyle(.orange)
                    } else if let latest {
                        Text(latest.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption.weight(.semibold))
                        Text("\(latest.mode.title) · всего \(count)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Тестов пока нет")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.045)))
        }
        .buttonStyle(.plain)
        .disabled(error == nil && latest == nil)
    }
}

private struct TestHistoryView: View {
    let records: [StoredBenchmark]
    let selectedID: Int64?
    let error: String?
    let canLoadMore: Bool
    let loadMore: () -> Void
    let onSelect: (StoredBenchmark) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("История тестов")
                        .font(.title2.bold())
                    Text(records.first?.volumeName ?? "Выбранный диск")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            if records.isEmpty && error == nil {
                VStack(spacing: 10) {
                    Image(systemName: "clock")
                        .font(.largeTitle)
                    Text("История пуста")
                        .font(.headline)
                    Text("Завершённые тесты появятся здесь автоматически")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(records) { record in
                            Button {
                                onSelect(record)
                                dismiss()
                            } label: {
                                historyRow(record)
                            }
                            .buttonStyle(.plain)
                        }
                        if canLoadMore {
                            Button("Показать более ранние тесты", action: loadMore)
                                .padding(.vertical, 8)
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 680, height: 560)
    }

    private func historyRow(_ record: StoredBenchmark) -> some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(selectedID == record.id ? Color.cyan.opacity(0.18) : Color.white.opacity(0.055))
                    .frame(width: 38, height: 38)
                Image(systemName: selectedID == record.id ? "checkmark" : "gauge.with.needle")
                    .foregroundStyle(selectedID == record.id ? .cyan : .secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(record.date.formatted(date: .long, time: .shortened))
                    .font(.headline)
                Text(historyDescription(record))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            historySpeed("ЗАПИСЬ", record.result.writeMBps, .orange)
            historySpeed("ЧТЕНИЕ", record.result.readMBps, .cyan)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 13)
                .fill(selectedID == record.id ? Color.cyan.opacity(0.055) : Color.white.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(selectedID == record.id ? Color.cyan.opacity(0.3) : Color.white.opacity(0.05), lineWidth: 1)
        )
    }

    private func historyDescription(_ record: StoredBenchmark) -> String {
        if let metadata = record.result.metadata, metadata.engine == "network-adaptive", let bytes = metadata.testedBytes {
            return "Сетевой · \(bytes.formatted()) байт · лимит \(record.size.title)"
        }
        return "\(record.mode.title) · \(record.size.title) · профилей \(record.result.metrics.count)"
    }

    private func historySpeed(_ title: String, _ value: Double, _ color: Color) -> some View {
        let display = SpeedDisplay.make(value)
        return VStack(alignment: .trailing, spacing: 2) {
            Text(title)
                .font(.system(size: 8, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(color)
            Text(display.value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(display.unit)
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
        }
        .frame(width: 66)
    }
}

private struct SMARTDetailView: View {
    let info: SMARTInfo?
    let isLoading: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SMART и состояние диска")
                        .font(.title2.bold())
                    Text("Данные накопителя через IOKit или diskutil")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }
            }

            if isLoading {
                HStack { ProgressView(); Text("Чтение SMART…") }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let info {
                HStack(spacing: 12) {
                    Image(systemName: info.health == .healthy ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundStyle(info.health == .healthy ? .green : .orange)
                    VStack(alignment: .leading) {
                        Text(info.status).font(.headline)
                        Text(info.model ?? "Модель не сообщается").foregroundStyle(.secondary)
                    }
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    SMARTValue(title: "ИЗНОС", value: info.percentageUsed.map { "\($0)% использовано" } ?? "—")
                    SMARTValue(title: "ОСТАЛОСЬ РЕСУРСА", value: info.remainingLife.map { "\($0)%" } ?? "—")
                    SMARTValue(title: "ТЕМПЕРАТУРА", value: info.temperatureCelsius.map { "\($0) °C" } ?? "—")
                    SMARTValue(title: "НАРАБОТКА", value: info.powerOnHours.map { "\($0) ч" } ?? "—")
                    SMARTValue(title: "ВКЛЮЧЕНИЯ", value: info.powerCycles.map(String.init) ?? "—")
                    SMARTValue(title: "ОШИБКИ НОСИТЕЛЯ", value: info.mediaErrors.map(String.init) ?? "—")
                    SMARTValue(title: "ПРОЧИТАНО", value: formattedBytes(info.dataReadBytes))
                    SMARTValue(title: "ЗАПИСАНО", value: formattedBytes(info.dataWrittenBytes))
                    SMARTValue(title: "ИНТЕРФЕЙС", value: info.interface ?? "—")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("СОСТОЯНИЕ И ЗАМЕЧАНИЯ")
                        .font(.caption2.bold()).tracking(1.1).foregroundStyle(.secondary)
                    if info.issues.isEmpty {
                        if info.health == .healthy {
                            Label("В доступных данных нет предупреждений", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Text("Дополнительных данных нет").foregroundStyle(.secondary)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(info.issues) { issue in
                                    Label(issue.text, systemImage: issue.severity == .critical ? "xmark.octagon.fill" : "info.circle.fill")
                                        .foregroundStyle(issue.severity == .critical ? .red : (issue.severity == .warning ? .orange : .secondary))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else {
                Text("Данные SMART недоступны").foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 650, height: 500)
    }

    private func formattedBytes(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .decimal)
    }
}

private struct SMARTValue: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 9, weight: .bold)).tracking(0.8).foregroundStyle(.secondary)
            Text(value).font(.system(size: 14, weight: .semibold, design: .rounded)).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.045)))
    }
}

private struct BenchmarkResultsView: View {
    let result: BenchmarkResult?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("Подробные результаты").font(.title2.bold())
                        if let result {
                            Text(result.metadata?.algorithmVersion == 2 ? "Методика 2" : "Ранняя методика")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("Скорость в MB/s, для нескольких проходов показана медиана. Объём указан за проход.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { dismiss() }
            }

            if let result {
                let hasLatency = result.metrics.contains { $0.writeP95ms != nil || $0.readP95ms != nil }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("ПРОФИЛЬ")
                        Text("ЗАПИСЬ")
                        Text("ЧТЕНИЕ")
                        Text("IOPS ЗАП.")
                        Text("IOPS ЧТ.")
                        if hasLatency {
                            Text("P95 ЗАП.")
                            Text("P95 ЧТ.")
                        }
                    }
                    .font(.caption2.bold()).foregroundStyle(.secondary)
                    Divider().gridCellColumns(hasLatency ? 7 : 5)
                    ForEach(result.metrics) { metric in
                        GridRow {
                            VStack(alignment: .leading) {
                                Text(metric.title).font(.headline)
                                Text(metric.iterations == 1 ? "1 проход" : "\(metric.iterations) прохода")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            throughput(metric.writeMBps, bytes: metric.writeBytes ?? result.metadata?.testedBytes)
                            throughput(metric.readMBps, bytes: metric.readBytes ?? result.metadata?.testedBytes)
                            Text(String(format: "%.0f", metric.writeIOPS)).monospacedDigit()
                            Text(String(format: "%.0f", metric.readIOPS)).monospacedDigit()
                            if hasLatency {
                                Text(latencyText(metric.writeP95ms)).monospacedDigit()
                                Text(latencyText(metric.readP95ms)).monospacedDigit()
                            }
                        }
                    }
                }
                if hasLatency {
                    Text("P95 — время, за которое завершились 95% операций с блоками. Финальная синхронизация файла учитывается в скорости записи и исключена из P95.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Сначала выполните тест").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(24)
        .frame(width: 890, height: 410)
    }

    private func throughput(_ value: Double, bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SpeedDisplay.make(value).value).monospacedDigit()
            if let bytes {
                Text("\(bytes.formatted()) байт")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func latencyText(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value < 0.001 ? "<0.001 мс" : String(format: "%.3f мс", value)
    }
}
