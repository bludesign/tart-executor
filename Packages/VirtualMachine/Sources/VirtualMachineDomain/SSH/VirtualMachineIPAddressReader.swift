public protocol VirtualMachineIPAddressReader: Sendable {
    func readIPAddress(of virtualMachine: VirtualMachine, shouldUseArpResolver: Bool) async throws -> String
}
