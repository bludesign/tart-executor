/// The cleanup task takes ownership of a connection after its last command.
/// Only the type must cross task boundaries freely.
public protocol SSHConnection: SendableMetatype {
    func executeCommand(_ command: String) async throws
    /// Collect a short command response without logging it. An empty response
    /// (including an early EOF) is not evidence of a runner state change.
    func readCommandOutput(_ command: String) async throws -> String
    func close() async throws
}

private enum SSHCommandError: Error {
    case outputUnsupported
}

public extension SSHConnection {
    func readCommandOutput(_ command: String) async throws -> String {
        throw SSHCommandError.outputUnsupported
    }
}
