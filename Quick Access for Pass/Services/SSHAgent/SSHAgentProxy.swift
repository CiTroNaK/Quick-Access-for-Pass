import Foundation
import os

nonisolated enum SSHAuthorizationResult: Sendable {
    case allow
    case deny
}

typealias SSHAuthorizationHandler = @Sendable (Data, VerifiedConnection) async -> SSHAuthorizationResult
/// Answers one already-authorized agent request in-process (see `SSHAgentResponder`).
typealias SSHAgentRequestResponder = @Sendable (SSHAgentMessage) async -> SSHAgentMessage

nonisolated struct SSHAgentProxyLifecycleTesting: Sendable {
    nonisolated enum CloseReason: Sendable {
        case peerUnavailable, clientReadFailed, clientWriteFailed
    }
    nonisolated enum Event: Sendable {
        case accepted, verificationCompleted(peerAvailable: Bool), clientLoopEntered
        case clientRequestRead(SSHAgentMessage.ReadObservation), responseFinished(timedOut: Bool)
        case clientReadCompleted(isSignRequest: Bool), clientReadFailed
        case authorizationEntered, authorizationCompleted(allowed: Bool), authorizationWaitFinished(timedOut: Bool)
        case denialWriteFinished(succeeded: Bool), stopRequested, closed(CloseReason)
    }
    let observe: @Sendable (Event) -> Void
    /// Bound on waiting for a sign request's authorization; tests shorten it.
    var authorizationTimeout: DispatchTimeInterval = SSHAgentProxy.authorizationTimeout
    /// Bound on waiting for an in-process response; tests shorten it.
    var responseTimeout: DispatchTimeInterval = SSHAgentProxy.responseTimeout
}

actor SSHAgentProxy {
    /// Nil in production. Events describe boundaries, not peer identities,
    /// payloads, descriptor values or arbitrary error-associated text.
    typealias LifecycleTesting = SSHAgentProxyLifecycleTesting

    private struct AcceptContext {
        let verifier: @Sendable (Int32) -> VerifiedConnection
        let responder: SSHAgentRequestResponder
        let authorizationHandler: SSHAuthorizationHandler
        let activeClientFDs: OSAllocatedUnfairLock<Set<Int32>>
        let lifecycleTesting: LifecycleTesting?
    }

    private let listenPath: String
    private let responder: SSHAgentRequestResponder
    private let authorizationHandler: SSHAuthorizationHandler
    private let verifier: @Sendable (Int32) -> VerifiedConnection
    private let lifecycleTesting: LifecycleTesting?
    private nonisolated let activeClientFDs = OSAllocatedUnfairLock(initialState: Set<Int32>())
    private var serverFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(
        listenPath: String,
        responder: @escaping SSHAgentRequestResponder,
        authorizationHandler: @escaping SSHAuthorizationHandler,
        verifier: @escaping @Sendable (Int32) -> VerifiedConnection = PeerVerifier.verify,
        lifecycleTesting: LifecycleTesting? = nil
    ) {
        self.listenPath = listenPath
        self.responder = responder
        self.authorizationHandler = authorizationHandler
        self.verifier = verifier
        self.lifecycleTesting = lifecycleTesting
    }

    func start() throws {
        guard listenPath.utf8.count < SSHAgentConstants.maxSocketPathLength else {
            throw SSHAgentError.socketPathTooLong(listenPath)
        }

        let fd = try createListeningSocket()
        serverFd = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        let acceptContext = AcceptContext(
            verifier: verifier,
            responder: responder,
            authorizationHandler: authorizationHandler,
            activeClientFDs: activeClientFDs,
            lifecycleTesting: lifecycleTesting
        )

        source.setEventHandler {
            Self.handleAcceptedClient(serverFD: fd, context: acceptContext)
        }
        source.setCancelHandler {}
        source.resume()
        acceptSource = source
    }

    func stop() {
        lifecycleTesting?.observe(.stopRequested)
        if let source = acceptSource {
            source.cancel()
            acceptSource = nil
            close(serverFd)
            serverFd = -1
        } else if serverFd >= 0 {
            close(serverFd)
            serverFd = -1
        }

        activeClientFDs.withLock { fds in
            for fd in fds {
                Darwin.shutdown(fd, SHUT_RDWR)
            }
            fds.removeAll()
        }

        unlink(listenPath)
    }

    private func createListeningSocket() throws -> Int32 {
        let dirPath = (listenPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dirPath,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        unlink(listenPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHAgentError.socketBindFailed
        }

        var addr = SSHAgentConstants.makeUnixAddr(path: listenPath)
        let previousUmask = umask(0o077)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousUmask)

        guard bindResult == 0 else {
            close(fd)
            throw SSHAgentError.socketBindFailed
        }
        guard listen(fd, 16) == 0 else {
            close(fd)
            unlink(listenPath)
            throw SSHAgentError.socketBindFailed
        }
        guard chmod(listenPath, 0o600) == 0 else {
            close(fd)
            unlink(listenPath)
            throw SSHAgentError.socketBindFailed
        }
        return fd
    }

    private static func handleAcceptedClient(
        serverFD: Int32,
        context: AcceptContext
    ) {
        let clientFd = accept(serverFD, nil, nil)
        guard clientFd >= 0 else { return }

        context.lifecycleTesting?.observe(.accepted)
        _ = context.activeClientFDs.withLock { $0.insert(clientFd) }
        let connection = context.verifier(clientFd)
        context.lifecycleTesting?.observe(.verificationCompleted(peerAvailable: connection.pid != 0))
        guard connection.pid != 0 else {
            AppLogger.sshProxy.warning(
                "Rejecting connection: failed to extract peer identity from fd \(clientFd, privacy: .public)"
            )
            _ = context.activeClientFDs.withLock { $0.remove(clientFd) }
            close(clientFd)
            context.lifecycleTesting?.observe(.closed(.peerUnavailable))
            return
        }

        Task.detached { [activeClientFDs = context.activeClientFDs] in
            await Self.handleClient(
                connection: connection,
                responder: context.responder,
                authorizationHandler: context.authorizationHandler,
                lifecycleTesting: context.lifecycleTesting
            )
            _ = activeClientFDs.withLock { $0.remove(connection.fd) }
        }
    }

    private static func handleClient(
        connection: VerifiedConnection,
        responder: @escaping SSHAgentRequestResponder,
        authorizationHandler: @escaping SSHAuthorizationHandler,
        lifecycleTesting: LifecycleTesting?
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                Self.runClientLoop(
                    connection: connection,
                    context: ClientLoopContext(
                        responder: responder, authorizationHandler: authorizationHandler,
                        lifecycleTesting: lifecycleTesting
                    ),
                    completion: { continuation.resume() }
                )
            }
        }
    }

}

private extension SSHAgentProxy {
    struct ClientLoopContext: Sendable {
        let responder: SSHAgentRequestResponder
        let authorizationHandler: SSHAuthorizationHandler
        let lifecycleTesting: LifecycleTesting?
    }

    /// Bounds waiting for the user to authorize a sign request.
    nonisolated static let authorizationTimeout: DispatchTimeInterval = .seconds(60)

    /// Bounds one in-process response. Signing may read the key through Pass CLI, whose own
    /// timeout is shorter; this only guarantees the client is never left waiting.
    nonisolated static let responseTimeout: DispatchTimeInterval = .seconds(90)

    /// Runs `operation` on a detached task and waits for it on this blocking client thread.
    /// On timeout the task is cancelled, `fallback` is returned, and a late result is discarded.
    static func awaitBlocking<Value: Sendable>(
        timeout: DispatchTimeInterval, fallback: Value, operation: @escaping @Sendable () async -> Value
    ) -> (value: Value, timedOut: Bool) {
        let semaphore = DispatchSemaphore(value: 0)
        let box = FinalizableBox<Value>(initial: fallback)
        let task = Task.detached { @Sendable in
            box.setIfNotFinalized(await operation())
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            return (box.finalize(fallback), true)
        }
        return (box.value, false)
    }

    // swiftlint:disable:next function_body_length
    private static func runClientLoop(
        connection: VerifiedConnection,
        context: ClientLoopContext,
        completion: @escaping @Sendable () -> Void
    ) {
        let authorizationHandler = context.authorizationHandler
        let responder = context.responder
        let lifecycleTesting = context.lifecycleTesting
        var closeReason: LifecycleTesting.CloseReason = .clientReadFailed
        defer {
            close(connection.fd)
            lifecycleTesting?.observe(.closed(closeReason))
            completion()
        }
        lifecycleTesting?.observe(.clientLoopEntered)
        let readObservation: (@Sendable (SSHAgentMessage.ReadObservation) -> Void)?
        if let lifecycleTesting {
            readObservation = { event in lifecycleTesting.observe(.clientRequestRead(event)) }
        } else {
            readObservation = nil
        }

        let pid = connection.pid
        let clientHandle = FileHandle(fileDescriptor: connection.fd, closeOnDealloc: false)

        while true {
            let message: SSHAgentMessage
            do {
                message = try SSHAgentMessage.read(from: clientHandle, readObservation: readObservation)
                lifecycleTesting?.observe(.clientReadCompleted(isSignRequest: message.type == .signRequest))
            } catch {
                closeReason = .clientReadFailed
                lifecycleTesting?.observe(.clientReadFailed)
                AppLogger.sshProxy.debug("client closed or read failed pid=\(pid, privacy: .public)")
                break
            }

            if message.type == .signRequest {
                let keyBlob = message.keyBlob ?? Data()
                let (result, timedOut) = awaitBlocking(
                    timeout: lifecycleTesting?.authorizationTimeout ?? authorizationTimeout,
                    fallback: SSHAuthorizationResult.deny
                ) {
                    lifecycleTesting?.observe(.authorizationEntered)
                    let outcome = await authorizationHandler(keyBlob, connection)
                    if case .allow = outcome {
                        lifecycleTesting?.observe(.authorizationCompleted(allowed: true))
                    } else {
                        lifecycleTesting?.observe(.authorizationCompleted(allowed: false))
                    }
                    return outcome
                }
                lifecycleTesting?.observe(.authorizationWaitFinished(timedOut: timedOut))

                if case .deny = result {
                    do {
                        try clientHandle.writeAll(SSHAgentMessage.failureResponse())
                        lifecycleTesting?.observe(.denialWriteFinished(succeeded: true))
                    } catch {
                        // Preserve the original swallowed write error/continue.
                        lifecycleTesting?.observe(.denialWriteFinished(succeeded: false))
                    }
                    continue
                }
            }

            let (response, timedOut) = awaitBlocking(
                timeout: lifecycleTesting?.responseTimeout ?? responseTimeout,
                fallback: SSHAgentMessage(type: .failure, payload: Data())
            ) {
                await responder(message)
            }
            lifecycleTesting?.observe(.responseFinished(timedOut: timedOut))

            do {
                try clientHandle.writeAll(response.serialize())
            } catch {
                closeReason = .clientWriteFailed
                break
            }
        }
    }
}
