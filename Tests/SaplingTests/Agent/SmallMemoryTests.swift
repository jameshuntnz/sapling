import Foundation
import GRDB
import Testing

@testable import SaplingAgent
@testable import SaplingCore
@testable import SaplingDB

/// Jobs that ask for less than a gigabyte, from label to guest.
@Suite("Memory under 1GB")
struct SmallMemoryTests {
    func reason(_ mb: Int, _ platform: JobPlatform) -> String? {
        JobSizing.unschedulableReason(
            memoryMB: mb, platform: platform, budgetGB: 14, overheadGB: 1, ceilingGB: nil)
    }

    @Test("a label below 1GB is honoured over the platform default")
    func sized() {
        var config = SaplingConfig()
        config.linux.memoryGB = 2
        #expect(JobSizing.memoryMB(labels: ["linux", "mem:512m"], platform: .linux, config: config) == 512)
    }

    @Test("a size under the platform's floor is refused, and says what to change")
    func floor() {
        #expect(reason(256, .linux) == nil)
        let tooSmall = reason(255, .linux)
        #expect(tooSmall?.contains("255MB") == true)
        #expect(tooSmall?.contains("256MB minimum") == true)
        #expect(tooSmall?.contains("mem:") == true)
        #expect(FailureKind.of(reason: tooSmall) == .refused)

        #expect(reason(512, .macos) != nil)
        #expect(reason(1024, .macos) == nil)
    }

    @Test("the container is given the size in megabytes")
    func containerArguments() {
        let request = JobRunRequest(
            jobID: "1", repo: "acme/widgets", runnerName: "r", jitConfig: "j", labels: [], memoryMB: 512)
        let args = ContainerProvider(config: LinuxConfig(memoryGB: 6))
            .runArguments(name: "sapling-x", image: "img", request: request, envFile: "/tmp/e")
        #expect(zip(args, args.dropFirst()).contains { $0 == "--memory" && $1 == "512m" })
    }

    @Test("a kill names the size in megabytes")
    func killMessage() {
        #expect(MemoryKill.reason(memoryMB: 512).contains("had 512MB"))
    }

    /// Rows written before `memory_mb` existed have only `memory_gb`.
    @Test("a row from an older version keeps its size")
    func olderRows() async throws {
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        try await store.saveJob(
            Job(
                id: "1", repo: "acme/widgets", platform: .linux, labels: [], status: .running,
                memoryMB: 6 * 1024))
        try await store.writer.write { try $0.execute(sql: "UPDATE jobs SET memory_mb = NULL") }
        #expect(try await store.job(id: "1")?.memoryMB == 6 * 1024)
        #expect(try await store.committedMemoryMB(fallbackMB: 0, overheadGB: [.linux: 1]) == 7 * 1024)

        // And what this version writes, an older one can still read.
        try await store.setJobMemoryMB(id: "1", memoryMB: 512)
        let gb = try await store.writer.read { try Int.fetchOne($0, sql: "SELECT memory_gb FROM jobs") }
        #expect(gb == 1)
    }

    /// Neither case may pass in silence: one never runs, the other runs at a
    /// size the workflow did not ask for.
    @Test("a poll refuses a too-small job and logs an unreadable label on the job")
    func visibleInPoll() async throws {
        func job(_ id: Int, _ label: String) -> String {
            """
            {"id":\(id),"run_id":100,"name":"j\(id)","status":"queued","conclusion":null,
             "labels":["self-hosted","macos","\(label)"],"started_at":null,
             "completed_at":null,"runner_name":null}
            """
        }
        var fixtures = cancelledFixtures()
        fixtures.jobsByRun = [100: "{\"jobs\":[\(job(1, "mem:512m")),\(job(2, "mem:lots"))]}"]

        try await withCancellationAgent(fixtures: fixtures, status: .cordoned) { agent, store, _ in
            try await agent.pollOnce()
            let refused = try await store.job(id: "1")
            #expect(refused?.status == .failed)
            #expect(refused?.exitReason?.contains("1GB minimum") == true)

            #expect(try await store.job(id: "2")?.status == .queued)
            let events = try await store.events(jobID: "2", afterID: nil, limit: 10)
            #expect(events.contains { $0.detail?.contains("mem:lots") == true })
        }
    }
}
