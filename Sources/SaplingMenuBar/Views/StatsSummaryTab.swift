import SaplingCore
import SwiftUI

/// How much ran and how it went.
struct StatsSummaryTab: View {
    let stats: StatsResponse
    let forkRunsRefused: Int

    private var tally: JobTally { stats.overall.tally }
    private var previous: StatsGroup? { stats.previous }

    var body: some View {
        tiles
        StatsSection(title: stats.chartUnit == .hour ? "Jobs by hour" : "Jobs by day") {
            StatsTimeChart(stats: stats, series: TimeSeries.outcomes, measure: .count)
        }
        if !stats.failingNow.isEmpty {
            StatsSection(title: "Failing now", trailing: "\(stats.failingNow.count)") {
                ForEach(stats.failingNow.prefix(6), id: \.self) { group in
                    failing(group)
                }
            }
        }
        if !stats.failures.isEmpty {
            StatsSection(title: "Why jobs failed", trailing: "\(tally.failed)") {
                FailureCauses(failures: stats.failures)
            }
            StatsSection(title: "Reasons recorded") {
                ForEach(stats.reasons, id: \.self) { reason in
                    HStack(alignment: .firstTextBaseline) {
                        Text(Format.oneLine(reason.reason)).lineLimit(2)
                        Spacer(minLength: 8)
                        Text("\(reason.count) · \(reason.lastAt.relativeDescription)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    .font(.caption)
                    .help(reason.reason)
                }
            }
        }
        if stats.chartUnit == .day {
            StatsSection(title: "When jobs finish") { BusyHours(grid: stats.weekdayHours()) }
        }
    }

    private var tiles: some View {
        TileGrid {
            GridRow {
                StatTile(
                    label: "Success rate", value: StatsFormat.rate(tally.successRate),
                    detail: "\(tally.failed) failed",
                    change: StatsFormat.points(tally.successRate, from: previous?.tally.successRate),
                    help: "Jobs that passed, out of those that passed or failed. Cancelled jobs don't count.")
                StatTile(
                    label: "Finished", value: tally.total.formatted(), detail: "\(tally.cancelled) cancelled",
                    change: StatsFormat.change(
                        Double(tally.total), from: previous.map { Double($0.tally.total) }),
                    help: "Every job that ended, however it ended.")
                StatTile(
                    label: "Passes in a row", value: "\(stats.passingStreak)",
                    detail: stats.passingStreak == 0 ? "the latest job failed" : "since the last failure",
                    help: "Jobs passed since the last failure in this time, leaving out cancelled ones.")
            }
            GridRow {
                StatTile(
                    label: "Workflow runs", value: stats.workflowRuns.formatted(),
                    detail:
                        "in \(stats.repos.count) \(stats.repos.count == 1 ? "repository" : "repositories")",
                    help: "Separate workflow runs these jobs came from.")
                StatTile(
                    label: "Started again", value: stats.restartedJobs.formatted(), detail: "by this node",
                    help: "Jobs this node started more than once: after a fault, or when GitHub gave "
                        + "the runner a different job.")
                StatTile(
                    label: "Forks refused", value: forkRunsRefused.formatted(), detail: "since last restart",
                    help:
                        "Workflow runs refused since the daemon started because their code came from a fork.")
            }
        }
    }

    private func failing(_ group: StatsGroup) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: Palette.symbol(for: .failed)).foregroundStyle(Palette.color(for: .failed))
            VStack(alignment: .leading, spacing: 1) {
                Text(group.name ?? "").lineLimit(1).truncationMode(.middle)
                Text(group.repo ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                let streak = group.failingStreak ?? 0
                Text(streak == 1 ? "last run" : "last \(streak) runs")
                Text(group.lastFinishedAt?.relativeDescription ?? "").font(.caption2)
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

/// Failures by who has to act on them.
private struct FailureCauses: View {
    let failures: [FailureCount]

    var body: some View {
        let largest = failures.map(\.count).max() ?? 1
        ForEach(failures, id: \.cause) { failure in
            BarRow(
                title: title(of: failure.cause), value: "\(failure.count)",
                fraction: Double(failure.count) / Double(largest)
            )
            .help(help(for: failure.cause))
        }
    }

    private func title(of cause: FailureCause) -> String {
        switch cause {
        case .workflow: "Failed in the workflow"
        case .memory: "Out of memory"
        case .refused: "Refused by the node"
        case .node: "Problem on the node"
        }
    }

    private func help(for cause: FailureCause) -> String {
        switch cause {
        case .workflow: "The job ran and GitHub recorded a failure."
        case .memory: "Something in the job was killed for memory. Raise its mem: label."
        case .refused: "The job asked for memory this node can't give it."
        case .node: "The job didn't get to finish: a VM that didn't boot, a daemon restart, a lost runner."
        }
    }
}
