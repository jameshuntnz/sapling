import Foundation
import Testing

@testable import SaplingCore

extension APITests {
    @Test("serves stats for the window asked for, seven days by default")
    func stats() async throws {
        try await withServer { store, client in
            for (id, daysAgo) in [("1", 1.0), ("2", 3), ("3", 20)] {
                var job = makeJob(id, status: .completed)
                let finished = Date().addingTimeInterval(-daysAgo * 86400)
                job.startedAt = finished.addingTimeInterval(-60)
                job.completedAt = finished
                try await store.saveJob(job)
            }

            let recent = try await client.stats(since: Date().addingTimeInterval(-2 * 86400))
            #expect(recent.overall.tally.total == 1)
            #expect(recent.overall.run?.median == 60)
            #expect(try await client.stats(since: StatsRange.month.start()).overall.tally.total == 3)

            // Job 2 falls in the two days before; 20 days back leaves no room to compare.
            #expect(recent.previous?.tally.total == 1)
            #expect(try await client.stats(since: StatsRange.month.start()).previous == nil)

            let url = try #require(URL(string: client.baseURL.absoluteString + "/api/v1/stats"))
            let (data, _) = try await URLSession.shared.data(from: url)
            let defaulted = try SaplingJSON.decoder.decode(StatsResponse.self, from: data)
            #expect(defaulted.overall.tally.total == 2)
        }
    }
}
