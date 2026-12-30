import Foundation
import SaplingCore

/// Everything a provider needs to run one job to completion.
struct JobRunRequest: Sendable {
    let jobID: String
    let repo: String
    let runnerName: String
    /// Encoded JIT runner configuration from the GitHub API.
    ///
    /// The runner picks up one matching job and exits.
    let jitConfig: String
    let labels: [String]
    /// Container image for Linux jobs; ignored by the macOS provider.
    let image: String?
    /// How to tell whether the job GitHub hands this runner may use `image`;
    /// `nil` when no repository defined it.
    let imageCheck: ImageCheck?
    let environment: [String: String]
    /// The host cache proxy's settings, or `nil` when caching is off.
    ///
    /// Passed rather than resolved to an address here: which gateway a job
    /// reaches the proxy on depends on which bridge its environment lands on,
    /// which is not knowable until the environment exists. The environment
    /// resolves it — see `CacheEndpoint`.
    let cache: CacheConfig?
    let bootTimeout: Duration
    let jobTimeout: Duration
    /// Memory this job was admitted against, in MB.
    ///
    /// Passed rather than read from config by the provider: the scheduler
    /// rationed the node's memory against this exact number, so the environment
    /// has to be built with it. A provider consulting config instead could hand
    /// the job a different size than the one the budget reserved.
    let memoryMB: Int?
    /// Host directory to mount as the job's build cache, or nil for none.
    ///
    /// Prepared by the agent rather than the provider, because what happens to
    /// it afterwards depends on how GitHub says the job ended — see
    /// `BuildCachePolicy`.
    let buildCacheDirectory: URL?

    init(
        jobID: String,
        repo: String,
        runnerName: String,
        jitConfig: String,
        labels: [String],
        image: String? = nil,
        imageCheck: ImageCheck? = nil,
        environment: [String: String] = [:],
        cache: CacheConfig? = nil,
        bootTimeout: Duration = .seconds(300),
        jobTimeout: Duration = .seconds(7200),
        memoryMB: Int? = nil,
        buildCacheDirectory: URL? = nil
    ) {
        self.jobID = jobID
        self.repo = repo
        self.runnerName = runnerName
        self.jitConfig = jitConfig
        self.labels = labels
        self.image = image
        self.imageCheck = imageCheck
        self.environment = environment
        self.cache = cache
        self.bootTimeout = bootTimeout
        self.jobTimeout = jobTimeout
        self.memoryMB = memoryMB
        self.buildCacheDirectory = buildCacheDirectory
    }
}

struct JobOutcome: Sendable {
    let exitCode: Int32
    let message: String?
    var succeeded: Bool { exitCode == 0 }

    init(exitCode: Int32, message: String? = nil) {
        self.exitCode = exitCode
        self.message = message
    }
}

/// Where a provider reports progress.
///
/// Implemented by the agent against the `runs` table so the log viewer sees
/// events as they happen (§5.1).
protocol EventSink: Sendable {
    func record(_ event: String, detail: String?) async

    /// Announce the environment this job now has, so it can be measured.
    ///
    /// Separate from the event log even though the name appears there too:
    /// per-job CPU and memory are sampled from the host process behind the
    /// environment, and finding that process starts with knowing its name.
    ///
    /// - Parameters:
    ///   - name: The VM or container name.
    ///   - platform: Which provider created it.
    func environmentStarted(name: String, platform: JobPlatform) async
}

extension EventSink {
    func record(_ event: String) async {
        await record(event, detail: nil)
    }

    /// Ignore the environment by default, for sinks that only collect events.
    func environmentStarted(name: String, platform: JobPlatform) async {}

    /// Free-text log line, chunked so a single huge write doesn't become one
    /// unreadable row.
    func log(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: true) {
            await record(RunEventName.log, detail: String(line))
        }
    }
}

protocol JobProvider: Sendable {
    var platform: JobPlatform { get }

    /// Verify the provider's tooling is usable. Called at daemon startup so a
    /// missing `tart` or `container` surfaces immediately rather than as a
    /// mysterious job failure ten minutes later.
    func preflight() async throws

    func run(_ request: JobRunRequest, events: any EventSink) async throws -> JobOutcome

    /// Remove anything this provider leaked in a previous life — VMs or
    /// containers whose daemon died before teardown.
    func reapOrphans() async -> [String]
}

struct ProviderError: Error, LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The runner was still going when the job timeout ran out.
///
/// Its own type because a runner GitHub never gave a job ends this way too,
/// and that is not a failure.
struct JobTimedOut: Error, LocalizedError, Sendable {
    let limit: Duration
    var errorDescription: String? { "job exceeded its timeout of \(limit) and was terminated" }
}
