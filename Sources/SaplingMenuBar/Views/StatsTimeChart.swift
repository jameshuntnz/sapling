import Charts
import SaplingCore
import SwiftUI

/// One figure charted over time.
struct TimeSeries: Sendable {
    let name: String
    let color: Color
    /// The height of the bar.
    let value: @Sendable (StatsBucket) -> Double
    /// The figure as text, for one step or for all of them added together.
    let text: @Sendable (StatsBucket) -> String

    /// Grey sits between green and red so the two never touch, which is what
    /// keeps them apart for a colour-blind reader.
    static let outcomes = [
        TimeSeries(name: "Passed", color: .green, count: { $0.completed }),
        TimeSeries(name: "Cancelled", color: .gray, count: { $0.cancelled }),
        TimeSeries(name: "Failed", color: .red, count: { $0.failed }),
    ]

    static let slotTime = [
        TimeSeries(name: "macOS", color: .blue, seconds: { $0.macOSSeconds }),
        TimeSeries(name: "Linux", color: .orange, seconds: { $0.linuxSeconds }),
    ]

    static let averageRun = [TimeSeries(name: "Average", color: .accentColor, seconds: { $0.run.mean })]
    static let averageWait = [TimeSeries(name: "Average", color: .accentColor, seconds: { $0.wait.mean })]

    private init(name: String, color: Color, count: @escaping @Sendable (JobTally) -> Int) {
        self.name = name
        self.color = color
        value = { Double(count($0.tally)) }
        text = { "\(count($0.tally))" }
    }

    private init(name: String, color: Color, seconds: @escaping @Sendable (StatsBucket) -> TimeInterval?) {
        self.name = name
        self.color = color
        value = { seconds($0) ?? 0 }
        text = { StatsFormat.duration(seconds($0)) }
    }
}

/// Stacked bars over time, with a legend that reads out the bar under the pointer.
struct StatsTimeChart: View {
    /// What the bars measure, which decides the axis labels.
    enum Measure {
        case count
        case time
    }

    let stats: StatsResponse
    let series: [TimeSeries]
    let measure: Measure

    @State private var hovered: Date?

    var body: some View {
        let unit = stats.chartUnit
        let steps = stats.series(by: unit)
        let scale = axisScale(for: steps)
        VStack(alignment: .leading, spacing: 6) {
            chart(steps, unit: unit, scale: scale).frame(height: 100)
            legend(steps, unit: unit)
        }
    }

    private func chart(
        _ steps: [StatsBucket], unit: Calendar.Component, scale: (divisor: Double, suffix: String)
    ) -> some View {
        Chart {
            ForEach(steps, id: \.start) { step in
                ForEach(series, id: \.name) { series in
                    BarMark(
                        x: .value("Time", step.start, unit: unit),
                        y: .value(series.name, series.value(step) / scale.divisor),
                        width: .ratio(steps.count > 7 ? 0.7 : 0.45)
                    )
                    .foregroundStyle(series.color)
                    .opacity(hovered == nil || hovered == step.start ? 1 : 0.4)
                    .accessibilityLabel("\(title(of: step, unit: unit)), \(series.name)")
                    .accessibilityValue(series.text(step))
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.2))
                // Small scales would otherwise get labels like 0.5.
                if let mark = value.as(Double.self), mark == mark.rounded() {
                    AxisValueLabel("\(Int(mark))\(scale.suffix)")
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                AxisValueLabel(
                    format: unit == .hour
                        ? .dateTime.hour()
                        : steps.count > 7 ? .dateTime.day().month(.abbreviated) : .dateTime.weekday())
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        hovered = step(under: phase, unit: unit, proxy: proxy, geometry: geometry)
                    }
            }
        }
    }

    private func legend(_ steps: [StatsBucket], unit: Calendar.Component) -> some View {
        let shown = steps.first { $0.start == hovered }
        let figures =
            shown
            ?? steps.reduce(into: StatsBucket(start: stats.since)) { total, step in total.add(step) }
        return HStack(spacing: 10) {
            ForEach(series, id: \.name) { series in
                HStack(spacing: 4) {
                    if self.series.count > 1 {
                        RoundedRectangle(cornerRadius: 2).fill(series.color).frame(width: 8, height: 8)
                    }
                    Text("\(series.name) \(series.text(figures))")
                }
            }
            Spacer(minLength: 4)
            if let shown { Text(title(of: shown, unit: unit)) }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    /// Hours, minutes or seconds, whichever keeps the axis to small numbers.
    private func axisScale(for steps: [StatsBucket]) -> (divisor: Double, suffix: String) {
        guard measure == .time else { return (1, "") }
        let tallest = steps.map { step in series.reduce(0) { $0 + $1.value(step) } }.max() ?? 0
        if tallest >= 7200 { return (3600, "h") }
        return tallest >= 120 ? (60, "m") : (1, "s")
    }

    private func title(of step: StatsBucket, unit: Calendar.Component) -> String {
        unit == .hour
            ? step.start.formatted(.dateTime.weekday().hour().minute())
            : step.start.formatted(.dateTime.weekday().day().month())
    }

    private func step(
        under phase: HoverPhase, unit: Calendar.Component, proxy: ChartProxy, geometry: GeometryProxy
    ) -> Date? {
        guard case .active(let point) = phase, let frame = proxy.plotFrame else { return nil }
        let x = point.x - geometry[frame].origin.x
        guard let date = proxy.value(atX: x, as: Date.self) else { return nil }
        return Calendar.current.dateInterval(of: unit, for: date)?.start
    }
}

extension StatsResponse {
    /// The chart's step, taken from the window loaded rather than the one
    /// picked, so the old figures stay right while new ones load.
    var chartUnit: Calendar.Component {
        until.timeIntervalSince(since) > 86400 ? .day : .hour
    }
}

/// When jobs finish, by weekday and hour.
struct BusyHours: View {
    let grid: [[Int]]

    var body: some View {
        let busiest = max(1, grid.joined().max() ?? 1)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(grid.enumerated()), id: \.offset) { day, counts in
                HStack(spacing: 2) {
                    Text(dayName(day)).frame(width: 26, alignment: .leading)
                    ForEach(Array(counts.enumerated()), id: \.offset) { hour, count in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(
                                count == 0
                                    ? Color.secondary.opacity(0.1)
                                    : Color.accentColor.opacity(0.25 + 0.75 * Double(count) / Double(busiest))
                            )
                            .frame(height: 11)
                            .help("\(dayName(day)) \(hourName(hour)): \(count) finished")
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(dayName(day)): \(counts.reduce(0, +)) finished")
            }
            HStack(spacing: 2) {
                Text("").frame(width: 26)
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(hourName(hour)).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func dayName(_ row: Int) -> String {
        let calendar = Calendar.current
        return calendar.shortWeekdaySymbols[(row + calendar.firstWeekday - 1) % 7]
    }

    private func hourName(_ hour: Int) -> String {
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date())
        return date?.formatted(.dateTime.hour()) ?? "\(hour)"
    }
}
