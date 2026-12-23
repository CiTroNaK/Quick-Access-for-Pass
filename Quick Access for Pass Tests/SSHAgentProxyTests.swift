import Testing
import Foundation
import os
@testable import Quick_Access_for_Pass

// MARK: - Test Helpers

/// A minimal socket client that connects to a Unix socket, sends data, and reads a response.
private final class TestSocketClient: @unchecked Sendable {
    let path: String
    private var fd: Int32 = -1

    init(path: String) {
        self.path = path
    }

    func connect() throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHAgentError.connectionFailed }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = memcpy(ptr, cstr, min(path.utf8.count, 104))
            }
        }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            fd = -1
            throw SSHAgentError.connectionFailed
        }
    }

    func send(_ data: Data) {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        handle.write(data)
    }

    func readMessage(
        readObservation: (@Sendable (SSHAgentMessage.ReadObservation) -> Void)? = nil
    ) throws -> SSHAgentMessage {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try SSHAgentMessage.read(from: handle, readObservation: readObservation)
    }

    func disconnect() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }
}

/// Owned by one finite denied-sign fixture. No lock spans callbacks or I/O.
/// Snapshot time is host observation time, not a kernel/native event timestamp.
nonisolated private final class SSHDeniedTrace: Sendable {
    nonisolated enum Stage: Sendable {
        case clientConnected, requestSent, responseReadStarted, responseReadCompleted
        case clientDisconnect, testThrew
    }
    nonisolated enum Event: Sendable {
        case proxy(SSHAgentProxy.LifecycleTesting.Event)
        case clientResponseRead(SSHAgentMessage.ReadObservation)
        case fixture(Stage)
    }
    nonisolated struct Entry: Sendable {
        let relativeNanoseconds: UInt64
        let event: Event
    }
    nonisolated struct State: Sendable {
        var entries: [Entry] = []
        var dropped = 0
    }
    private let start = DispatchTime.now().uptimeNanoseconds
    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ event: Event) {
        let entry = Entry(relativeNanoseconds: DispatchTime.now().uptimeNanoseconds - start, event: event)
        state.withLock { state in
            guard state.entries.count < 64 else { state.dropped += 1; return }
            state.entries.append(entry)
        }
    }

    func snapshot() -> String {
        let snapshot = state.withLock { $0 }
        let entries = snapshot.entries.enumerated().map { index, entry in
            "\(index):\(entry.relativeNanoseconds)ns:\(entry.event)"
        }.joined(separator: ";")
        return "dropped=\(snapshot.dropped);host-observations=[\(entries)]"
    }
}

// MARK: - Tests

private func signRequestPayload(keyBlob: Data = Data([0x00, 0x01, 0x02, 0x03]), data: Data = Data([0xAA, 0xBB])) -> Data {
    var writer = SSHWireWriter()
    writer.appendString([UInt8](keyBlob))
    writer.appendString([UInt8](data))
    writer.appendUInt32(0)
    return Data(writer.bytes)
}

@Suite("SSHAgentProxy Tests")
struct SSHAgentProxyTests {

    // MARK: - Start and Stop

    @Test("proxy starts and stops cleanly")
    func startAndStop() async throws {
        let socketPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"

        let proxy = SSHAgentProxy(
            listenPath: socketPath,
            responder: { _ in SSHAgentMessage(type: .failure, payload: Data()) },
            authorizationHandler: { _, _ in .allow }
        )

        try await proxy.start()

        #expect(FileManager.default.fileExists(atPath: socketPath))

        await proxy.stop()

        #expect(FileManager.default.fileExists(atPath: socketPath) == false)
    }

    // MARK: - Request Identities

    @Test("request identities is answered by the responder without authorization")
    func requestIdentities() async throws {
        let proxyPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let authorizations = OSAllocatedUnfairLock(initialState: 0)

        var writer = SSHWireWriter()
        writer.appendUInt32(1)
        writer.appendString([0x01, 0x02])
        writer.appendString("Synthetic key")
        let answer = SSHAgentMessage(type: .identitiesAnswer, payload: Data(writer.bytes))

        let proxy = SSHAgentProxy(
            listenPath: proxyPath,
            responder: { request in
                request.type == .requestIdentities ? answer : SSHAgentMessage(type: .failure, payload: Data())
            },
            authorizationHandler: { _, _ in
                authorizations.withLock { $0 += 1 }
                return .allow
            }
        )
        try await proxy.start()

        do {
            let client = TestSocketClient(path: proxyPath)
            try client.connect()
            defer { client.disconnect() }

            client.send(SSHAgentMessage(type: .requestIdentities, payload: Data()).serialize())

            let response = try client.readMessage()
            let identities = try response.parseIdentities()
            #expect(identities == [SSHAgentIdentity(keyBlob: Data([0x01, 0x02]), comment: "Synthetic key")])
            #expect(authorizations.withLock { $0 } == 0)
        } catch {
            await proxy.stop()
            throw error
        }
        await proxy.stop()
    }

    // MARK: - Sign Request Denied

    @Test("sign request denied returns failure and never reaches the responder")
    func signRequestDenied() async throws {
        let proxyPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let trace = SSHDeniedTrace()
        let responses = OSAllocatedUnfairLock(initialState: 0)
        // One bounded metadata snapshot, including a visible dropped counter.
        defer { print("SSH_DENIED_DIAGNOSTICS \(trace.snapshot())") }

        let proxy = SSHAgentProxy(
            listenPath: proxyPath,
            responder: { _ in
                responses.withLock { $0 += 1 }
                return SSHAgentMessage(type: .signResponse, payload: Data())
            },
            authorizationHandler: { _, _ in .deny },
            lifecycleTesting: .init(observe: { trace.record(.proxy($0)) })
        )
        try await proxy.start()

        do {
            let client = TestSocketClient(path: proxyPath)
            try client.connect()
            trace.record(.fixture(.clientConnected))
            defer {
                trace.record(.fixture(.clientDisconnect))
                client.disconnect()
            }

            client.send(SSHAgentMessage(type: .signRequest, payload: signRequestPayload()).serialize())
            trace.record(.fixture(.requestSent))
            trace.record(.fixture(.responseReadStarted))
            let response = try client.readMessage(readObservation: { trace.record(.clientResponseRead($0)) })
            trace.record(.fixture(.responseReadCompleted))
            #expect(response.type == .failure)
            #expect(responses.withLock { $0 } == 0)
        } catch {
            trace.record(.fixture(.testThrew))
            await proxy.stop()
            throw error
        }
        await proxy.stop()
    }

    @Test("an allowed sign request returns the responder's signature unchanged")
    func signRequestAllowed() async throws {
        let proxyPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"

        var writer = SSHWireWriter()
        writer.appendString([0xDE, 0xAD, 0xBE, 0xEF])
        let signaturePayload = Data(writer.bytes)
        let receivedKeyBlobs = OSAllocatedUnfairLock(initialState: [Data]())

        let proxy = SSHAgentProxy(
            listenPath: proxyPath,
            responder: { request in
                request.type == .signRequest
                    ? SSHAgentMessage(type: .signResponse, payload: signaturePayload)
                    : SSHAgentMessage(type: .failure, payload: Data())
            },
            authorizationHandler: { keyBlob, _ in
                receivedKeyBlobs.withLock { $0.append(keyBlob) }
                return .allow
            }
        )
        try await proxy.start()

        do {
            let client = TestSocketClient(path: proxyPath)
            try client.connect()
            defer { client.disconnect() }

            client.send(SSHAgentMessage(type: .signRequest, payload: signRequestPayload()).serialize())

            let response = try client.readMessage()
            #expect(response.type == .signResponse)
            #expect(response.payload == signaturePayload)
            #expect(receivedKeyBlobs.withLock { $0 } == [Data([0x00, 0x01, 0x02, 0x03])])
        } catch {
            await proxy.stop()
            throw error
        }
        await proxy.stop()
    }

    // MARK: - Bounded waits

    @Test("a responder that outlives its timeout is cancelled and the client gets a failure",
          .timeLimit(.minutes(1)))
    func responderTimeoutCancelsResponder() async throws {
        let proxyPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let probe = CancellationProbe()
        let proxy = SSHAgentProxy(
            listenPath: proxyPath,
            responder: { _ in
                await probe.waitUntilCancelled()
                return SSHAgentMessage(type: .identitiesAnswer, payload: Data([0, 0, 0, 0]))
            },
            authorizationHandler: { _, _ in .allow },
            lifecycleTesting: .init(observe: { _ in }, responseTimeout: .milliseconds(50))
        )
        try await proxy.start()

        do {
            let client = TestSocketClient(path: proxyPath)
            try client.connect()
            defer { client.disconnect() }

            client.send(SSHAgentMessage(type: .requestIdentities, payload: Data()).serialize())
            let response = try client.readMessage()
            #expect(response.type == .failure)
            await probe.cancelled()
        } catch {
            await proxy.stop()
            throw error
        }
        await proxy.stop()
    }

    @Test("an authorization that outlives its timeout is cancelled, denied, and never reaches the responder",
          .timeLimit(.minutes(1)))
    func authorizationTimeoutCancelsHandler() async throws {
        let proxyPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let probe = CancellationProbe()
        let responses = OSAllocatedUnfairLock(initialState: 0)
        let proxy = SSHAgentProxy(
            listenPath: proxyPath,
            responder: { _ in
                responses.withLock { $0 += 1 }
                return SSHAgentMessage(type: .signResponse, payload: Data())
            },
            authorizationHandler: { _, _ in
                await probe.waitUntilCancelled()
                return .allow
            },
            lifecycleTesting: .init(observe: { _ in }, authorizationTimeout: .milliseconds(50))
        )
        try await proxy.start()

        do {
            let client = TestSocketClient(path: proxyPath)
            try client.connect()
            defer { client.disconnect() }

            client.send(SSHAgentMessage(type: .signRequest, payload: signRequestPayload()).serialize())
            let response = try client.readMessage()
            #expect(response.type == .failure)
            await probe.cancelled()
            #expect(responses.withLock { $0 } == 0)
        } catch {
            await proxy.stop()
            throw error
        }
        await proxy.stop()
    }
}

/// Lets a fake handler wait until its task is cancelled, and a test wait for that cancellation.
nonisolated private final class CancellationProbe: Sendable {
    private let (released, releaseContinuation) = AsyncStream<Void>.makeStream()
    private let (observed, observedContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    /// Returns only once the calling task is cancelled.
    func waitUntilCancelled() async {
        await withTaskCancellationHandler {
            for await _ in released {}
        } onCancel: {
            observedContinuation.yield()
            releaseContinuation.finish()
        }
    }

    /// Returns once a waiter has been cancelled.
    func cancelled() async {
        for await _ in observed { return }
    }
}
