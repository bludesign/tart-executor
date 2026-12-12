@testable import ExecutorApp
import Foundation
import GitHubDomain
import LoggingDomain
import TartCommon
import VirtualMachineDomain
import XCTest

enum LifecycleFailure: Error { case timedOut, creation, deletion }

extension ExecutorJobHandler {
    var pendingRetryCount: Int { pendingJobRetries.count }
}

final class LifecycleLogger: Logger {
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
}

struct FinishedJobs: GitHubQueuedJobsProviding {
    func queuedJobs(refresh _: Bool) async throws -> GitHubQueuedJobsSnapshot { throw LifecycleFailure.timedOut }
    func job(id: Int, repository: String) async throws -> GitHubJobStatus {
        .init(id: id, repository: repository, status: "completed", labels: [], runnerName: nil)
    }
}

actor RecoveringStatus: GitHubQueuedJobsProviding {
    private(set) var lookups = 0
    func queuedJobs(refresh _: Bool) async throws -> GitHubQueuedJobsSnapshot { throw LifecycleFailure.timedOut }
    func job(id: Int, repository: String) async throws -> GitHubJobStatus {
        lookups += 1
        if lookups == 1 { throw LifecycleFailure.timedOut }
        return .init(id: id, repository: lookups == 2 ? "other/repo" : repository, status: "queued", labels: [], runnerName: nil)
    }
}

actor LifecycleStore: VirtualMachineProvider {
    private(set) var names = Set<String>()
    private(set) var creations = 0
    private(set) var deletions = 0
    private var inventoryBlocked = false
    private(set) var inventoryChecks = 0
    private var idleBlocked = false
    private(set) var idleChecks = 0
    private var deletionBlocked = false
    private var hold = false
    private(set) var isIdle = true
    func seed(_ names: Set<String>) { self.names = names }
    func blockDeletes(_ value: Bool) { deletionBlocked = value }
    func blockInventory(_ value: Bool) { inventoryBlocked = value }
    func blockIdle(_ value: Bool) { idleBlocked = value }
    func probeIdle() async -> Bool {
        idleChecks += 1
        while idleBlocked && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        return isIdle
    }

    func allowIdle(_ value: Bool) { isIdle = value }
    func holdFirstCreation() { hold = true }
    func failFirstCreation() { hold = false }

    func createVirtualMachine(
        imageName _: String, name: String, runnerLabels: String?, isInsecure _: Bool, cpu _: Int?, memory _: Int?
    ) async throws -> VirtualMachine {
        creations += 1
        if creations == 1, hold {
            while hold { try await Task.sleep(for: .milliseconds(1)) }
            throw LifecycleFailure.creation
        }
        names.insert(name)
        return LifecycleMachine(store: self, name: name, runnerLabels: runnerLabels)
    }

    func deleteVirtualMachine(name: String) async throws {
        try Task.checkCancellation()
        if deletionBlocked { throw LifecycleFailure.deletion }
        deletions += 1
        names.remove(name)
    }

    func removeVirtualMachines(namePrefix _: String) async throws -> [String] { [] }
    func listVirtualMachines() async throws -> [String] {
        inventoryChecks += 1
        if inventoryBlocked { throw LifecycleFailure.timedOut }
        return Array(names)
    }
    func listVirtualMachineDetails() async throws -> [VirtualMachineListItem] { [] }
    nonisolated func hostDiskUsage() -> TartDiskUsage? { nil }
    func pullImage(name _: String, isInsecure _: Bool) async throws {}
    func ipAddress(ofVirtualMachineNamed _: String) async throws -> String { "" }
}

private struct LifecycleMachine: VirtualMachine {
    let store: LifecycleStore
    let name: String
    let runnerLabels: String?
    let canStart = true

    func start(netBridgedAdapter _: String?, isHeadless _: Bool) async throws {
        try await Task.sleep(for: .seconds(60))
    }

    func start(
        netBridgedAdapter: String?, isHeadless: Bool,
        onProgress: @escaping @Sendable (VirtualMachineProgress) async -> Void
    ) async throws {
        await onProgress(.registering)
        await onProgress(.ready)
        try await start(netBridgedAdapter: netBridgedAdapter, isHeadless: isHeadless)
    }

    func confirmIdle() async -> Bool { await store.probeIdle() }
    func delete() async throws { try await store.deleteVirtualMachine(name: name) }
    func setCpu(_: Int) async throws {}
    func setMemory(_: Int) async throws {}
    func clone(named _: String, isInsecure _: Bool) async throws -> VirtualMachine { self }
    func getIPAddress(shouldUseArpResolver _: Bool) async throws -> String { "" }
}
