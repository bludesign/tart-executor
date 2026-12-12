import Foundation
import LoggingDomain
import SSHDomain
import VirtualMachineDomain

public final class TartVirtualMachineProvider<SSHClientType: SSHClient> {
    private let logger: Logger
    private let tart: Tart
    private let sshClient: VirtualMachineSSHClient<SSHClientType>
    private let storeLock: TartStoreLock

    public init(logger: Logger, tart: Tart, sshClient: VirtualMachineSSHClient<SSHClientType>) {
        self.logger = logger
        self.tart = tart
        self.sshClient = sshClient
        self.storeLock = TartStoreLock(home: tart.homeDirectory)
    }
}

extension TartVirtualMachineProvider: VirtualMachineProvider {
    public func acquireStoreOwnership() throws {
        try storeLock.acquire()
    }

    public func createVirtualMachine(
        imageName: String,
        name: String,
        runnerLabels: String?,
        isInsecure: Bool,
        cpu: Int?,
        memory: Int?
    ) async throws -> any VirtualMachine {
        try Task.checkCancellation()
        try acquireStoreOwnership()
        try await tart.pull(sourceName: imageName, isInsecure: isInsecure)
        try Task.checkCancellation()
        // A clone failure must never delete a pre-existing destination. Tart can publish the
        // clone before a later operation (e.g. automatic pruning) causes a nonzero exit.
        let existingNames = try await tart.list()
        guard !existingNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: name])
        }
        try Task.checkCancellation()
        do {
            try await tart.clone(sourceName: imageName, newName: name, isInsecure: isInsecure)
        } catch {
            try await Self.cleanUpAfterFailure(name: name, cause: error, logger: logger) { [tart] in
                if try await tart.list().contains(name) {
                    try await tart.delete(name: name)
                }
            }
        }
        let virtualMachine = TartVirtualMachine(tart: tart, vmName: name, runnerLabels: runnerLabels)
        try await Self.configureVirtualMachine(virtualMachine, cpu: cpu, memory: memory, logger: logger)
        return SSHConnectingVirtualMachine(
            logger: logger,
            virtualMachine: virtualMachine,
            sshClient: sshClient
        )
    }

    // The provider owns the clone until configuration succeeds and it can return the VM to
    // its caller. Failures here must clean up before the executor retries provisioning.
    static func configureVirtualMachine(
        _ virtualMachine: any VirtualMachine,
        cpu: Int?,
        memory: Int?,
        logger: Logger
    ) async throws {
        do {
            try Task.checkCancellation()
            if let cpu {
                try await virtualMachine.setCpu(cpu)
                try Task.checkCancellation()
            }
            if let memory {
                try await virtualMachine.setMemory(memory)
                try Task.checkCancellation()
            }
        } catch {
            try await cleanUpAfterFailure(name: virtualMachine.name, cause: error, logger: logger) {
                try await virtualMachine.delete()
            }
        }
    }

    private static func cleanUpAfterFailure(
        name: String,
        cause: Error,
        logger: Logger,
        cleanup: @escaping @Sendable () async throws -> Void
    ) async throws -> Never {
        do {
            // Always wait for cleanup, but give it a fresh task so cancellation during clone
            // or configuration cannot prevent the cleanup commands from launching.
            let removal = Task { try await cleanup() }
            let deadline = Task {
                try await Task.sleep(for: .seconds(60))
                removal.cancel()
            }
            defer { deadline.cancel() }
            try await removal.value
        } catch {
            let failure = VirtualMachineCleanupError(name: name, cause: cause, cleanupError: error)
            logger.error(failure.localizedDescription)
            throw failure
        }
        throw cause
    }

    public func removeVirtualMachines(namePrefix: String) async throws -> [String] {
        try acquireStoreOwnership()
        let virtualMachineNames = try await managedVirtualMachineNames(namePrefix: namePrefix)
        for virtualMachineName in virtualMachineNames {
            try await tart.delete(name: virtualMachineName)
        }
        return virtualMachineNames
    }

    public func listVirtualMachines() async throws -> [String] {
        try await tart.list()
    }

    public func listVirtualMachineDetails() async throws -> [VirtualMachineListItem] {
        try await tart.listDetailed()
    }

    public func virtualMachineDetails(name: String) async throws -> VirtualMachineListItem {
        try await tart.getDetails(name: name)
    }

    public func hostDiskUsage() -> TartDiskUsage? {
        tart.hostDiskUsage()
    }

    public func deleteVirtualMachine(name: String) async throws {
        try acquireStoreOwnership()
        try await tart.delete(name: name)
    }

    public func pullImage(name: String, isInsecure: Bool) async throws {
        try acquireStoreOwnership()
        try await tart.pull(sourceName: name, isInsecure: isInsecure)
    }

    public func ipAddress(ofVirtualMachineNamed name: String) async throws -> String {
        try await ipAddress(ofVirtualMachineNamed: name, shouldUseArpResolver: false)
    }

    public func ipAddress(ofVirtualMachineNamed name: String, shouldUseArpResolver: Bool) async throws -> String {
        try await tart.getIPAddress(ofVirtualMachineNamed: name, shouldUseArpResolver: shouldUseArpResolver)
    }
}
