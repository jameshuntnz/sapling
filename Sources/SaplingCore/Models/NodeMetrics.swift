import Foundation

/// A snapshot of what the node's hardware is doing.
///
/// Sized around the failures this project has actually had. A build node runs
/// out of three things — memory, disk, and patience — and on a 16GB machine
/// running two VMs the first is invisible until it surfaces somewhere
/// misleading: a VM too slow to answer SSH before its boot timeout, reported
/// as a problem with the base image.
///
/// Raw figures rather than a single "health" score, because what counts as
/// healthy depends on what the node is doing. Judging that is the reader's
/// job, and a meter is better at it than an arbitrary threshold.
public struct NodeMetrics: Codable, Sendable, Hashable {
    /// When these were sampled.
    public var sampledAt: Date

    /// Fraction of CPU in use across all cores, 0 to 1.
    ///
    /// Measured from the change in CPU ticks since the previous sample, so the
    /// first sample after a restart has nothing to compare against and reports
    /// zero.
    public var cpuUsage: Double
    /// One, five and fifteen minute load averages.
    ///
    /// More telling than instantaneous CPU on a build node: a load well above
    /// the core count means work is queueing, which a percentage hides.
    public var loadAverage: [Double]
    /// Physical cores available.
    public var cpuCount: Int

    /// Physical memory, in bytes.
    public var memoryTotal: Int64
    /// Memory in use: active, wired and compressed.
    ///
    /// Excludes inactive pages, which macOS can reclaim on demand and which
    /// would otherwise make an idle machine look full.
    public var memoryUsed: Int64
    /// Memory macOS has compressed to avoid swapping.
    ///
    /// Rising compression is the first sign of pressure, well before swap.
    public var memoryCompressed: Int64
    /// Swap in use, in bytes.
    ///
    /// A level that can stay high long after a burst, so it says the machine
    /// has swapped, not that it is swapping. See `swapActivity`.
    public var swapUsed: Int64
    /// Swap configured, in bytes. macOS grows this on demand.
    public var swapTotal: Int64
    /// Bytes moved to or from swap since the previous sample.
    ///
    /// Zero on the first sample after a restart, which has nothing to compare
    /// against.
    public var swapActivity: Int64

    /// Capacity of the data volume, in bytes.
    public var diskTotal: Int64
    /// Space available on the data volume, in bytes.
    public var diskFree: Int64

    /// Creates a metrics snapshot.
    public init(
        sampledAt: Date = Date(),
        cpuUsage: Double = 0,
        loadAverage: [Double] = [],
        cpuCount: Int = 0,
        memoryTotal: Int64 = 0,
        memoryUsed: Int64 = 0,
        memoryCompressed: Int64 = 0,
        swapUsed: Int64 = 0,
        swapTotal: Int64 = 0,
        swapActivity: Int64 = 0,
        diskTotal: Int64 = 0,
        diskFree: Int64 = 0
    ) {
        self.sampledAt = sampledAt
        self.cpuUsage = cpuUsage
        self.loadAverage = loadAverage
        self.cpuCount = cpuCount
        self.memoryTotal = memoryTotal
        self.memoryUsed = memoryUsed
        self.memoryCompressed = memoryCompressed
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.swapActivity = swapActivity
        self.diskTotal = diskTotal
        self.diskFree = diskFree
    }

    /// Decodes a snapshot, tolerating a node too old to send `swapActivity`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sampledAt = try c.decode(Date.self, forKey: .sampledAt)
        cpuUsage = try c.decode(Double.self, forKey: .cpuUsage)
        loadAverage = try c.decode([Double].self, forKey: .loadAverage)
        cpuCount = try c.decode(Int.self, forKey: .cpuCount)
        memoryTotal = try c.decode(Int64.self, forKey: .memoryTotal)
        memoryUsed = try c.decode(Int64.self, forKey: .memoryUsed)
        memoryCompressed = try c.decode(Int64.self, forKey: .memoryCompressed)
        swapUsed = try c.decode(Int64.self, forKey: .swapUsed)
        swapTotal = try c.decode(Int64.self, forKey: .swapTotal)
        swapActivity = try c.decodeIfPresent(Int64.self, forKey: .swapActivity) ?? 0
        diskTotal = try c.decode(Int64.self, forKey: .diskTotal)
        diskFree = try c.decode(Int64.self, forKey: .diskFree)
    }

    /// Fraction of memory in use, 0 to 1.
    public var memoryUsage: Double {
        memoryTotal > 0 ? min(1, Double(memoryUsed) / Double(memoryTotal)) : 0
    }

    /// Fraction of the data volume in use, 0 to 1.
    public var diskUsage: Double {
        diskTotal > 0 ? min(1, Double(diskTotal - diskFree) / Double(diskTotal)) : 0
    }

    /// Load relative to core count, where 1 means fully committed.
    public var loadFactor: Double {
        guard cpuCount > 0, let oneMinute = loadAverage.first else { return 0 }
        return oneMinute / Double(cpuCount)
    }

    /// Swap traffic in one sample that counts as swapping.
    ///
    /// Not zero: pages left in swap by an old burst trickle back in on an
    /// otherwise idle machine.
    static let swapActivityFloor: Int64 = 16 * 1_048_576

    /// Whether the machine was swapping in earnest during this sample.
    public var isSwapping: Bool { swapActivity >= Self.swapActivityFloor }

    /// Memory usage above which heavy compression counts as pressure.
    static let nearlyFullUsage = 0.85

    /// Whether the machine is paging or compressing enough to be worth saying.
    ///
    /// Compressed memory, like swap in use, can stay high long after a burst.
    /// It only counts past an eighth of physical memory and while memory is
    /// nearly full.
    public var isUnderMemoryPressure: Bool {
        if isSwapping { return true }
        return memoryUsage >= Self.nearlyFullUsage && memoryCompressed > memoryTotal / 8
    }
}

/// Metrics over time, for a chart.
public struct MetricsHistoryResponse: Codable, Sendable {
    /// Samples, oldest first.
    public var samples: [NodeMetrics]
    /// Gap between samples, in seconds.
    public var intervalSeconds: Int

    /// Creates a history response.
    public init(samples: [NodeMetrics], intervalSeconds: Int) {
        self.samples = samples
        self.intervalSeconds = intervalSeconds
    }
}
