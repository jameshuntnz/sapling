import Foundation
import SaplingCore

/// Works out how much memory a job gets, and whether this node can ever give it.
///
/// Memory is the resource jobs actually contend for, and the one that fails
/// silently when it runs short: a container over its cap is SIGKILLed by the
/// guest kernel, and the tool that survives reports its worker vanishing rather
/// than anything about memory. Rationing it explicitly is cheaper than
/// diagnosing that.
///
/// Slot counts stay as a backstop for what memory cannot see — disk for
/// checkouts and image layers, CPU oversubscription, and the container system's
/// own limits — so a node is bounded even when every job is small.
enum JobSizing {
    /// Memory a job should get, in MB.
    ///
    /// The `mem:` label wins, clamped to the platform ceiling. Absent or
    /// unparseable, the platform default applies; absent that, the tool's own
    /// default, which is only ever right by accident.
    ///
    /// - Parameters:
    ///   - labels: The job's `runs-on` labels.
    ///   - platform: Which provider will run it.
    ///   - config: The node's configuration.
    /// - Returns: Memory in MB, or nil when nothing has an opinion.
    static func memoryMB(
        labels: [String], platform: JobPlatform, config: SaplingConfig
    ) -> Int? {
        let requested = RunnerImageSelector.parse(labels).memoryMB
        let (fallbackGB, ceilingGB) =
            switch platform {
            case .macos: (config.macos.memoryGB, config.macos.maxMemoryGB)
            case .linux: (config.linux.memoryGB, config.linux.maxMemoryGB)
            }
        guard let requested else { return fallbackGB.map { $0 * MemorySize.mbPerGB } }
        guard let ceilingGB else { return requested }
        return min(requested, ceilingGB * MemorySize.mbPerGB)
    }

    /// Why a job can never run here, or nil when it could.
    ///
    /// Checked before the job is queued rather than at dispatch. A request the
    /// node can never satisfy is not a job waiting for capacity, it is a job
    /// waiting forever, and a queue that silently holds one of those is worse
    /// than a workflow that fails saying why.
    ///
    /// - Parameters:
    ///   - memoryMB: What the job asked for, once sized.
    ///   - platform: Where it would run, which decides the smallest size allowed.
    ///   - budgetGB: What jobs may collectively hold on this machine.
    ///   - overheadGB: What its environment costs beyond the guest, which the
    ///     budget has to hold as well.
    ///   - ceilingGB: The platform's own ceiling on a request, if it has one.
    /// - Returns: A message naming the request and the limit, or nil.
    static func unschedulableReason(
        memoryMB: Int?, platform: JobPlatform, budgetGB: Int, overheadGB: Int, ceilingGB: Int?
    ) -> String? {
        guard let memoryMB else { return nil }
        let size = MemorySize.describe(memoryMB)
        let floor = MemorySize.minimumMB(for: platform)
        if memoryMB < floor {
            return
                "the job asks for \(size), below the \(MemorySize.describe(floor)) minimum for a "
                + "\(platform.rawValue) job — raise its mem: label"
        }
        if let ceilingGB, memoryMB > ceilingGB * MemorySize.mbPerGB {
            return
                "the job asks for \(size), above this node's per-job ceiling of "
                + "\(ceilingGB)GB — raise max_memory_gb or lower the mem: label"
        }
        let charge = memoryMB + overheadGB * MemorySize.mbPerGB
        if charge > budgetGB * MemorySize.mbPerGB {
            return
                "the job asks for \(size) (\(MemorySize.describe(charge)) with its environment's "
                + "own overhead), more than the \(budgetGB)GB this node has for jobs at all — "
                + "no amount of waiting will free it"
        }
        return nil
    }

    /// Whether a job of this size fits alongside what is already running.
    ///
    /// - Parameters:
    ///   - memoryMB: What this job needs.
    ///   - committedMB: What running jobs already hold.
    ///   - budgetMB: What jobs may collectively hold.
    /// - Returns: Whether it can start now.
    static func fits(memoryMB: Int, committedMB: Int, budgetMB: Int) -> Bool {
        committedMB + memoryMB <= budgetMB
    }
}
