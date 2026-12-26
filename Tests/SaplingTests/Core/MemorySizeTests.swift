import Foundation
import Testing

@testable import SaplingCore

/// Sizes are megabytes inside and gigabytes in config and older payloads.
@Suite("Memory sizes")
struct MemorySizeTests {
    @Test("reads megabytes, and gigabytes as before")
    func parses() {
        for text in ["512m", "512mb", "512M", "512MB"] {
            #expect(RunnerImageSelector.parseMemoryMB(text) == 512)
        }
        #expect(RunnerImageSelector.parseMemoryMB("1536m") == 1536)
        #expect(RunnerImageSelector.parseMemoryMB("1024g") == 1024 * 1024)
        #expect(RunnerImageSelector.parseMemoryMB("1025g") == nil)
        for text in ["m", "mb", "0m", "-512m", "0.5g", "512k", "512 m", "9223372036854775807g"] {
            #expect(RunnerImageSelector.parseMemoryMB(text) == nil, "\(text)")
        }
    }

    /// GitHub dispatches only to a runner carrying the job's exact labels.
    @Test("the selector is registered verbatim, whatever its unit")
    func selectorsVerbatim() {
        let labels = ["self-hosted", "linux", "image:gh", "mem:512MB"]
        #expect(RunnerImageSelector.selectors(in: labels) == ["image:gh", "mem:512MB"])
        #expect(RunnerImageSelector.parse(labels).capabilities == ["self-hosted", "linux"])
        #expect(RunnerImageSelector.parse(labels).memoryMB == 512)
    }

    @Test("a label that could not be read is named; a readable one is not")
    func unreadableLabel() {
        #expect(RunnerImageSelector.unreadableMemoryLabel(in: ["linux", "mem:lots"]) == "mem:lots")
        #expect(RunnerImageSelector.unreadableMemoryLabel(in: ["linux", "mem:512m"]) == nil)
        #expect(RunnerImageSelector.unreadableMemoryLabel(in: ["linux"]) == nil)
    }

    @Test("sizes are described without misstating them")
    func describes() {
        #expect(MemorySize.describe(256) == "256MB")
        #expect(MemorySize.describe(6 * 1024) == "6GB")
        #expect(MemorySize.describe(1536) == "1.5GB")
        #expect(MemorySize.describe(1100) == "1100MB")
        #expect(MemorySize.describe(0) == "0GB")
    }

    // MARK: - Payloads across versions

    func roundTrip<T: Codable>(_ value: T, removing key: String? = nil) throws -> (T, [String: Any]) {
        let data = try JSONEncoder().encode(value)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let key { object[key] = nil }
        let decoded = try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
        return (decoded, object)
    }

    @Test("a job keeps memoryGB for older clients, and reads it from older daemons")
    func jobCompatibility() throws {
        let job = Job(
            id: "1", repo: "acme/widgets", platform: .linux, labels: [], status: .queued, memoryMB: 512)
        let (same, sent) = try roundTrip(job)
        #expect(same == job)
        #expect(sent["memoryMB"] as? Int == 512)
        #expect(sent["memoryGB"] as? Int == 1)

        var six = job
        six.memoryMB = 6 * 1024
        #expect(try roundTrip(six, removing: "memoryMB").0.memoryMB == 6 * 1024)
    }

    @Test("resources and advice do the same")
    func resourcesCompatibility() throws {
        let advice = MemorySizing.advise(
            requestMB: 512, outcomes: [.memoryKill, .memoryKill, .build])
        #expect(advice?.summary.contains("512MB") == true)
        let response = JobResourcesResponse(
            jobID: "1", platform: .linux, requestMB: 512, advice: advice)
        let (same, sent) = try roundTrip(response)
        #expect(same.reservedMB == 512)
        #expect(sent["requestGB"] as? Int == 1)
        #expect(try roundTrip(response, removing: "requestMB").0.reservedMB == 1024)

        let old = Data(#"{"killedBefore":{"requestGB":4,"kills":2,"runs":3}}"#.utf8)
        #expect(try JSONDecoder().decode(MemoryAdvice.self, from: old).summary.contains("at 4GB"))
    }

    @Test("status does the same")
    func statusCompatibility() throws {
        let status = StatusResponse(
            version: "test",
            node: Node(id: "n", name: "n", platform: "darwin/arm64", lastSeenAt: nil, status: .online),
            slots: [], memoryBudgetGB: 14, committedMemoryMB: 1536,
            queuedJobs: 0, runningJobs: 1, completedLast24h: 0, failedLast24h: 0,
            watchedRepos: [], lastPollAt: nil, lastPollError: nil)
        #expect(status.freeMB == 14 * 1024 - 1536)
        let (old, sent) = try roundTrip(status, removing: "committedMemoryMB")
        #expect(sent["committedMemoryGB"] as? Int == 2)
        #expect(old.reservedMB == 2048)
    }
}
