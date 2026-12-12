import Citadel
import LoggingDomain
import NIOCore
import NIOPosix
import struct os.OSAllocatedUnfairLock
import SSHDomain

public final class CitadelSSHClient: SSHDomain.SSHClient {
    private let logger: Logger
    private let port: Int
    private let handshakeTimeout: TimeAmount

    public convenience init(logger: Logger) {
        self.init(logger: logger, port: 22, handshakeTimeout: .seconds(30))
    }

    init(logger: Logger, port: Int, handshakeTimeout: TimeAmount) {
        self.logger = logger
        self.port = port
        self.handshakeTimeout = handshakeTimeout
    }

    public func connect(host: String, username: String, password: String) async throws -> some SSHConnection {
        try Task.checkCancellation()
        // A hostname can produce multiple connection attempts. Retain each channel
        // until authentication completes so cancellation can interrupt TCP too.
        let pending = OSAllocatedUnfairLock<[Channel]?>(initialState: [])
        return try await withTaskCancellationHandler {
            let channel = try await openChannel(host: host, pending: pending)
            let timer = channel.eventLoop.scheduleTask(in: handshakeTimeout) {
                SSHHandshakeGate.abort(channel, error: SSHHandshakeError.timedOut)
            }
            defer { timer.cancel() }
            do {
                try Task.checkCancellation()
                let client = try await Citadel.SSHClient.connect(
                    on: channel,
                    authenticationMethod: .passwordBased(username: username, password: password),
                    hostKeyValidator: .acceptAnything()
                )
                try await channel.pipeline.removeHandler(name: SSHHandshakeGate.name).get()
                try Task.checkCancellation()
                return CitadelSSHConnection(client: client, logger: logger)
            } catch {
                try? await channel.close()
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            let channels = pending.withLock { pending in
                defer { pending = nil }
                return pending ?? []
            }
            for channel in channels {
                channel.eventLoop.execute {
                    SSHHandshakeGate.abort(channel, error: CancellationError())
                }
            }
        }
    }

    private func openChannel(host: String, pending: OSAllocatedUnfairLock<[Channel]?>) async throws -> Channel {
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(8))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { channel in
                let cancelled = pending.withLock { channels in
                    channels?.append(channel)
                    return channels == nil
                }
                if cancelled { return channel.eventLoop.makeFailedFuture(CancellationError()) }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(SSHHandshakeGate(), name: SSHHandshakeGate.name)
                }
            }
        do {
            return try await bootstrap.connect(host: host, port: port).get()
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}
