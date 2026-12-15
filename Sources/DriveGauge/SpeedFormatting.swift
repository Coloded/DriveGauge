import Foundation

struct SpeedDisplay {
    let value: String
    let unit: String

    static func make(_ megabytesPerSecond: Double?) -> SpeedDisplay {
        guard let speed = megabytesPerSecond, speed.isFinite, speed >= 0 else {
            return .init(value: "—", unit: "MB/s")
        }
        let value: String
        switch speed {
        case 0, 1...: value = String(format: "%.1f", speed)
        case 0.1...: value = String(format: "%.2f", speed)
        case 0.001...: value = String(format: "%.3f", speed)
        default: value = "<0.001"
        }
        return .init(value: value, unit: "MB/s")
    }
}

struct SpeedScale {
    // Eight equal intervals. Every tick remains distinct even on a very slow link.
    static let maximums: [Double] = [
        0.008, 0.016, 0.04, 0.08, 0.16, 0.4, 0.8, 1.6, 4, 8, 16, 40,
        80, 160, 400, 800, 1_600, 4_000, 8_000, 16_000, 40_000, 80_000
    ]
    let maximum: Double

    init(speed: Double) {
        maximum = speed > 0 ? Self.maximums.first(where: { speed <= $0 * 0.88 }) ?? 80_000 : 80
    }

    func tick(_ index: Int) -> String {
        let value = maximum * Double(index) / 8
        return value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)).locale(Locale(identifier: "en_US_POSIX")))
    }
}

struct VideoThroughput {
    let megabitsPerSecond: Double

    init(megabytesPerSecond: Double) {
        // Keep 20% of sequential bandwidth in reserve for other I/O and bitrate peaks.
        megabitsPerSecond = (max(0, megabytesPerSecond) * 8 * 0.8).rounded(.down)
    }

    var title: String {
        megabitsPerSecond < 1 ? "<1 Мбит/с" : "≈\(megabitsPerSecond.formatted()) Мбит/с"
    }

    // Illustrative files at specified bitrates, not a requirement for each resolution.
    var example: String? {
        switch megabitsPerSecond {
        case 400...: return "8K при 400 Мбит/с"
        case 100...: return "4K при 100 Мбит/с"
        case 20...: return "Full HD при 20 Мбит/с"
        case 5...: return "HD при 5 Мбит/с"
        default: return nil
        }
    }
}
