import Foundation

extension SaplingClient {
    /// Fetches how finished jobs went over a window.
    ///
    /// - Parameter since: Start of the window. The daemon keeps jobs for 30 days.
    /// - Returns: The summary.
    /// - Throws: `ClientError` if the daemon is unreachable or predates stats.
    public func stats(since: Date) async throws -> StatsResponse {
        try await send(
            "GET", "api/v1/stats?since=\(Int(since.timeIntervalSince1970))", as: StatsResponse.self)
    }
}
