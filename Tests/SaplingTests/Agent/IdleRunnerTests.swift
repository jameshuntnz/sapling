import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore
@testable import SaplingDB

/// Runs until the job timeout, having announced only what it is told to.
private struct TimingOutProvider: JobProvider {
    let platform: JobPlatform = .macos
    let lines: [String]
    func preflight() async throws {}
    func reapOrphans() async -> [String] { [] }
    func run(_ request: JobRunRequest, events: any EventSink) async throws -> JobOutcome {
        for line in lines { await events.log(line) }
        throw JobTimedOut(limit: request.jobTimeout)
    }
}

/// A runner GitHub gives no job is not a failure, and must not hold the node.
@Suite("Idle runners", .serialized)
struct IdleRunnerTests {
    private static let longAgo = Date().addingTimeInterval(-NodeAgent.idleRunnerLimit - 60)

    private func waiting(
        id: String = "9002", labels: [String] = ["self-hosted", "macos", "mem:4"]
    ) -> Job {
        Job(
            id: id, repo: "acme/widgets", workflowRunID: "101", platform: .macos, labels: labels,
            status: .queued, name: "other", queuedAt: Date(), memoryMB: 4096)
    }

    /// Starts 9001 on a node with one macOS slot, idle since `since`.
    private func withIdleRunner(
        since: Date = longAgo, runners: MintedRunners = .idle, queued: Job?,
        _ body: (NodeAgent, SaplingStore, HangingProvider) async throws -> Void
    ) async throws {
        var fixtures = cancelledFixtures()
        fixtures.jobByID = [9001: fakeRemoteJob(id: 9001, status: "queued", conclusion: nil)]
        fixtures.mintedRunners = runners
        try await withCancellationAgent(fixtures: fixtures) { agent, store, provider in
            await agent.limitToOneMacOSJob()
            try await agent.pollOnce()
            try await waitUntil { await provider.hasStarted() }
            let announcements = try #require(await agent.runnerAnnouncements["9001"])
            await announcements.observe("Listening for Jobs", at: since)
            if let queued { try await store.saveJob(queued) }
            try await body(agent, store, provider)
        }
    }

    @Test("a long-idle runner makes way, and its job queues behind without losing an attempt")
    func idleRunnerMakesWay() async throws {
        try await withIdleRunner(queued: waiting()) { agent, store, provider in
            try await agent.releaseIdleRunners()
            try await waitUntil { (try? await store.job(id: "9001"))?.status == .queued }
            #expect(await provider.wasTornDown())

            let queue = QueueExplainer.schedulingOrder(try await store.jobs(status: .queued, limit: 10))
            #expect(queue.map(\.id) == ["9002", "9001"])
            #expect(try await store.claimJob(id: "9001") == 1)
        }
    }

    @Test("an idle runner stays when nothing else needs its place")
    func idleRunnerStaysWhenNothingWaits() async throws {
        try await expectKept(queued: nil)
    }

    @Test("an idle runner stays when it could take the waiting job itself")
    func idleRunnerStaysForInterchangeableJob() async throws {
        try await expectKept(queued: waiting(labels: ["macos", "self-hosted"]))
    }

    @Test("a runner that has not waited long is left alone")
    func recentRunnerStays() async throws {
        try await expectKept(since: Date(), queued: waiting())
    }

    @Test(
        "a runner GitHub has just given a job is left alone", arguments: [MintedRunners.busy, .unavailable])
    func busyRunnerStays(runners: MintedRunners) async throws {
        try await expectKept(runners: runners, queued: waiting())
    }

    @Test("an idle runner stays when releasing it would not make enough room")
    func idleRunnerStaysWhenReleaseWouldNotHelp() async throws {
        var huge = waiting()
        huge.memoryMB = 100 * 1024
        try await expectKept(queued: huge)
    }

    private func expectKept(
        since: Date = longAgo, runners: MintedRunners = .idle, queued: Job?
    ) async throws {
        try await withIdleRunner(since: since, runners: runners, queued: queued) { agent, store, provider in
            try await agent.releaseIdleRunners()
            #expect(try await store.job(id: "9001")?.status == .running)
            #expect(await provider.wasTornDown() == false)
        }
    }

    @Test("timing out without ever getting a job is not a failure")
    func idleTimeoutIsRequeued() async throws {
        let store = try await runToTimeout(lines: ["Listening for Jobs"])
        #expect(try await store.job(id: "1")?.status == .queued)
        #expect(try await store.claimJob(id: "1") == 1)
    }

    @Test("timing out while running a job still fails it")
    func workingTimeoutStillFails() async throws {
        let store = try await runToTimeout(lines: ["Listening for Jobs", "Running job: build"])
        #expect(try await store.job(id: "1")?.status == .failed)
        #expect(try await store.claimJob(id: "1") == 2)
    }

    private func runToTimeout(lines: [String]) async throws -> SaplingStore {
        let server = try await FakeGitHubServer.start(fixtures: FakeGitHubFixtures())
        var config = SaplingConfig()
        config.github = server.githubConfig()
        config.network.blockPrivateRanges = false
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        let agent = NodeAgent(
            config: config, store: store, macProvider: TimingOutProvider(lines: lines),
            linuxProvider: nil)
        var job = waiting(id: "1")
        job.queuedAt = .distantPast
        try await store.saveJob(job)
        _ = try await store.claimJob(id: "1")
        await agent.execute(job)
        await server.shutdown()
        return store
    }
}

extension NodeAgent {
    fileprivate func limitToOneMacOSJob() { config.macos.maxConcurrent = 1 }
}
