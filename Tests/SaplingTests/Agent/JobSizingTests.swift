import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore

/// Memory is what jobs actually contend for, and what fails silently when short.
///
/// A container over its cap is SIGKILLed by the guest kernel and the surviving
/// tool reports a vanished worker, so the size a job gets has to be decided
/// deliberately rather than inherited from whatever the tool defaults to.
@Suite("Job sizing")
struct JobSizingTests {
    let gb = MemorySize.mbPerGB

    func config(_ mutate: (inout SaplingConfig) -> Void = { _ in }) -> SaplingConfig {
        var c = SaplingConfig()
        c.linux.memoryGB = 2
        c.macos.memoryGB = 6
        mutate(&c)
        return c
    }

    @Test("a mem: label overrides the platform default")
    func labelWins() {
        let c = config()
        #expect(
            JobSizing.memoryMB(
                labels: ["self-hosted", "linux", "mem:6"], platform: .linux, config: c) == 6 * gb)
        #expect(
            JobSizing.memoryMB(labels: ["self-hosted", "linux"], platform: .linux, config: c) == 2 * gb)
        #expect(
            JobSizing.memoryMB(labels: ["self-hosted", "macos"], platform: .macos, config: c) == 6 * gb)
    }

    @Test("reads both 6 and 6g")
    func parsesSuffixes() {
        #expect(RunnerImageSelector.parseMemoryMB("6") == 6 * gb)
        #expect(RunnerImageSelector.parseMemoryMB("6g") == 6 * gb)
        #expect(RunnerImageSelector.parseMemoryMB("6G") == 6 * gb)
        #expect(RunnerImageSelector.parseMemoryMB("6gb") == 6 * gb)
    }

    /// Guessing at a malformed size would hand a build silently less memory
    /// than the workflow asked for — the exact failure the label prevents.
    @Test("an unparseable size falls back rather than guessing")
    func rejectsNonsense() {
        #expect(RunnerImageSelector.parseMemoryMB("lots") == nil)
        #expect(RunnerImageSelector.parseMemoryMB("") == nil)
        #expect(RunnerImageSelector.parseMemoryMB("0") == nil)
        #expect(RunnerImageSelector.parseMemoryMB("-4") == nil)
        let c = config()
        #expect(
            JobSizing.memoryMB(labels: ["linux", "mem:huge"], platform: .linux, config: c) == 2 * gb)
    }

    /// The trap `image:` already documents: a selector left among the
    /// capabilities is a label the node will never advertise, which makes the
    /// job silently unroutable rather than loudly wrong.
    @Test("selectors are stripped from the capabilities matched on")
    func stripsSelectors() {
        let parsed = RunnerImageSelector.parse(
            ["self-hosted", "linux", "arm64", "image:android", "mem:6"])
        #expect(parsed.capabilities == ["self-hosted", "linux", "arm64"])
        #expect(parsed.image == "android")
        #expect(parsed.memoryMB == 6 * gb)
    }

    @Test("a request is clamped to the platform ceiling")
    func clampsToCeiling() {
        let c = config { $0.linux.maxMemoryGB = 8 }
        #expect(JobSizing.memoryMB(labels: ["mem:32"], platform: .linux, config: c) == 8 * gb)
        #expect(JobSizing.memoryMB(labels: ["mem:4"], platform: .linux, config: c) == 4 * gb)
    }

    // MARK: - Refusing what can never run

    /// A job asking for more than the machine has is not waiting for capacity.
    @Test("a request beyond the node's whole budget is refused, not queued")
    func refusesImpossible() {
        let reason = JobSizing.unschedulableReason(
            memoryMB: 32 * gb, platform: .linux, budgetGB: 12, overheadGB: 0, ceilingGB: nil)
        #expect(reason != nil)
        #expect(reason?.contains("32GB") == true)
        #expect(reason?.contains("12GB") == true)
        // The point of refusing: say that waiting will not help.
        #expect(reason?.contains("waiting") == true)
    }

    @Test("a request over the platform ceiling names the setting")
    func refusesOverCeiling() {
        let reason = JobSizing.unschedulableReason(
            memoryMB: 16 * gb, platform: .linux, budgetGB: 64, overheadGB: 0, ceilingGB: 8)
        #expect(reason?.contains("max_memory_gb") == true)
    }

    @Test("what fits is not refused")
    func allowsFitting() {
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 6 * gb, platform: .linux, budgetGB: 12, overheadGB: 0, ceilingGB: 8) == nil)
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: nil, platform: .linux, budgetGB: 12, overheadGB: 0, ceilingGB: 8) == nil)
    }

    // MARK: - Admission

    /// Four 2GB jobs fit a 12GB budget; the fifth waits.
    ///
    /// Counts alone could not express that, and sizing every slot for the
    /// largest job wastes most of the machine.
    @Test("admission is decided by memory, not by counting")
    func admissionByMemory() {
        #expect(JobSizing.fits(memoryMB: 2 * gb, committedMB: 6 * gb, budgetMB: 12 * gb))
        #expect(JobSizing.fits(memoryMB: 6 * gb, committedMB: 6 * gb, budgetMB: 12 * gb))
        #expect(!JobSizing.fits(memoryMB: 6 * gb, committedMB: 8 * gb, budgetMB: 12 * gb))
        #expect(!JobSizing.fits(memoryMB: 2 * gb, committedMB: 12 * gb, budgetMB: 12 * gb))
    }

    /// Where the size is unknown, the charge has to guess high.
    ///
    /// A macOS VM charged the container default would book 1GB against a guest
    /// that takes eight, and the budget would then admit work the machine
    /// cannot hold.
    @Test("an unsized job is charged its own platform's default, not the other's")
    func chargesPerPlatform() {
        var c = SaplingConfig()
        c.linux.memoryGB = nil
        c.macos.memoryGB = nil
        // Nothing configured: each platform falls back to its own tool's size.
        #expect(LinuxConfig.containerDefaultMemoryGB == 1)
        #expect(MacOSConfig.baseImageDefaultMemoryGB == 8)
        #expect(MacOSConfig.baseImageDefaultMemoryGB > LinuxConfig.containerDefaultMemoryGB)
    }

    /// Head-of-line reservation assumes the job at the front eventually fits.
    ///
    /// One larger than the whole budget never will, so a queue that waits for
    /// it stalls the node permanently. Discovery refuses these, but config can
    /// shrink under a job that is already queued — so admission has to step
    /// over them rather than wait.
    @Test("a job larger than the whole budget can never be waited for")
    func impossibleJobNeverBlocks() {
        // Never fits, whatever else finishes: committed is already zero.
        #expect(!JobSizing.fits(memoryMB: 32 * gb, committedMB: 0 * gb, budgetMB: 12 * gb))
        // Which is exactly why it must be identifiable as impossible, not
        // merely as not-fitting-right-now.
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 32 * gb, platform: .linux, budgetGB: 12, overheadGB: 0, ceilingGB: nil) != nil)
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 12 * gb, platform: .linux, budgetGB: 12, overheadGB: 0, ceilingGB: nil) == nil)
    }

    /// The failure that cost a debugging cycle and a million page-outs.
    ///
    /// Two macOS VMs from a base image asking 8GB each want the whole of a 16GB
    /// Mac mini. It used to surface as `ssh: Operation timed out` — the host
    /// paging so hard the VM missed its boot timeout — which points at the base
    /// image's SSH setup and not at arithmetic. Admission is what prevents it
    /// now: the first VM fits the 12GB budget, and the second is never started.
    @Test("the second 8GB VM on a 16GB machine is never admitted")
    func twoLargeVMsOnASmallMachine() {
        var node = NodeConfig()
        node.memoryReserveGB = 4
        let budget = node.memoryBudgetGB(totalGB: 16)
        #expect(budget == 12)

        #expect(JobSizing.fits(memoryMB: 8 * gb, committedMB: 0 * gb, budgetMB: budget * gb))
        #expect(!JobSizing.fits(memoryMB: 8 * gb, committedMB: 8 * gb, budgetMB: budget * gb))
        // And it is a job worth waiting for, not one to refuse outright: it
        // runs perfectly well once the first VM finishes.
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 8 * gb, platform: .linux, budgetGB: budget, overheadGB: 0, ceilingGB: nil) == nil
        )
    }

    @Test("the budget is the machine less the host's reserve")
    func budget() {
        var node = NodeConfig()
        node.memoryReserveGB = 4
        #expect(node.memoryBudgetGB(totalGB: 16) == 12)
        // A machine smaller than its own reserve owes jobs nothing, not a
        // negative number the arithmetic would then admit against.
        #expect(node.memoryBudgetGB(totalGB: 2) == 0)
    }

    /// What the host really pays, measured on the 16GB node.
    ///
    /// A VM costs its guest plus about 2GB. Charging only the guest booked a
    /// 6GB VM beside a 6GB container as 12GB against a 12GB budget while the
    /// machine paid about 16GB and paged — an iOS release that takes eight
    /// minutes alone took twenty. Two 5GB VMs, measured off swap, still fit.
    @Test("each environment is charged its overhead, so 6+6 waits and 5+5 runs")
    func overheadIsCharged() {
        let node = NodeConfig()
        let budget = node.memoryBudgetGB(totalGB: 16)
        #expect(budget == 14)
        #expect(node.chargeMB(memoryMB: 6 * gb, platform: .macos) == 8 * gb)

        #expect(
            !JobSizing.fits(
                memoryMB: node.chargeMB(memoryMB: 6 * gb, platform: .macos), committedMB: 8 * gb,
                budgetMB: budget * gb))
        #expect(
            JobSizing.fits(
                memoryMB: node.chargeMB(memoryMB: 5 * gb, platform: .macos), committedMB: 7 * gb,
                budgetMB: budget * gb))
        // A single job is never worse off than before: 12GB alone still fits.
        #expect(
            JobSizing.fits(
                memoryMB: node.chargeMB(memoryMB: 12 * gb, platform: .macos), committedMB: 0 * gb,
                budgetMB: budget * gb))
    }

    /// A container's footprint is its guest plus about 0.3GB, not a VM's 2GB.
    ///
    /// Charging containers the VM figure held two 6GB Linux jobs at 16GB of a
    /// 14GB budget, and the node ran one build with three Linux slots idle.
    @Test("containers are charged their own overhead, so two 6GB builds run together")
    func containerOverheadIsSmaller() {
        let node = NodeConfig()
        let budget = node.memoryBudgetGB(totalGB: 16)
        #expect(node.chargeMB(memoryMB: 6 * gb, platform: .linux) == 7 * gb)
        #expect(
            JobSizing.fits(
                memoryMB: node.chargeMB(memoryMB: 6 * gb, platform: .linux), committedMB: 7 * gb,
                budgetMB: budget * gb))
        // A VM beside the container is still charged its full overhead.
        #expect(
            !JobSizing.fits(
                memoryMB: node.chargeMB(memoryMB: 6 * gb, platform: .macos), committedMB: 7 * gb,
                budgetMB: budget * gb))
        #expect(node.overheadByPlatform == [.macos: 2, .linux: 1])
    }

    @Test("a request that fits only without its overhead is refused, and says so")
    func overheadCountsTowardRefusal() {
        let reason = JobSizing.unschedulableReason(
            memoryMB: 13 * gb, platform: .linux, budgetGB: 14, overheadGB: 2, ceilingGB: nil)
        #expect(reason?.contains("15GB with its environment") == true)
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 12 * gb, platform: .linux, budgetGB: 14, overheadGB: 2, ceilingGB: nil) == nil)
    }

    /// An override states the budget instead of deriving it.
    ///
    /// Deriving it from the host made admission a property of whichever machine
    /// ran the code — green on a 32GB laptop, red in a 6GB CI VM, with the
    /// source identical.
    @Test("an explicit budget ignores the machine entirely")
    func budgetOverride() {
        var node = NodeConfig()
        node.memoryReserveGB = 4
        node.memoryBudgetOverrideGB = 24
        #expect(node.memoryBudgetGB(totalGB: 16) == 24)
        #expect(node.memoryBudgetGB(totalGB: 6) == 24)
        #expect(node.memoryBudgetGB(totalGB: 512) == 24)
    }

    /// The environment CI actually runs in: a 6GB VM keeping 4GB for the host.
    @Test("a small machine still admits a job that fits its budget")
    func smallMachine() {
        var node = NodeConfig()
        node.memoryReserveGB = 4
        let budget = node.memoryBudgetGB(totalGB: 6)
        #expect(budget == 2)
        #expect(JobSizing.fits(memoryMB: 2 * gb, committedMB: 0 * gb, budgetMB: budget * gb))
        // And refuses, rather than silently queueing, what it cannot hold.
        #expect(
            JobSizing.unschedulableReason(
                memoryMB: 8 * gb, platform: .linux, budgetGB: budget, overheadGB: 0, ceilingGB: nil) != nil
        )
    }
}
