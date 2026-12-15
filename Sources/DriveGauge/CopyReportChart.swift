import SwiftUI

struct CopyReportChart: View {
    let timeline: CopyReportTimeline
    @State private var hovered: Int?

    var body: some View {
        if timeline.values.isEmpty || timeline.seconds <= 0 {
            Text("Нет интервалов для построения графика")
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(CopyReportDetails.number(timeline.peak)) MB/s")
                    Spacer()
                    Text("Интервал до \(CopyReportDetails.duration(timeline.step))")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                GeometryReader { proxy in
                    Canvas { context, size in
                        let peak = max(timeline.peak, 0.000_001)
                        var grid = Path()
                        for tick in 0...4 {
                            let y = size.height * CGFloat(tick) / 4
                            grid.move(to: CGPoint(x: 0, y: y))
                            grid.addLine(to: CGPoint(x: size.width, y: y))
                        }
                        context.stroke(grid, with: .color(.secondary.opacity(0.25)),
                                       style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                        var line = Path()
                        for index in timeline.values.indices {
                            let x = size.width * timeline.end(index) / timeline.seconds
                            let y = size.height * (1 - timeline.values[index] / peak)
                            if index == 0 { line.move(to: CGPoint(x: 0, y: y)) }
                            line.addLine(to: CGPoint(x: x, y: y))
                        }
                        var area = line
                        area.addLine(to: CGPoint(x: size.width, y: size.height))
                        area.addLine(to: CGPoint(x: 0, y: size.height))
                        area.closeSubpath()
                        context.fill(area, with: .linearGradient(
                            Gradient(colors: [.cyan.opacity(0.28), .cyan.opacity(0.015)]),
                            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                        context.stroke(line, with: .color(.cyan), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                        if let index = hovered, timeline.values.indices.contains(index) {
                            let x = size.width * timeline.end(index) / timeline.seconds
                            let y = size.height * (1 - timeline.values[index] / peak)
                            var marker = Path()
                            marker.move(to: CGPoint(x: x, y: 0))
                            marker.addLine(to: CGPoint(x: x, y: size.height))
                            context.stroke(marker, with: .color(.secondary), lineWidth: 1)
                            context.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)),
                                         with: .color(.white))
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hovered = timeline.index(at: point.x / max(1, proxy.size.width))
                        case .ended:
                            hovered = nil
                        }
                    }
                }
                .frame(height: 126)
                HStack {
                    Text("0 с")
                    Spacer()
                    Text(CopyReportDetails.duration(timeline.seconds / 2))
                    Spacer()
                    Text(CopyReportDetails.duration(timeline.seconds))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if let index = hovered, timeline.values.indices.contains(index) {
                        Text("\(CopyReportDetails.duration(timeline.end(index))) · \(CopyReportDetails.speed(timeline.values[index]))")
                            .monospacedDigit()
                            .foregroundStyle(.cyan)
                        let file = timeline.file(index)
                        Text(file.isEmpty ? "Файл не указан" : file)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file)
                    } else {
                        Label("Наведите указатель на график, чтобы увидеть время, скорость и имя файла", systemImage: "cursorarrow")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 20)
                .font(.callout)
            }
        }
    }
}
