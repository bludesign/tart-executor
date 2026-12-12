import Darwin
import LoggingDomain
import NIOCore
import NIOPosix
import NIOSSH
import struct os.OSAllocatedUnfairLock
@testable import SSHData
import SSHDomain
import XCTest

final class CitadelSSHClientTests: XCTestCase {
    func testReadCommandOutputExcludesStderr() async throws {
        let observer = ConnectionObserver()
        let server = try await listenForAuthentication(observer: observer)
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .seconds(3))
        let connection = try await client.connect(host: "127.0.0.1", username: "local", password: "test")
        let stdout = try await connection.readCommandOutput("test-streams")
        try await connection.close()
        XCTAssertEqual(stdout, "stdout")
    }

    func testAuthenticatedConnectionOutlivesHandshakeTimeout() async throws {
        let observer = ConnectionObserver()
        let server = try await listenForAuthentication(observer: observer)
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .seconds(1))
        let connection = try await client.connect(host: "127.0.0.1", username: "local", password: "test")
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(observer.snapshot.closed, 0)
        try await connection.close()
        try await waitUntil { observer.snapshot.closed == 1 }
    }

    func testRejectedAuthenticationClosesChannelPromptly() async throws {
        let observer = ConnectionObserver()
        let server = try await listenForAuthentication(observer: observer)
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .seconds(3))
        do {
            let connection = try await client.connect(host: "127.0.0.1", username: "local", password: "invalid")
            try await connection.close()
            XCTFail("Unexpected authentication")
        } catch {
            XCTAssertFalse(error is SSHHandshakeError)
        }
        try await waitUntil { observer.snapshot.closed == 1 }
    }

    private func listenForAuthentication(observer: ConnectionObserver) async throws -> Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.closeFuture.whenComplete { _ in observer.state.withLock { $0.closed += 1 } }
                return channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHServerConfiguration(
                        hostKeys: [.init(ed25519Key: .init())],
                        userAuthDelegate: LoopbackAuthentication()
                    )
                    let ssh = NIOSSHHandler(role: .server(configuration), allocator: channel.allocator) { child, _ in
                        child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(FixedOutputHandler())
                        }
                    }
                    try channel.pipeline.syncOperations.addHandler(ssh)
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    func testStalledPeerTimesOutBeforeAndAfterSendingAnImmediateBanner() async throws {
        for sendBanner in [false, true] {
            let observer = ConnectionObserver()
            let server = try await listen(observer: observer, sendBanner: sendBanner)
            defer { server.close(promise: nil) }
            let port = try XCTUnwrap(server.localAddress?.port)
            let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .milliseconds(250))
            let began = ContinuousClock.now
            try await expectTimeout(client)
            XCTAssertLessThan(began.duration(to: .now), .seconds(2))
            try await waitUntil { observer.snapshot.closed == 1 }
            XCTAssertEqual(observer.snapshot.sawKeyExchange, sendBanner)
        }
    }

    func testCitadelLoginDeadlineReportsHandshakeTimeoutAndClosesChannel() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TART_EXECUTOR_INTEGRATION_TESTS"] == "1")
        let observer = ConnectionObserver()
        // Keep the peer open past Citadel's 10-second deadline but close it before our outer timer.
        let server = try await listen(observer: observer, sendBanner: true, peerLifetime: .seconds(15))
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .seconds(30))
        try await expectTimeout(client)
        try await waitUntil { observer.snapshot.closed == 1 }
        XCTAssertTrue(observer.snapshot.sawKeyExchange)
    }

    func testCancellationInterruptsStalledAuthenticationAndClosesChannel() async throws {
        let observer = ConnectionObserver()
        let server = try await listen(observer: observer, sendBanner: true)
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .seconds(30))
        let attempt = Task {
            _ = try await client.connect(host: "127.0.0.1", username: "unused", password: "unused")
        }
        try await waitUntil { observer.snapshot.sawKeyExchange }
        let began = ContinuousClock.now
        attempt.cancel()
        do {
            try await attempt.value
            XCTFail("Unexpected authentication")
        } catch is CancellationError {}
        try await waitUntil { observer.snapshot.closed == 1 }
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
    }

    func testRepeatedTimeoutsReleaseSocketsAndReuseThreads() async throws {
        let observer = ConnectionObserver()
        let server = try await listen(observer: observer, sendBanner: false)
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = CitadelSSHClient(logger: SilentLogger(), port: port, handshakeTimeout: .milliseconds(20))
        try await expectTimeout(client)
        try await waitUntil { observer.snapshot.closed == 1 }
        let before = try nioThreadCount()
        XCTAssertGreaterThan(before, 0)
        let open = descriptorCount()
        for _ in 0..<100 {
            try await expectTimeout(client)
        }
        try await waitUntil { observer.snapshot.closed == 101 }
        XCTAssertEqual(try nioThreadCount(), before)
        XCTAssertLessThanOrEqual(descriptorCount(), open + 2)
    }

    private func expectTimeout(_ client: CitadelSSHClient) async throws {
        do {
            _ = try await client.connect(host: "127.0.0.1", username: "unused", password: "unused")
            XCTFail("Unexpected authentication")
        } catch SSHHandshakeError.timedOut {}
    }

    private func listen(observer: ConnectionObserver, sendBanner: Bool, peerLifetime: TimeAmount = .seconds(3)) async throws -> Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(StalledPeer(observer: observer, sendBanner: sendBanner, lifetime: peerLifetime))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !predicate() {
            guard ContinuousClock.now < deadline else { return XCTFail("Expected loopback event") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func descriptorCount() -> Int {
        (0..<1_024).filter { fcntl(Int32($0), F_GETFD) >= 0 }.count
    }

    private func nioThreadCount() throws -> Int {
        var result: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        XCTAssertEqual(task_threads(mach_task_self_, &result, &count), KERN_SUCCESS)
        let threads = try XCTUnwrap(result)
        defer {
            let bytes = Int(count) * MemoryLayout<thread_t>.stride
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), vm_size_t(bytes))
        }
        return (0..<Int(count)).filter { index in
            let thread = threads[index]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            guard let handle = pthread_from_mach_thread_np(thread) else { return false }
            var name = [CChar](repeating: 0, count: 128)
            guard pthread_getname_np(handle, &name, name.count) == 0 else { return false }
            let bytes = name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:))
            return String(bytes: bytes, encoding: .utf8)?.lowercased().contains("nio") == true
        }.count
    }
}

private struct LoopbackAuthentication: NIOSSHServerUserAuthenticationDelegate {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        guard request.username == "local", case .password(.init(password: "test")) = request.request else {
            return responsePromise.succeed(.failure)
        }
        responsePromise.succeed(.success)
    }
}

private final class ConnectionObserver: Sendable {
    struct State {
        var closed = 0
        var sawKeyExchange = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    var snapshot: State { state.withLock { $0 } }
}

/// A loopback-only TCP peer. It can send a banner but never negotiates credentials.
private final class StalledPeer: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let observer: ConnectionObserver
    private let sendBanner: Bool
    private let lifetime: TimeAmount
    private var input = ByteBuffer()

    init(observer: ConnectionObserver, sendBanner: Bool, lifetime: TimeAmount) {
        self.observer = observer
        self.sendBanner = sendBanner
        self.lifetime = lifetime
    }

    func channelActive(context: ChannelHandlerContext) {
        if sendBanner {
            let banner = ByteBuffer(string: "SSH-2.0-LoopbackTest\r\n")
            context.writeAndFlush(wrapOutboundOut(banner), promise: nil)
        }
        let channel = context.channel
        // A regression should fail the test rather than hanging the test process.
        let expiry = channel.eventLoop.scheduleTask(in: lifetime) { channel.close(promise: nil) }
        channel.closeFuture.whenComplete { _ in expiry.cancel() }
    }

    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        input.writeBuffer(&buffer)
        // The binary key exchange after the client's identification proves it
        // received the server banner even when sent immediately at accept time.
        if let newline = input.readableBytesView.firstIndex(of: 10), newline + 1 < input.writerIndex {
            observer.state.withLock { $0.sawKeyExchange = true }
        }
    }

    func channelInactive(context _: ChannelHandlerContext) {
        observer.state.withLock { $0.closed += 1 }
    }
}

private final class FixedOutputHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let request = event as? SSHChannelRequestEvent.ExecRequest else {
            return context.fireUserInboundEventTriggered(event)
        }
        if request.wantReply { context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        let stderr = SSHChannelData(type: .stdErr, data: .byteBuffer(.init(string: "stderr")))
        let stdout = SSHChannelData(type: .channel, data: .byteBuffer(.init(string: "stdout")))
        context.write(wrapOutboundOut(stderr), promise: nil)
        context.writeAndFlush(wrapOutboundOut(stdout), promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
        context.close(promise: nil)
    }
}

private struct SilentLogger: Logger {
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
}
