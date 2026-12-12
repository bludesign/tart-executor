import Foundation
import NIOCore

enum SSHHandshakeError: LocalizedError {
    case timedOut

    var errorDescription: String? { "Timed out authenticating SSH connection" }
}

/// TCP opens with autoRead disabled. Citadel installs its SSH handler on the
/// already-active channel and immediately writes its identification. Only then
/// may the channel consume a server banner that arrived ahead of the client.
final class SSHHandshakeGate: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    static let name = "SSHHandshakeGate"
    private var reading = false

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
        guard !reading else { return }
        reading = true
        let channel = context.channel
        // Finish installing Citadel's authentication handler before reading bytes.
        context.eventLoop.execute {
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { error in
                Self.abort(channel, error: error)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // An early peer close must also resolve Citadel's authentication future.
        context.fireErrorCaught(ChannelError.eof)
        context.fireChannelInactive()
    }

    static func abort(_ channel: Channel, error: Error) {
        channel.pipeline.fireErrorCaught(error)
        channel.close(promise: nil)
    }
}
