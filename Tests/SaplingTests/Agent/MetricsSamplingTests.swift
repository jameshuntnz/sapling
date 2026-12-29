import Testing

@testable import SaplingAgent

/// The swap difference decides whether the menu bar warns, so these cover the
/// readings that must stay silent as well as the one that must not.
@Suite("Metrics sampling")
struct MetricsSamplingTests {
    static let gb: UInt64 = 1_073_741_824

    @Test("reports the bytes swapped since the previous sample")
    func differencesTheCounter() {
        let activity = MetricsCollector.swapActivity(total: 6 * Self.gb, previous: 5 * Self.gb)
        #expect(activity == Int64(Self.gb))
    }

    @Test("counts the first swapping since boot")
    func firstSwapSinceBoot() {
        #expect(MetricsCollector.swapActivity(total: Self.gb, previous: 0) == Int64(Self.gb))
    }

    @Test("stays silent with no previous sample")
    func firstSampleIsQuiet() {
        #expect(MetricsCollector.swapActivity(total: 6 * Self.gb, previous: nil) == 0)
    }

    @Test("stays silent while the counter holds still or goes backwards")
    func unmovedCounterIsQuiet() {
        #expect(MetricsCollector.swapActivity(total: 6 * Self.gb, previous: 6 * Self.gb) == 0)
        #expect(MetricsCollector.swapActivity(total: 5 * Self.gb, previous: 6 * Self.gb) == 0)
    }

    @Test("stays silent when a reading failed")
    func failedReadIsQuiet() {
        #expect(MetricsCollector.swapActivity(total: nil, previous: 5 * Self.gb) == 0)
    }
}
