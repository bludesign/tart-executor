import VirtualMachineDomain

public final class RetryingVirtualMachineIPAddressReader: VirtualMachineIPAddressReader {
    public init() {}

    public func readIPAddress(
        of virtualMachine: any VirtualMachine,
        shouldUseArpResolver: Bool
    ) async throws -> String {
        // The SSH startup deadline covers the entire boot, including IP discovery.
        while true {
            try Task.checkCancellation()
            do {
                let address = try await virtualMachine.getIPAddress(shouldUseArpResolver: shouldUseArpResolver)
                if !address.isEmpty { return address }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Tart has no DHCP or ARP entry until the network comes up.
            }
            try await Task.sleep(for: .seconds(2))
        }
    }
}
