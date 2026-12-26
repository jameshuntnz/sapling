import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore
@testable import SaplingDB

@Suite("Disk admission")
struct DiskAdmissionTests {
    static let gigabyte: Int64 = 1_073_741_824

    /// The status of a queued job after one dispatch pass.
    func statusAfterDispatch(freeGB: Int64?, minimumGB: Int = 15) async throws -> JobStatus? {
        var config = SaplingConfig()
        config.github.repos = ["acme/widgets"]
        // Admitted jobs go on to run: keep them off pf and the real GitHub.
        config.network.blockPrivateRanges = false
        config.github.auth = .pat
        config.github.token = "ghp_x"
        config.github.apiBaseURL = "http://127.0.0.1:1"
        config.node.minFreeDiskGB = minimumGB
        config.node.memoryBudgetOverrideGB = 16
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        try await store.saveJob(
            Job(id: "1", repo: "acme/widgets", platform: .linux, labels: [], status: .queued))
        let free = freeGB.map { $0 * Self.gigabyte }
        let agent = NodeAgent(
            config: config, store: store, macProvider: nil, linuxProvider: nil, freeDiskBytes: { free })
        try await agent.dispatchQueuedJobs()
        let status = try await store.job(id: "1")?.status
        await agent.stop()
        return status
    }

    @Test("a job stays queued while disk is low")
    func holds() async throws {
        #expect(try await statusAfterDispatch(freeGB: 4) == .queued)
    }

    @Test("a job starts with enough disk, an unreadable disk, or the check off")
    func admits() async throws {
        #expect(try await statusAfterDispatch(freeGB: 15) != .queued)
        #expect(try await statusAfterDispatch(freeGB: nil) != .queued)
        #expect(try await statusAfterDispatch(freeGB: 4, minimumGB: 0) != .queued)
    }

    @Test("a held queue says it is waiting for disk")
    func explains() {
        let reason = QueueReason.lowDisk(freeBytes: 4 * Self.gigabyte, minimumGB: 15)
        let reasons = QueueExplainer.explain(
            queued: [Job(id: "1", repo: "acme/widgets", platform: .linux, labels: [], status: .queued)],
            inUse: [:], capacity: [.linux: 4], nodeCapacity: 4, committedMB: 0, budgetMB: 8192,
            lowDisk: reason, sizeOf: { _ in 1024 })
        #expect(reasons["1"] == reason)
        #expect(reason.summary.contains("4GB free"))
    }
}
