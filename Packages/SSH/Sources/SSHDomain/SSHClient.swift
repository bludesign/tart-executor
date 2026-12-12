public protocol SSHClient: Sendable {
    associatedtype SSHConnectionType: SSHConnection
    func connect(host: String, username: String, password: String) async throws -> SSHConnectionType
}
