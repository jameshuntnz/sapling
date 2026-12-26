import Foundation
import Testing

@testable import SaplingAgent
@testable import SaplingCore

private let hostNode = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

/// A runner started for one commit's job being handed another commit's.
///
/// Runs the real hook against the real GitHub client. Only `container exec`
/// is replaced, by running the same command on this machine.
@Suite("Image check")
struct ImageCheckTests {
    /// Commits `aaa` and `ccc` define the same image; `bbb` changes it.
    private var fixtures: FakeGitHubFixtures {
        var fixtures = FakeGitHubFixtures()
        fixtures.commitByRun = [100: "aaa", 200: "bbb", 300: "ccc", 400: "ddd"]
        fixtures.imageTreeByCommit = ["aaa": "tree-1", "bbb": "tree-2", "ccc": "tree-1"]
        return fixtures
    }

    private func withBuilder<T>(_ body: (RunnerImageBuilder) async throws -> T) async throws -> T {
        let server = try await FakeGitHubServer.start(fixtures: fixtures)
        let builder = RunnerImageBuilder(
            config: LinuxConfig(), github: GitHubClient(config: server.githubConfig()))
        do {
            let result = try await body(builder)
            await server.shutdown()
            return result
        } catch {
            await server.shutdown()
            throw error
        }
    }

    /// The image a runner started for a job on `aaa` is in.
    private let image = RunnerImageRef(name: "ci", repo: "acme/widgets", treeSHA: "tree-1")

    /// What the hook printed and exited with, for the job GitHub handed over.
    private func runHook(
        check: ImageCheck, event: String = "push", payload: String = "{}", commit: String, runID: Int64
    ) async throws -> (status: Int32, output: String) {
        let runner = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-check-\(UUID().uuidString)")
        let exchange = runner.appendingPathComponent("exchange").path
        let nodeDir = runner.appendingPathComponent("externals/node24/bin")
        try FileManager.default.createDirectory(at: nodeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runner) }
        try FileManager.default.createSymbolicLink(
            atPath: nodeDir.appendingPathComponent("node").path,
            withDestinationPath: try #require(hostNode))
        let payloadFile = runner.appendingPathComponent("event.json")
        try payload.write(to: payloadFile, atomically: true, encoding: .utf8)

        let responder = ImageCheckResponder(check: check, events: SilentEventSink()) { verdict in
            let answer = ImageCheck.answerArguments(verdict: verdict, directory: exchange)
            return (try? await ProcessRunner.run(answer[0], Array(answer.dropFirst())))?.succeeded ?? false
        }
        let script = """
            cd \(shellQuote(runner.path))
            export GITHUB_EVENT_NAME=\(event) GITHUB_EVENT_PATH=\(shellQuote(payloadFile.path))
            export GITHUB_REPOSITORY=acme/widgets GITHUB_SHA=\(commit) GITHUB_RUN_ID=\(runID)
            \(JobGate.installScript(repo: "acme/widgets", imageCheck: check, directory: exchange))
            relay=$!
            "$ACTIONS_RUNNER_HOOK_JOB_STARTED"
            status=$?
            kill "$relay" 2>/dev/null
            exit "$status"
            """
        var output = ""
        var status: Int32 = -1
        for try await chunk in ProcessRunner.stream("/bin/bash", ["-c", script]) {
            switch chunk {
            case .stdout(let text), .stderr(let text):
                output += text
                await responder.observe(text)
            case .exit(let code): status = code
            }
        }
        return (status, output)
    }

    /// The bug: two queued jobs with identical labels, whose commits define
    /// different images, and GitHub hands the first one's runner the second.
    @Test(
        "a job handed a runner built from another commit's image never starts", .enabled(if: hostNode != nil))
    func refusesSwappedJob() async throws {
        try await withBuilder { builder in
            let check = builder.check(for: image, commit: "aaa")
            let swapped = try await runHook(check: check, commit: "bbb", runID: 200)
            #expect(swapped.status != 0)
            #expect(swapped.output.contains("::error title=Wrong image for this job::"))
            #expect(swapped.output.contains("different version of .sapling/images/ci"))
        }
    }

    @Test("a swap between commits that define the same image is let through", .enabled(if: hostNode != nil))
    func admitsSameImage() async throws {
        try await withBuilder { builder in
            let check = builder.check(for: image, commit: "aaa")
            let result = try await runHook(check: check, commit: "ccc", runID: 300)
            #expect(result.status == 0)
        }
    }

    /// The usual case must not depend on the host answering at all.
    @Test("a job for the runner's own commit starts without asking", .enabled(if: hostNode != nil))
    func ownCommitNeedsNoAnswer() async throws {
        let check = ImageCheck(image: image, commit: "aaa") { _ in "should not have been asked" }
        #expect(try await runHook(check: check, commit: "aaa", runID: 100).status == 0)

        // A pull request's GITHUB_SHA is a merge commit; its head is what counts.
        let payload = #"{"pull_request":{"head":{"sha":"aaa","repo":{"full_name":"acme/widgets"}}}}"#
        let pull = try await runHook(
            check: check, event: "pull_request", payload: payload, commit: "merge", runID: 100)
        #expect(pull.status == 0)
        let target = try await runHook(
            check: check, event: "pull_request_target", payload: payload, commit: "aaa", runID: 100)
        #expect(target.status != 0)
    }

    @Test("a commit without the image, or one GitHub cannot name, is refused")
    func refusesWhatItCannotConfirm() async throws {
        try await withBuilder { builder in
            #expect(await builder.refusal(runID: 400, image: image, retryDelay: .zero) != nil)
            let unknown = await builder.refusal(runID: 999, image: image, retryDelay: .zero)
            #expect(unknown?.contains("could not check") == true)
        }
    }

    @Test("the question is read only once its whole line has arrived")
    func parsesQuestion() {
        #expect(ImageCheck.runID(in: "noise\n\(ImageCheck.marker)1234\n") == 1234)
        #expect(ImageCheck.runID(in: "\(ImageCheck.marker)12") == nil)
        #expect(ImageCheck.runID(in: "Listening for Jobs\n") == nil)
    }
}
