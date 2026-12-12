import Foundation
import LoggingDomain
import TartCommon
import VirtualMachineDomain

extension ExecutorJobHandler {
    func beginStartup() {
        startupPending = true
    }

    /// Only run after taking the store lock and binding the listener. Keep the service
    /// inspectable, but admit no VMs until a successful sweep, including after a failed list.
    func finishStartup() async {
        while startupPending && !Task.isCancelled {
            do {
                let names = try await withDeadline(.seconds(60)) { [virtualMachineProvider] in
                    try await virtualMachineProvider.managedVirtualMachineNames(namePrefix: ExecutorConstants.virtualMachineNamePrefix)
                }
                var failures = [String]()
                for name in names {
                    guard !Task.isCancelled else { return }
                    do {
                        try await withDeadline(.seconds(60)) { [virtualMachineProvider] in
                            try await virtualMachineProvider.deleteVirtualMachine(name: name)
                        }
                    } catch {
                        failures.append(name)
                        logger.error("Startup VM Cleanup Failed", error: error, [LogParameterKey.vmName: name])
                    }
                }
                startupFailures = failures
                if failures.isEmpty, !Task.isCancelled {
                    startupPending = false
                    fillCapacity()
                    await notifyRouter()
                    return
                }
            } catch {
                logger.error("Startup VM Inventory Failed", error: error)
            }
            do { try await Task.sleep(for: cleanupRetryDelay) } catch { return }
        }
    }
}
