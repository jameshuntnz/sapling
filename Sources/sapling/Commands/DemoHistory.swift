import Foundation
import SaplingCore
import SaplingDB

/// A month of finished jobs for `sapling demo`, so the stats page has history.
enum DemoHistory {
    private struct Workflow {
        let repo: String
        let name: String
        let platform: JobPlatform
        let memoryGB: Int
        let minutes: ClosedRange<Double>
        let perDay: ClosedRange<Int>
    }

    private static let workflows = [
        Workflow(
            repo: "acme/widgets", name: "build-and-test (macOS)", platform: .macos, memoryGB: 6,
            minutes: 4...11,
            perDay: 1...6),
        Workflow(
            repo: "acme/widgets", name: "release", platform: .macos, memoryGB: 8, minutes: 14...22,
            perDay: 0...1),
        Workflow(
            repo: "acme/gizmos", name: "lint", platform: .linux, memoryGB: 1, minutes: 0.5...1.5,
            perDay: 2...8),
        Workflow(
            repo: "acme/gizmos", name: "integration-tests", platform: .linux, memoryGB: 4, minutes: 3...9,
            perDay: 1...5),
    ]

    private static let failureReasons = [
        "GitHub reported conclusion: failure",
        "GitHub reported conclusion: failure",
        "GitHub reported conclusion: failure",
        "the guest kernel OOM-killed a process in this container",
        "daemon restarted while job was running",
    ]

    static func seed(store: SaplingStore, nodeID: String) async throws {
        var nextID = 1000
        for daysAgo in 1..<30 {
            for workflow in workflows {
                for _ in 0..<Int.random(in: workflow.perDay) {
                    let queued = Date().addingTimeInterval(
                        -Double(daysAgo) * 86400 + Double.random(in: 0...36_000))
                    try await save(
                        workflow, id: String(nextID), queued: queued, store: store, nodeID: nodeID)
                    nextID += 1
                }
            }
        }
    }

    private static func save(
        _ workflow: Workflow, id: String, queued: Date, store: SaplingStore, nodeID: String
    ) async throws {
        let roll = Double.random(in: 0..<1)
        let status: JobStatus = roll < 0.85 ? .completed : roll < 0.95 ? .failed : .cancelled
        let started = queued.addingTimeInterval(Double.random(in: 3...90))
        try await store.saveJob(
            Job(
                id: id,
                nodeID: nodeID,
                repo: workflow.repo,
                workflowRunID: String((Int(id) ?? 0) / 3),
                platform: workflow.platform,
                labels: ["self-hosted", workflow.platform.rawValue, "arm64"],
                status: status,
                name: workflow.name,
                queuedAt: queued,
                startedAt: started,
                completedAt: started.addingTimeInterval(Double.random(in: workflow.minutes) * 60),
                exitReason: status == .failed ? failureReasons.randomElement() : nil,
                imageRef: workflow.platform == .linux ? "ghcr.io/actions/actions-runner:latest" : nil,
                memoryMB: workflow.memoryGB * MemorySize.mbPerGB,
                peakMemoryBytes: Int64(
                    Double(workflow.memoryGB) * Double.random(in: 0.7...1.02) * 1_073_741_824)
            ))
        let isMac = workflow.platform == .macos
        try await store.appendEvent(
            RunEvent(
                jobID: id,
                ts: started.addingTimeInterval(isMac ? Double.random(in: 18...45) : Double.random(in: 1...4)),
                event: isMac ? RunEventName.runnerStarted : RunEventName.containerStarted))
    }
}
