import SSHDomain

public final class CompositeVirtualMachineSSHConnectionHandler: VirtualMachineSSHConnectionHandler {
    private let handlers: [VirtualMachineSSHConnectionHandler]

    public init(_ handlers: [VirtualMachineSSHConnectionHandler]) {
        self.handlers = handlers
    }

    public func didConnect(to virtualMachine: VirtualMachine, through connection: SSHConnection) async throws {
        for handler in handlers {
            try Task.checkCancellation()
            try await handler.didConnect(to: virtualMachine, through: connection)
        }
    }

    public func waitForJobStart(through connection: SSHConnection) async throws -> Bool {
        for handler in handlers where try await handler.waitForJobStart(through: connection) {
            return true
        }
        return false
    }

    public func confirmIdle(of virtualMachine: VirtualMachine, through connection: SSHConnection) async throws -> Bool {
        for handler in handlers where try await handler.confirmIdle(of: virtualMachine, through: connection) {
            return true
        }
        return false
    }
}
