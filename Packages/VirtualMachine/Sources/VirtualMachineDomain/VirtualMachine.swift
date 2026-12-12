import Foundation

/// A positive probe holds the listener for a limited time. Callers must consume
/// the result before this deadline, measured from the start of the probe.
public enum VirtualMachineIdleCheck {
    public static let timeout: Duration = .seconds(10)
}

public enum VirtualMachineProgress: Sendable {
    case registering
    case ready
    case busy
    case activityUnknown
}

public protocol VirtualMachine: Sendable {
    var name: String { get }
    var canStart: Bool { get }
    var runnerLabels: String? { get }
    func start(netBridgedAdapter: String?, isHeadless: Bool) async throws
    func start(
        netBridgedAdapter: String?,
        isHeadless: Bool,
        onProgress: @escaping @Sendable (VirtualMachineProgress) async -> Void
    ) async throws
    /// Prepare to retire an unassigned runner. Success temporarily suspends admission.
    func confirmIdle() async -> Bool
    func setCpu(_ cpu: Int) async throws
    func setMemory(_ memory: Int) async throws
    func clone(named newName: String, isInsecure: Bool) async throws -> VirtualMachine
    func delete() async throws
    func getIPAddress(shouldUseArpResolver: Bool) async throws -> String
}

public extension VirtualMachine {
    func start(
        netBridgedAdapter: String?,
        isHeadless: Bool,
        onProgress: @escaping @Sendable (VirtualMachineProgress) async -> Void
    ) async throws {
        try await start(netBridgedAdapter: netBridgedAdapter, isHeadless: isHeadless)
    }

    func confirmIdle() async -> Bool { false }
}
