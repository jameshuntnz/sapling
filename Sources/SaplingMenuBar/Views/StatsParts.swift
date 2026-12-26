import SaplingCore
import SwiftUI

/// Value formatting for the stats page.
enum StatsFormat {
    /// A percentage that only reads 100% when it is.
    static func rate(_ rate: Double?) -> String {
        guard let rate else { return "—" }
        return "\(Int((rate * 100).rounded(.down)))%"
    }

    /// A small share, kept visible rather than rounded away to 0%.
    static func share(_ share: Double) -> String {
        share > 0 && share < 0.01 ? "<1%" : "\(Int((share * 100).rounded()))%"
    }

    static func runs(_ count: Int) -> String { count == 1 ? "1 run" : "\(count) runs" }

    static func duration(_ seconds: TimeInterval?) -> String {
        seconds?.durationDescription ?? "—"
    }

    static func within(_ summary: DurationSummary?) -> String {
        "90% within \(duration(summary?.p90))"
    }

    /// How a figure moved since the window before, or `nil` when there is
    /// nothing to compare or nothing worth saying.
    static func change(_ now: Double?, from before: Double?) -> String? {
        guard let now, let before, before > 0 else { return nil }
        let percent = Int(((now / before - 1) * 100).rounded())
        return percent == 0 ? nil : "\(percent > 0 ? "▲" : "▼")\(abs(percent))%"
    }

    /// The same for a rate, in percentage points.
    static func points(_ now: Double?, from before: Double?) -> String? {
        guard let now, let before else { return nil }
        let points = Int(((now - before) * 100).rounded())
        return points == 0 ? nil : "\(points > 0 ? "▲" : "▼")\(abs(points)) pts"
    }
}

/// One figure with its name and a line of context.
struct StatTile: View {
    let label: String
    let value: String
    let detail: String
    var change: String?
    let help: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(.title3, design: .rounded).weight(.semibold))
                if let change { Text(change).font(.caption2).foregroundStyle(.secondary) }
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .help(change == nil ? help : help + " The arrow compares it with the same length of time before.")
        .accessibilityElement(children: .combine)
    }
}

/// Tiles in rows of three.
struct TileGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) { content }
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A headed block of the stats page.
struct StatsSection<Content: View>: View {
    let title: String
    var trailing: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: title, trailing: trailing)
            content
        }
    }
}

/// A name and value over a bar comparing it with the largest in its list.
struct BarRow: View {
    let title: String
    let value: String
    let fraction: Double
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text(value).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
            GeometryReader { geometry in
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: fraction > 0 ? max(2, geometry.size.width * min(1, fraction)) : 0)
            }
            .frame(height: 4)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
            if let detail {
                Text(detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
