import Foundation

/// Conversions for memory sizes, which Sapling holds in whole megabytes.
///
/// Config and older API fields are in gigabytes; everything between a `mem:`
/// label and the guest is in megabytes, so a job can ask for less than 1GB.
public enum MemorySize {
    /// Megabytes in a gigabyte.
    public static let mbPerGB = 1024

    /// The gigabytes that hold a size, rounded up.
    ///
    /// Up, so a client that only reads gigabytes never sees a 512MB job as
    /// holding nothing.
    ///
    /// - Parameter mb: A size in megabytes.
    /// - Returns: Whole gigabytes.
    public static func roundedUpGB(_ mb: Int) -> Int {
        (mb + mbPerGB - 1) / mbPerGB
    }

    /// A size as people write it: `512MB`, `6GB`, `1.5GB`.
    ///
    /// Megabytes wherever one decimal of a gigabyte would misstate it, since
    /// these land in messages comparing a request with a limit.
    ///
    /// - Parameter mb: A size in megabytes.
    /// - Returns: The size with its unit.
    public static func describe(_ mb: Int) -> String {
        if mb % mbPerGB == 0, mb != 0 { return "\(mb / mbPerGB)GB" }
        if mb > mbPerGB, mb % (mbPerGB / 2) == 0 { return "\(mb / mbPerGB).5GB" }
        return mb == 0 ? "0GB" : "\(mb)MB"
    }

    /// The smallest guest a platform's jobs may ask for, in megabytes.
    ///
    /// Linux: with a trivial job, the runner at 200MB (the least `container`
    /// accepts) re-reads gigabytes of its own evicted code instead of being
    /// killed; 256MB is the smallest size measured to work.
    /// macOS cannot boot in less than a gigabyte.
    ///
    /// - Parameter platform: Where the job runs.
    /// - Returns: The floor for that platform.
    public static func minimumMB(for platform: JobPlatform) -> Int {
        switch platform {
        case .macos: mbPerGB
        case .linux: 256
        }
    }
}
