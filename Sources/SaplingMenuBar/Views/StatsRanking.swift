import SaplingCore
import SwiftUI

/// Repositories or workflow jobs, ordered by whichever question is being asked.
struct RankedGroups: View {
    let title: String
    let groups: [StatsGroup]

    @State private var order = Order.time
    @State private var showsAll = false

    private static let collapsedCount = 10

    private enum Order: String, CaseIterable {
        case time = "Most time used"
        case failures = "Most failures"
        case slowest = "Slowest"
        case runs = "Most runs"
        case failureRate = "Highest failure rate"
        case wait = "Longest wait"

        func value(of group: StatsGroup) -> Double {
            switch self {
            case .time: group.busySeconds
            case .failures: Double(group.tally.failed)
            case .slowest: group.run?.median ?? 0
            case .runs: Double(group.tally.total)
            case .failureRate: group.tally.successRate.map { 1 - $0 } ?? 0
            case .wait: group.wait?.median ?? 0
            }
        }

        func label(for group: StatsGroup) -> String {
            switch self {
            case .time: StatsFormat.duration(group.busySeconds)
            case .failures: "\(group.tally.failed) failed"
            case .slowest: StatsFormat.duration(group.run?.median)
            case .runs: StatsFormat.runs(group.tally.total)
            case .failureRate:
                group.tally.successRate.map { "\(StatsFormat.share(1 - $0)) failed" } ?? "—"
            case .wait: StatsFormat.duration(group.wait?.median)
            }
        }
    }

    var body: some View {
        let ordered = groups.sorted { order.value(of: $0) > order.value(of: $1) }
        let largest = ordered.first.map(order.value) ?? 0
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionHeader(title: title)
                Picker("Order", selection: $order) {
                    ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .controlSize(.mini)
                .fixedSize()
            }
            ForEach(showsAll ? ordered : Array(ordered.prefix(Self.collapsedCount)), id: \.self) { group in
                row(group, fraction: largest > 0 ? order.value(of: group) / largest : 0)
            }
            if groups.count > Self.collapsedCount {
                Button(showsAll ? "Show fewer" : "Show all \(groups.count)") { showsAll.toggle() }
                    .buttonStyle(.link)
                    .font(.caption2)
            }
        }
    }

    private func row(_ group: StatsGroup, fraction: Double) -> some View {
        BarRow(
            title: group.name ?? group.repo ?? "", value: order.label(for: group), fraction: fraction,
            detail: detail(of: group)
        )
        .help(help(for: group))
    }

    private func detail(of group: StatsGroup) -> String {
        var parts: [String] = []
        if group.name != nil, let repo = group.repo { parts.append(repo) }
        parts.append(StatsFormat.runs(group.tally.total))
        parts.append("\(StatsFormat.rate(group.tally.successRate)) passed")
        parts.append("typically \(StatsFormat.duration(group.run?.median))")
        return parts.joined(separator: " · ")
    }

    private func help(for group: StatsGroup) -> String {
        """
        \(group.tally.completed) passed, \(group.tally.failed) failed, \(group.tally.cancelled) cancelled
        Run: \(StatsFormat.duration(group.run?.median)), 90% within \(StatsFormat.duration(group.run?.p90))
        Wait: \(StatsFormat.duration(group.wait?.median)), 90% within \(StatsFormat.duration(group.wait?.p90))
        """
    }
}
