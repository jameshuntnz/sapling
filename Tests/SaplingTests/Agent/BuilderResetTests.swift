import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore
@testable import SaplingDB

@Suite("Image builder reset")
struct BuilderResetTests {
    let gigabyte: Int64 = 1_073_741_824

    func agent(
        limitGB: Int = 20, running platform: JobPlatform? = nil, freeGB: Int64? = nil
    ) async throws -> NodeAgent {
        var config = SaplingConfig()
        config.linux.builderMaxSizeGB = limitGB
        let store = try SaplingStore(inMemoryNamed: UUID().uuidString)
        if let platform {
            try await store.saveJob(
                Job(id: "1", repo: "acme/widgets", platform: platform, labels: [], status: .running))
        }
        let free = freeGB.map { $0 * gigabyte }
        return NodeAgent(
            config: config, store: store, macProvider: nil, linuxProvider: nil, freeDiskBytes: { free })
    }

    /// Whether a builder of this size gets deleted.
    func resets(_ agent: NodeAgent, bytes: Int64?) async -> Bool {
        let deletions = Counter()
        await agent.resetBuilder(ifOversized: bytes) { await deletions.increment() }
        return await deletions.value == 1
    }

    @Test("resets only a builder over the limit")
    func honoursLimit() async throws {
        let agent = try await agent()
        #expect(await resets(agent, bytes: 20 * gigabyte + 1))
        #expect(await !resets(agent, bytes: 20 * gigabyte))
        #expect(await !resets(agent, bytes: nil))
    }

    @Test("low disk resets a builder of any size, unless resets are off")
    func lowDiskResets() async throws {
        #expect(await resets(try await agent(freeGB: 5), bytes: gigabyte))
        #expect(await !resets(try await agent(freeGB: 50), bytes: gigabyte))
        #expect(await !resets(try await agent(limitGB: 0, freeGB: 5), bytes: gigabyte))
    }

    @Test("a limit of 0 turns it off")
    func zeroDisables() async throws {
        #expect(await !resets(try await agent(limitGB: 0), bytes: 500 * gigabyte))
    }

    @Test("waits for Linux jobs, but not macOS ones")
    func waitsForLinuxJobs() async throws {
        #expect(await !resets(try await agent(running: .linux), bytes: 30 * gigabyte))
        #expect(await resets(try await agent(running: .macos), bytes: 30 * gigabyte))
    }

    @Test("no Linux job is dispatched while the builder is being deleted")
    func holdsLinuxDispatch() async throws {
        let agent = try await agent()
        let job = Job(id: "2", repo: "acme/widgets", platform: .linux, labels: [], status: .queued)
        try await agent.store.saveJob(job)
        await agent.resetBuilder(ifOversized: 30 * gigabyte) {
            await agent.dispatch(job, memoryMB: 1024)
        }
        #expect(try await agent.store.job(id: "2")?.status == .queued)
        #expect(await !agent.linuxDispatchHeld)
    }

    @Test("a failed delete releases the hold")
    func failureReleasesHold() async throws {
        let agent = try await agent()
        await agent.resetBuilder(ifOversized: 30 * gigabyte) { throw ProviderError("no") }
        #expect(await !agent.linuxDispatchHeld)
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}
