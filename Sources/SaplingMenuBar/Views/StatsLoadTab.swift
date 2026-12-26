import SaplingCore
import SwiftUI

/// How hard the node worked, and on what.
struct StatsLoadTab: View {
    @Environment(AppModel.self) private var model
    let stats: StatsResponse

    private var overall: StatsGroup { stats.overall }
    private var window: TimeInterval { max(1, stats.until.timeIntervalSince(stats.since)) }
    /// Slot time within the window, running jobs included.
    private var slotSeconds: TimeInterval {
        stats.hours.reduce(0) { $0 + $1.macOSSeconds + $1.linuxSeconds }
    }

    var body: some View {
        tiles
        StatsSection(title: stats.chartUnit == .hour ? "Slot time by hour" : "Slot time by day") {
            StatsTimeChart(stats: stats, series: TimeSeries.slotTime, measure: .time)
        }
        StatsSection(title: "Jobs at once") {
            ForEach(Array(stats.secondsAtOnce.enumerated()), id: \.offset) { running, seconds in
                BarRow(
                    title: running == 0 ? "Idle" : "\(running) running",
                    value: "\(StatsFormat.duration(seconds)) · \(StatsFormat.share(seconds / window))",
                    fraction: seconds / window)
            }
        }
        if !stats.memorySizes.isEmpty {
            StatsSection(title: "Memory reserved per job") {
                let most = max(1, stats.memorySizes.map(\.tally.total).max() ?? 1)
                ForEach(stats.memorySizes, id: \.self) { group in
                    BarRow(
                        title: MemorySize.describe(group.memoryMB ?? 0),
                        value: StatsFormat.runs(group.tally.total),
                        fraction: Double(group.tally.total) / Double(most),
                        detail: memoryDetail(of: group))
                }
            }
        }
        if !stats.images.isEmpty {
            StatsSection(title: "Linux images") {
                let most = max(1, stats.images.map(\.tally.total).max() ?? 1)
                ForEach(stats.images.prefix(8), id: \.self) { group in
                    BarRow(
                        title: group.name ?? "", value: StatsFormat.runs(group.tally.total),
                        fraction: Double(group.tally.total) / Double(most)
                    )
                    .help(group.name ?? "")
                }
            }
        }
        if let metrics = model.metricsHistory.last { hardware(metrics) }
    }

    private var tiles: some View {
        TileGrid {
            GridRow {
                StatTile(
                    label: "Time used", value: StatsFormat.duration(overall.busySeconds),
                    detail: "by finished jobs",
                    change: StatsFormat.change(overall.busySeconds, from: stats.previous?.busySeconds),
                    help: "Time finished jobs held a slot, added together.")
                StatTile(
                    label: "Busy", value: StatsFormat.share(stats.activeShare), detail: "of the time",
                    help: "Share of this time with at least one job running.")
                StatTile(
                    label: "Most at once", value: "\(stats.peakConcurrent)", detail: capacityDetail,
                    help: "The most jobs that ran at the same moment.")
            }
            GridRow {
                StatTile(
                    label: "Spent on failures", value: StatsFormat.duration(overall.failedSeconds),
                    detail:
                        "\(StatsFormat.share(overall.failedSeconds / max(1, overall.busySeconds))) of time used",
                    help: "Slot time that went on jobs that failed.")
                StatTile(
                    label: "Slots used", value: capacityUsed, detail: "of what's possible",
                    help: "Slot time used, out of every slot running for all of this time.")
                StatTile(
                    label: "Highest memory", value: overall.peakMemoryBytes.map(Format.bytes) ?? "—",
                    detail: "by one job",
                    help: "The most memory the node gave one job's VM or container. "
                        + "Being close to what the job reserved is normal.")
            }
        }
    }

    private var capacity: Int { model.status?.nodeCapacity ?? 0 }
    private var capacityDetail: String { capacity > 0 ? "of \(capacity) possible" : "running together" }
    private var capacityUsed: String {
        capacity > 0 ? StatsFormat.share(slotSeconds / (window * Double(capacity))) : "—"
    }

    private func memoryDetail(of group: StatsGroup) -> String {
        var parts = ["\(StatsFormat.rate(group.tally.successRate)) passed"]
        if let peak = group.peakMemoryBytes { parts.append("highest \(Format.bytes(peak))") }
        parts.append("\(StatsFormat.duration(group.busySeconds)) used")
        return parts.joined(separator: " · ")
    }

    /// The hardware history is a short window the node keeps in memory, so it
    /// is labelled with its own length rather than the page's.
    private func hardware(_ latest: NodeMetrics) -> some View {
        let samples = model.metricsHistory
        let covered = samples.first.map { latest.sampledAt.timeIntervalSince($0.sampledAt) } ?? 0
        return StatsSection(title: "Hardware", trailing: "last \(StatsFormat.duration(covered))") {
            Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("Now")
                    Text("Average")
                    Text("Highest")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                hardwareRow("CPU", samples.map(\.cpuUsage), StatsFormat.share)
                hardwareRow("Memory", samples.map(\.memoryUsage), StatsFormat.share)
                hardwareRow("Swap", samples.map { Double($0.swapUsed) }) { Format.bytes(Int64($0)) }
                hardwareRow("Load per core", samples.map(\.loadFactor)) { String(format: "%.2f", $0) }
                hardwareRow("Disk used", samples.map(\.diskUsage), StatsFormat.share)
            }
        }
    }

    private func hardwareRow(
        _ name: String, _ values: [Double], _ format: @escaping (Double) -> String
    ) -> some View {
        GridRow {
            Text(name).frame(maxWidth: .infinity, alignment: .leading)
            Text(values.last.map(format) ?? "—")
            Text(values.isEmpty ? "—" : format(values.reduce(0, +) / Double(values.count)))
            Text(values.max().map(format) ?? "—")
        }
        .font(.caption.monospacedDigit())
    }
}
