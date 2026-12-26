import Foundation
import SaplingAgent
import SaplingCore

/// Keeps a cache proxy listening on every bridge gateway the host has had.
///
/// There are routinely two bridges, one for containers and one for VMs, and
/// each comes and goes with the jobs on it. So: watch the bridge table and run
/// one listener per gateway. Bound to the gateways rather than `0.0.0.0`
/// deliberately — the egress filter permits jobs exactly one private address
/// each, and binding wider would put this cache on the LAN and the tailnet too.
///
/// A listener outlives its bridge. The socket works again as soon as the
/// address returns, whereas a new one takes up to a poll to appear, and a
/// container probes for the cache once, as it starts.
public actor CacheProxySupervisor {
    private let poll: Duration
    private let gateways: @Sendable () async throws -> Set<String>
    private let serve: @Sendable (String) async throws -> Void
    private var listeners: [String: Task<Void, Never>] = [:]
    /// Gateways whose last listener failed, so a retry that keeps failing is
    /// logged once rather than on every poll.
    private var failing: Set<String> = []

    /// Creates a supervisor.
    /// - Parameters:
    ///   - config: Cache settings, including the port to listen on.
    ///   - poll: How often to re-read the host's bridges. Short, because a
    ///     macOS VM boots in about eight seconds and probes for the cache
    ///     immediately. Reading the bridge table is one `ifconfig`.
    public init(config: CacheConfig, poll: Duration = .seconds(3)) {
        self.init(
            poll: poll,
            gateways: { Set(try await BridgeTable.current().map(\.address)) },
            serve: { try await CacheProxyServer(config: config).run(bindAddress: $0) }
        )
    }

    init(
        poll: Duration,
        gateways: @escaping @Sendable () async throws -> Set<String>,
        serve: @escaping @Sendable (String) async throws -> Void
    ) {
        self.poll = poll
        self.gateways = gateways
        self.serve = serve
    }

    /// Track the host's bridges until cancelled.
    public func run() async {
        defer { stopAll() }
        while !Task.isCancelled {
            for gateway in (try? await gateways()) ?? [] where listeners[gateway] == nil {
                listeners[gateway] = listen(on: gateway)
            }
            try? await Task.sleep(for: poll)
        }
    }

    /// Serve on one gateway until that listener fails or is cancelled.
    private func listen(on gateway: String) -> Task<Void, Never> {
        let serve = self.serve
        return Task.detached {
            do {
                try await serve(gateway)
                await self.ended(gateway, error: nil)
            } catch {
                await self.ended(gateway, error: error)
            }
        }
    }

    /// Forget a finished listener, so the next poll starts another.
    private func ended(_ gateway: String, error: (any Error)?) {
        listeners[gateway] = nil
        guard let error, !(error is CancellationError) else {
            failing.remove(gateway)
            return
        }
        if failing.insert(gateway).inserted {
            Log.warn("cache proxy on \(gateway) stopped, retrying: \(error)")
        }
    }

    private func stopAll() {
        for listener in listeners.values { listener.cancel() }
        listeners.removeAll()
    }
}
