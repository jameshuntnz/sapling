import Foundation
import SaplingCore

/// Keeping the image builder's cache from filling the disk.
///
/// BuildKit's cache lives inside the builder container and only grows, so
/// deleting the builder is what gives the space back. The next image build
/// creates a new one.
extension NodeAgent {
    /// The container Apple's `container builder` runs as.
    static let builderContainerID = "buildkit"

    /// When housekeeping resets the builder, for the disk report.
    var builderLimitDescription: String {
        let limit = config.linux.builderMaxSizeGB
        return limit > 0
            ? "Reset automatically above \(limit)GB, or when disk is low, if no Linux job is running."
            : "Never reset automatically."
    }

    /// Resets the builder if its cache has outgrown `linux.builder_max_size_gb`,
    /// or if jobs are being held for want of disk.
    func resetOversizedBuilder() async {
        guard config.linux.enabled, config.linux.builderMaxSizeGB > 0 else { return }
        await resetBuilder(ifOversized: await builderBytes()) { try await Self.deleteBuilder() }
    }

    /// The decision behind `resetOversizedBuilder`, apart from measuring and deleting.
    func resetBuilder(ifOversized bytes: Int64?, delete: () async throws -> Void) async {
        let limit = config.linux.builderMaxSizeGB
        let diskLow = config.node.isDiskLow(freeBytes: freeDiskBytes())
        guard limit > 0, let bytes, diskLow || bytes > Int64(limit) * 1_073_741_824 else { return }
        do {
            guard try await withLinuxIdle(delete) else { return }
            Log.info("reset the image builder: \(diskLow ? "disk is low" : "its cache was over \(limit)GB")")
        } catch {
            Log.warn("could not reset the image builder: \(error.localizedDescription)")
        }
    }

    /// Deletes the builder on request, unless a Linux job might be building with it.
    func resetBuilder() async throws -> String {
        guard try await withLinuxIdle({ try await Self.deleteBuilder() }) else {
            throw ProviderError("a Linux job is running or starting; reset the builder when none are")
        }
        return "deleted the image builder and its cache"
    }

    /// Runs `body` with Linux dispatch held, if no Linux job is active.
    ///
    /// - Returns: Whether `body` ran.
    func withLinuxIdle(_ body: () async throws -> Void) async throws -> Bool {
        // The hold goes up before the check: a job dispatched between the two
        // would lose its builder mid-build.
        guard !linuxDispatchHeld, dispatchesInFlight == 0 else { return false }
        linuxDispatchHeld = true
        defer { linuxDispatchHeld = false }
        guard try await !store.activeJobs().contains(where: { $0.platform == .linux }) else { return false }
        try await body()
        return true
    }

    /// The builder container's allocated size, or `nil` if there is none.
    func builderBytes() async -> Int64? {
        guard let home = await containerUserHome() else { return nil }
        let directory = home.appendingPathComponent(
            "Library/Application Support/com.apple.container/containers/\(Self.builderContainerID)")
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return DiskSpace.allocatedSize(of: directory)
    }

    /// Home of the user whose `container` state this is.
    private func containerUserHome() async -> URL? {
        guard getuid() == 0 else { return URL(fileURLWithPath: NSHomeDirectory()) }
        guard let user = await SessionCommand.sessionUser() else { return nil }
        return FileManager.default.homeDirectory(forUser: user.name)
    }

    private static func deleteBuilder() async throws {
        let command = try await SessionCommand.invocation("container", ["builder", "delete", "--force"])
        let result = try await ProcessRunner.run(
            command.executable, command.arguments, timeout: .seconds(300))
        guard result.succeeded else {
            throw ProviderError("builder delete failed: \(result.trimmedOutput)")
        }
    }
}
