import Foundation
import Synchronization
import Testing

@testable import SaplingAPI
@testable import SaplingCore

@Suite("Cache proxy supervisor")
struct CacheProxySupervisorTests {
    private struct BindFailure: Error {}

    /// Runs a supervisor until `done` holds or five seconds pass.
    private func supervise(
        gateways: @escaping @Sendable () async throws -> Set<String>,
        serve: @escaping @Sendable (String) async throws -> Void,
        until done: @Sendable () -> Bool
    ) async throws {
        let supervisor = CacheProxySupervisor(
            poll: .milliseconds(5), gateways: gateways, serve: serve)
        let task = Task { await supervisor.run() }
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await task.value
    }

    @Test("retries a listener that failed")
    func retriesFailure() async throws {
        let attempts = Mutex(0)
        try await supervise(
            gateways: { ["192.0.2.1"] },
            serve: { _ in
                let attempt = attempts.withLock {
                    $0 += 1
                    return $0
                }
                if attempt < 3 { throw BindFailure() }
                try await Task.sleep(for: .seconds(60))
            },
            until: { attempts.withLock { $0 } >= 3 }
        )
        #expect(attempts.withLock { $0 } == 3)
    }

    @Test("keeps one listener per gateway while its bridge comes and goes")
    func keepsListener() async throws {
        let polls = Mutex(0)
        let started = Mutex<[String]>([])
        try await supervise(
            gateways: {
                let poll = polls.withLock {
                    $0 += 1
                    return $0
                }
                if poll % 3 == 0 { throw BindFailure() }
                return poll % 3 == 1 ? ["192.0.2.1", "192.0.2.2"] : []
            },
            serve: { gateway in
                started.withLock { $0.append(gateway) }
                try await Task.sleep(for: .seconds(60))
            },
            until: { polls.withLock { $0 } >= 12 }
        )
        #expect(started.withLock { $0.sorted() } == ["192.0.2.1", "192.0.2.2"])
    }

    @Test("a cancelled listener releases its port", .timeLimit(.minutes(1)))
    func cancelReleasesPort() async throws {
        var config = CacheConfig()
        config.port = try freePort()
        let server = CacheProxyServer(config: config)
        let port = config.port

        // Twice on one port: the second bind fails if the first still holds it.
        for _ in 0..<2 {
            let listener = Task { try await server.run(bindAddress: "127.0.0.1") }
            var served = false
            for _ in 0..<100 where !served {
                served = await isHealthy(port: port)
                if !served { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(served)
            listener.cancel()
            try await listener.value
            #expect(await isHealthy(port: port) == false)
        }
    }

    private func isHealthy(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(CacheConfig.healthPath)") else {
            return false
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let response = try? await session.data(from: url).1
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// A port the kernel just handed out, since the proxy takes its port from config.
    private func freePort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 ? getsockname(descriptor, $0, &length) : -1
            }
        }
        try #require(result == 0)
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
