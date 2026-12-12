import SSHDomain

public protocol VirtualMachineSSHConnectionHandler: Sendable {
    func didConnect(to virtualMachine: VirtualMachine, through connection: SSHConnection) async throws
    /// Return true upon observing this runner's job-start hook. An ordinary
    /// post-boot handler has no runner to monitor and returns false.
    func waitForJobStart(through connection: SSHConnection) async throws -> Bool
    func confirmIdle(of virtualMachine: VirtualMachine, through connection: SSHConnection) async throws -> Bool
}

public extension VirtualMachineSSHConnectionHandler {
    func waitForJobStart(through connection: SSHConnection) async throws -> Bool { false }
    func confirmIdle(of virtualMachine: VirtualMachine, through connection: SSHConnection) async throws -> Bool { false }
}
