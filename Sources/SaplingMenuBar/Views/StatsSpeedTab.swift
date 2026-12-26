import SaplingCore
import SwiftUI

/// How long jobs take, and how long they wait.
struct StatsSpeedTab: View {
    @Environment(AppModel.self) private var model
    let stats: StatsResponse

    private var overall: StatsGroup { stats.overall }

    var body: some View {
        TileGrid {
            GridRow {
                StatTile(
                    label: "Typical run", value: StatsFormat.duration(overall.run?.median),
                    detail: StatsFormat.within(overall.run),
                    change: StatsFormat.change(overall.run?.median, from: stats.previous?.run?.median),
                    help: "Median time from claiming a job to its end, for jobs that passed or failed.")
                StatTile(
                    label: "Typical wait", value: StatsFormat.duration(overall.wait?.median),
                    detail: StatsFormat.within(overall.wait),
                    change: StatsFormat.change(overall.wait?.median, from: stats.previous?.wait?.median),
                    help: "Median time from the node first seeing a job queued to claiming it.")
            }
            GridRow {
                record("Longest run", stats.longestRun)
                record("Longest wait", stats.longestWait)
            }
        }
        StatsSection(title: "Platforms") { PlatformTable(platforms: stats.platforms) }
        StatsSection(title: "Average run") {
            StatsTimeChart(stats: stats, series: TimeSeries.averageRun, measure: .time)
        }
        StatsSection(title: "Average wait") {
            StatsTimeChart(stats: stats, series: TimeSeries.averageWait, measure: .time)
        }
        StatsSection(title: "How long jobs ran") {
            let most = max(1, stats.runLengths.map(\.count).max() ?? 1)
            ForEach(Array(stats.runLengths.enumerated()), id: \.offset) { index, length in
                BarRow(
                    title: title(ofLength: index), value: "\(length.count)",
                    fraction: Double(length.count) / Double(most))
            }
        }
        if !stats.speedChanges.isEmpty {
            StatsSection(title: "Faster and slower than before") {
                ForEach(stats.speedChanges.prefix(8), id: \.group) { group, change in
                    speedChange(group, change)
                }
            }
        }
    }

    @ViewBuilder
    private func record(_ label: String, _ record: StatsRecord?) -> some View {
        if let record {
            Button {
                model.select(jobID: record.jobID)
            } label: {
                StatTile(
                    label: label, value: StatsFormat.duration(record.seconds), detail: record.name,
                    help: "\(record.name). Click to open the job.")
            }
            .buttonStyle(.plain)
        } else {
            StatTile(label: label, value: "—", detail: "no jobs", help: "Nothing to show.")
        }
    }

    private func title(ofLength index: Int) -> String {
        let floor = index == 0 ? nil : stats.runLengths[index - 1].under
        let limit = stats.runLengths[index].under
        func minutes(_ seconds: TimeInterval) -> String { "\(Int(seconds / 60))" }
        switch (floor, limit) {
        case (let floor?, let limit?): return "\(minutes(floor))–\(minutes(limit)) min"
        case (nil, let limit?): return "Under \(minutes(limit)) min"
        case (let floor?, nil): return "\(minutes(floor)) min or more"
        case (nil, nil): return "Any length"
        }
    }

    private func speedChange(_ group: StatsGroup, _ change: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: change > 0 ? "tortoise.fill" : "hare.fill")
                .foregroundStyle(change > 0 ? .orange : .green)
                .frame(width: 18)
            Text(group.name ?? "").lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(
                "\(StatsFormat.duration(group.previousMedianRun)) → \(StatsFormat.duration(group.run?.median))"
            )
            .foregroundStyle(.secondary)
            Text("\(StatsFormat.share(abs(change))) \(change > 0 ? "slower" : "faster")")
                .frame(width: 74, alignment: .trailing)
        }
        .font(.caption.monospacedDigit())
        .help("\(group.repo ?? ""): typical run compared with the same length of time before.")
    }
}

/// macOS and Linux side by side.
private struct PlatformTable: View {
    let platforms: [StatsGroup]

    var body: some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 5) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                Text("Jobs")
                Text("Success")
                Text("Run")
                Text("Wait")
                Text("Start-up")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            ForEach(platforms, id: \.self) { group in
                GridRow {
                    Text(group.platform == .macos ? "macOS" : "Linux")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(group.tally.total)")
                    Text(StatsFormat.rate(group.tally.successRate))
                    Text(StatsFormat.duration(group.run?.median))
                    Text(StatsFormat.duration(group.wait?.median))
                    Text(StatsFormat.duration(group.startup?.median))
                }
                .font(.caption.monospacedDigit())
            }
        }
        .help("Times are medians. Start-up is from claiming a job to its runner or container starting.")
    }
}
