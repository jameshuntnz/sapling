import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore
@testable import SaplingDB

/// GitHub may give a runner a different job with the same labels, so the end of
/// the job it was started for says nothing about whether it is idle.
@Suite("Reassigned runners", .serialized)
struct ReassignedRunnerTests {
    /// Every way GitHub can be finished with the job a runner was started for.
    enum Ending: CaseIterable {
        case cancelled, skipped, finishedElsewhere, deleted

        /// The fake answers 9001 itself, so a deleted job needs another id.
        var jobID: Int64 { self == .deleted ? 9099 : 9001 }

        var fixtures: FakeGitHubFixtures {
            var fixtures = cancelledFixtures(conclusion: self == .skipped ? "skipped" : "cancelled")
            switch self {
            case .cancelled, .skipped: break
            case .finishedElsewhere:
                fixtures.jobByID[9001] = ranOn("sap-macos-earlier", conclusion: "success")
            case .deleted:
                fixtures.jobsByRun[100] = fixtures.jobsByRun[100]?
                    .replacingOccurrences(of: "9001", with: "9099")
                fixtures.jobByID = [:]
            }
            return fixtures
        }
    }

    @Test("a runner recorded as taking a different job is left alone", arguments: Ending.allCases)
    func recordedAssignmentIsLeftAlone(ending: Ending) async throws {
        try await withStartedRunner(ending) { agent, store, _ in
            try await store.setJobAssignment(id: String(ending.jobID), jobID: "9002", runID: "100")
        }
    }

    @Test(
        "a runner that has announced a job is left alone before a poll records it", arguments: Ending.allCases
    )
    func announcedJobIsLeftAlone(ending: Ending) async throws {
        try await withStartedRunner(ending) { agent, _, _ in
            let announcements = try #require(await agent.runnerAnnouncements[String(ending.jobID)])
            await announcements.observe("Running job: lint")
        }
    }

    @Test(
        "a runner GitHub calls busy is left alone before a poll records its job", arguments: Ending.allCases)
    func busyRunnerIsLeftAlone(ending: Ending) async throws {
        try await withStartedRunner(ending, runners: .busy)
    }

    @Test("a runner given a job just before it is deregistered is left alone", arguments: Ending.allCases)
    func runnerTakenAtTheLastMomentIsLeftAlone(ending: Ending) async throws {
        try await withStartedRunner(ending, runners: .idleThenBusy)
    }

    @Test("a runner GitHub cannot be asked about is left alone")
    func unknownRunnerIsLeftAlone() async throws {
        try await withStartedRunner(.cancelled, runners: .unavailable)
    }

    @Test("a runner with no job is still released", arguments: Ending.allCases)
    func idleRunnerIsReleased(ending: Ending) async throws {
        try await withStartedRunner(ending, runners: .idle, released: true)
    }

    @Test("a runner whose own job was cancelled is released, busy or not")
    func ownCancelledJobIsReleased() async throws {
        try await withStartedRunner(.cancelled, runners: .busy, released: true) { _, store, _ in
            try await store.setJobAssignment(id: "9001", jobID: "9001", runID: "100")
        }
    }

    /// Starts a runner, prepares it, reconciles, and checks what became of it.
    private func withStartedRunner(
        _ ending: Ending, runners: MintedRunners = .idle, released: Bool = false,
        prepare: (NodeAgent, SaplingStore, HangingProvider) async throws -> Void = { _, _, _ in }
    ) async throws {
        var fixtures = ending.fixtures
        fixtures.mintedRunners = runners
        let id = String(ending.jobID)
        try await withCancellationAgent(fixtures: fixtures) { agent, store, provider in
            try await agent.pollOnce()
            try await waitUntil { await provider.hasStarted() }
            try await prepare(agent, store, provider)

            await agent.reconcileAbandonedJobs(stillQueued: ["acme/widgets": []])

            // `.cleanup` is written before reconciling returns, so there is
            // nothing to wait for when the runner is left alone.
            guard released else {
                #expect(try await store.job(id: id)?.status == .running)
                #expect(await provider.wasTornDown() == false)
                return
            }
            try await waitUntil { (try? await store.job(id: id))?.status.isTerminal == true }
            #expect(await provider.wasTornDown())
        }
    }
}

private func ranOn(_ runner: String, conclusion: String) -> String {
    fakeRemoteJob(id: 9001, status: "completed", conclusion: conclusion)
        .replacingOccurrences(of: #""runner_name":null"#, with: #""runner_name":"\#(runner)""#)
}
