import Foundation
import SaplingCore

/// Lets the job-started hook refuse a job whose commit defines a different
/// image than the one its runner is in.
///
/// A JIT runner takes any queued job its labels match, so a runner started for
/// one commit's `image:` job can be handed another's. Only the host can compare
/// the two, so the hook asks it — see `JobGate`.
struct ImageCheck: Sendable {
    /// The image this environment runs.
    let image: RunnerImageRef
    /// The commit it was resolved from; a job for this commit needs no asking.
    let commit: String
    /// Why a workflow run's job may not use this image, or `nil` if it may.
    let refusal: @Sendable (_ runID: Int64) async -> String?

    /// Guest directory the question and answer pass through.
    static let guestDirectory = "/tmp/sapling-image-check"

    /// Starts the line the guest prints to ask about a workflow run.
    static let marker = "sapling-image-check: run "

    /// Answer that admits the job; anything else is the reason to refuse it.
    static let admitted = "ok"

    /// The workflow run a chunk of guest output asks about, if it asks.
    static func runID(in text: String) -> Int64? {
        guard let range = text.range(of: marker) else { return nil }
        // Whole lines only: a chunk can end part-way through the number.
        guard let end = text[range.upperBound...].firstIndex(where: \.isNewline) else { return nil }
        return Int64(text[range.upperBound..<end])
    }

    /// Shell that writes `verdict` where the hook is waiting for it.
    ///
    /// Moved into place, so the hook never reads half an answer.
    static func answerArguments(verdict: String, directory: String = guestDirectory) -> [String] {
        [
            "/bin/sh", "-c", #"printf %s "$2" > "$1/verdict.tmp" && mv "$1/verdict.tmp" "$1/verdict""#,
            "sh", directory, verdict,
        ]
    }
}

extension RunnerImageBuilder {
    /// The check a runner started in `image`, built from `commit`, carries.
    func check(for image: RunnerImageRef, commit: String) -> ImageCheck {
        ImageCheck(image: image, commit: commit) {
            await refusal(runID: $0, image: image)
        }
    }

    /// How long to wait before asking GitHub again about a commit's image.
    static let checkRetryDelay: Duration = .seconds(5)

    /// Why a run's job must not use `image`, or `nil` if its commit defines
    /// exactly that image.
    ///
    /// Refuses when GitHub cannot be asked: running on an image nobody checked
    /// is the outcome this exists to rule out.
    func refusal(
        runID: Int64, image: RunnerImageRef, retryDelay: Duration = checkRetryDelay
    ) async -> String? {
        let directory = "\(config.imagesPath)/\(image.name)"
        var problem = "GitHub reported no commit for run \(runID)"
        for attempt in 1...4 {
            if attempt > 1 { try? await Task.sleep(for: retryDelay) }
            do {
                guard let commit = try await github.run(repo: image.repo, runID: runID).headSha else {
                    continue
                }
                let wanted = try await github.directoryTreeSHA(
                    repo: image.repo, path: directory, ref: commit)
                guard wanted != image.treeSHA else { return nil }
                return "this runner's image was built from a different version of \(directory) "
                    + "than the one in this job's commit \(commit.prefix(7))"
            } catch {
                problem = error.localizedDescription
            }
        }
        return "could not check that this runner's image matches the job's commit: \(problem)"
    }
}

/// Answers one container's image question, however often it is asked.
///
/// The guest repeats itself until it hears back, so a line split across two
/// chunks, or an answer that did not land, costs seconds rather than the job.
actor ImageCheckResponder {
    private let check: ImageCheck
    private let events: any EventSink
    private let send: @Sendable (_ verdict: String) async -> Bool
    private var answering = false

    init(
        check: ImageCheck, events: any EventSink,
        send: @escaping @Sendable (_ verdict: String) async -> Bool
    ) {
        self.check = check
        self.events = events
        self.send = send
    }

    /// Inspects one chunk of guest output, answering in the background if it
    /// carries the question.
    func observe(_ text: String) {
        guard !answering, let runID = ImageCheck.runID(in: text) else { return }
        answering = true
        Task { await answer(runID: runID) }
    }

    private func answer(runID: Int64) async {
        let refusal = await check.refusal(runID)
        if let refusal {
            await events.log("refusing the job from run \(runID) this runner was given: \(refusal)")
        }
        answering = await send(refusal ?? ImageCheck.admitted)
    }
}

extension ContainerProvider {
    /// Answers `check` for one container, or `nil` when there is nothing to check.
    static func imageCheckResponder(
        for check: ImageCheck?, container name: String, events: any EventSink
    ) -> ImageCheckResponder? {
        guard let check else { return nil }
        return ImageCheckResponder(check: check, events: events) { verdict in
            guard
                let command = try? await SessionCommand.invocation(
                    "container", ["exec", name] + ImageCheck.answerArguments(verdict: verdict)),
                let result = try? await ProcessRunner.run(
                    command.executable, command.arguments, timeout: .seconds(30))
            else { return false }
            return result.succeeded
        }
    }
}
