import SaplingCore
import SwiftUI

/// The parts of the stats page.
enum StatsTab: String, CaseIterable {
    case summary = "Summary"
    case speed = "Speed"
    case load = "Load"
    case jobs = "Jobs"
}

/// How finished jobs went: how many, how reliably, how fast, and what used
/// the node's time.
struct StatsView: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool

    @AppStorage("sapling.statsRange") private var range = StatsRange.week
    @AppStorage("sapling.statsTab") private var tab = StatsTab.summary
    @State private var stats: StatsResponse?
    @State private var loadError: String?

    private static let refreshInterval: Duration = .seconds(30)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            tabs
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                    if let loadError {
                        Label(loadError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let stats {
                        if stats.overall.tally.total == 0 {
                            Text("No jobs finished in this time.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            content(stats)
                        }
                    } else if loadError == nil {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, Metrics.horizontalPadding)
                .padding(.vertical, 12)
            }
        }
        .task(id: range) {
            while !Task.isCancelled {
                await load(range)
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Button {
                isPresented = false
            } label: {
                Image(systemName: "chevron.left").font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Back")
            Text("Stats").font(.headline)
            Spacer()
            Picker("Time range", selection: $range) {
                Text("24 hours").tag(StatsRange.day)
                Text("7 days").tag(StatsRange.week)
                Text("30 days").tag(StatsRange.month)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, Metrics.horizontalPadding)
        .padding(.vertical, 10)
    }

    private var tabs: some View {
        Picker("Section", selection: $tab) {
            ForEach(StatsTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, Metrics.horizontalPadding)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func content(_ stats: StatsResponse) -> some View {
        switch tab {
        case .summary:
            StatsSummaryTab(stats: stats, forkRunsRefused: model.status?.forkRunsRefused ?? 0)
        case .speed: StatsSpeedTab(stats: stats)
        case .load: StatsLoadTab(stats: stats)
        case .jobs:
            if stats.repos.count > 1 { RankedGroups(title: "Repositories", groups: stats.repos) }
            RankedGroups(title: "Jobs", groups: stats.jobs)
        }
    }

    private func load(_ range: StatsRange) async {
        do {
            let loaded = try await model.client.stats(since: range.start())
            guard !Task.isCancelled else { return }
            stats = loaded
            loadError = nil
        } catch {
            // Switching range cancels the request in flight, which is not a fault.
            guard !Task.isCancelled else { return }
            stats = nil
            loadError =
                (error as? ClientError)?.statusCode == 404
                ? "This node is running a version without stats. Update it to see them."
                : "Couldn't load stats: \(error.localizedDescription)"
        }
    }
}
