import Foundation

public protocol VirtualMachineProvider: AnyObject, Sendable {
    /// Refuse to share a local store with another executor. The provider holds the lease
    /// throughout its lifetime, including asynchronous provisioning and cleanup.
    func acquireStoreOwnership() throws
    func createVirtualMachine(
        imageName: String,
        name: String,
        runnerLabels: String?,
        isInsecure: Bool,
        cpu: Int?,
        memory: Int?
    ) async throws -> VirtualMachine
    /// Lists only executor-generated names. A failed inventory is never an empty store.
    func managedVirtualMachineNames(namePrefix: String) async throws -> [String]
    /// Removes machines matching the full executor naming convention and returns their names.
    func removeVirtualMachines(namePrefix: String) async throws -> [String]
    /// Lists the names of all local Tart virtual machines / images.
    func listVirtualMachines() async throws -> [String]
    /// Lists all local Tart virtual machines / images with the detail exposed by `tart list`
    /// (state, size, source), falling back to name-only items when that detail is unavailable.
    func listVirtualMachineDetails() async throws -> [VirtualMachineListItem]
    func virtualMachineDetails(name: String) async throws -> VirtualMachineListItem
    /// Capacity of the volume backing the Tart home directory, or `nil` if it can't be determined.
    func hostDiskUsage() -> TartDiskUsage?
    /// Deletes a single virtual machine by name.
    func deleteVirtualMachine(name: String) async throws
    /// Pulls an image into the local Tart store.
    func pullImage(name: String, isInsecure: Bool) async throws
    /// Returns the IP address of a running virtual machine.
    func ipAddress(ofVirtualMachineNamed name: String) async throws -> String
    func ipAddress(ofVirtualMachineNamed name: String, shouldUseArpResolver: Bool) async throws -> String
}

public extension VirtualMachineProvider {
    func acquireStoreOwnership() throws {}

    func managedVirtualMachineNames(namePrefix: String) async throws -> [String] {
        try await listVirtualMachines().filter { VirtualMachineIdentity.isManaged(name: $0, prefix: namePrefix) }
    }

    func ipAddress(ofVirtualMachineNamed name: String, shouldUseArpResolver _: Bool) async throws -> String {
        try await ipAddress(ofVirtualMachineNamed: name)
    }

    func virtualMachineDetails(name: String) async throws -> VirtualMachineListItem {
        guard let item = try await listVirtualMachineDetails().first(where: { $0.name == name }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return item
    }
}

/// A prefix alone could also match a manually created image.
public enum VirtualMachineIdentity {
    public static func isManaged(name: String, prefix: String) -> Bool {
        jobID(name: name, prefix: prefix) != nil
    }

    public static func jobID(name: String, prefix: String) -> Int? {
        guard !prefix.isEmpty, name.hasPrefix(prefix) else { return nil }
        let parts = name.dropFirst(prefix.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let id = Int(parts[0]), id > 0, String(id) == parts[0],
              parts[1].utf8.count == 36, UUID(uuidString: String(parts[1])) != nil else { return nil }
        return id
    }
}

/// Provisioning failed after Tart may have created the destination, and cleanup could not
/// confirm its removal. The executor must retain ownership until it reconciles this name.
public struct VirtualMachineCleanupError: LocalizedError {
    public let name: String
    public let cause: Error
    public let cleanupError: Error

    public init(name: String, cause: Error, cleanupError: Error) {
        self.name = name
        self.cause = cause
        self.cleanupError = cleanupError
    }

    public var errorDescription: String? {
        "Failed provisioning \(name): \(cause.localizedDescription). Cleanup failed: \(cleanupError.localizedDescription)"
    }
}
