import Foundation

/// Which runs and jobs the fake API should report.
struct FakeGitHubFixtures {
    var queuedRunIDs: [Int64] = [100]
    var inProgressRunIDs: [Int64] = []
    var pendingRunIDs: [Int64] = []
    /// Raw `.../runs/:id/jobs` payload per run id.
    var jobsByRun: [Int64: String] = [:]
    /// Raw `.../actions/jobs/:id` payload per job id.
    ///
    /// These are the single-job lookups the agent uses to find out what GitHub
    /// did with a job. Ids absent here answer 404, itself a case worth testing.
    var jobByID: [Int64: String] = [:]
    /// Repos whose run listing should fail, for testing that one unreachable
    /// repo doesn't distort what we believe about the others.
    var failingRepos: Set<String> = []
    /// Runs whose head repository is a fork, in the shape GitHub reports a
    /// pull request opened from one.
    var forkRunIDs: Set<Int64> = []
    /// Runs GitHub reports with a null head repository — what it does when the
    /// fork behind a pull request has since been deleted.
    var runsWithoutHeadRepository: Set<Int64> = []
    /// Runs whose head repository differs from the watched repo only in case.
    var mixedCaseRunIDs: Set<Int64> = []
    var mintedRunners: MintedRunners = .unlisted
    /// Head commit per run id, for the single-run lookup; absent ids answer 404.
    var commitByRun: [Int64: String] = [:]
    /// Tree SHA of `.sapling/images/ci` at each commit.
    var imageTreeByCommit: [String: String] = [:]
}

/// How the fake reports runners minted through it, whose ids count from 100.
enum MintedRunners {
    case unlisted, idle, busy
    /// Listed idle, but given a job by the time it is deleted.
    case idleThenBusy
    /// The runner list cannot be read.
    case unavailable
}

/// One `.../actions/jobs/:id` payload, in the shape GitHub returns.
func fakeRemoteJob(
    id: Int64, status: String, conclusion: String?, labels: [String] = ["self-hosted", "macos"]
) -> String {
    let quoted = labels.map { #""\#($0)""# }.joined(separator: ",")
    let concluded = conclusion.map { #""\#($0)""# } ?? "null"
    return #"""
        {"id":\#(id),"run_id":100,"name":"build","status":"\#(status)","conclusion":\#(concluded),
         "labels":[\#(quoted)],"started_at":null,"completed_at":null,"runner_name":null}
        """#
}

enum FakeGitHubFixtureLibrary {
    /// Run 100 holds one queued and one already-running job; only the queued
    /// one should ever be picked up.
    static let mixedStatuses = """
        {"jobs":[
          {"id":9001,"run_id":100,"name":"build","status":"queued","conclusion":null,
           "labels":["self-hosted","macos"],"started_at":null,"completed_at":null,"runner_name":null},
          {"id":9002,"run_id":100,"name":"lint","status":"in_progress","conclusion":null,
           "labels":["self-hosted","linux"],"started_at":"2026-08-24T10:00:00Z","completed_at":null,"runner_name":"sap-linux-1"}
        ]}
        """

    static let queuedBehindRunningRun = """
        {"jobs":[
          {"id":9003,"run_id":200,"name":"test","status":"queued","conclusion":null,
           "labels":["self-hosted","linux","arm64"],"started_at":null,"completed_at":null,"runner_name":null}
        ]}
        """

    /// One job for each platform, plus one this node can never run.
    static let threePlatforms = """
        {"jobs":[
          {"id":9001,"run_id":100,"name":"build","status":"queued","conclusion":null,
           "labels":["self-hosted","macos"],"started_at":null,"completed_at":null,"runner_name":null},
          {"id":9002,"run_id":100,"name":"test","status":"queued","conclusion":null,
           "labels":["self-hosted","linux"],"started_at":null,"completed_at":null,"runner_name":null},
          {"id":9003,"run_id":100,"name":"windows","status":"queued","conclusion":null,
           "labels":["self-hosted","windows"],"started_at":null,"completed_at":null,"runner_name":null}
        ]}
        """
}
