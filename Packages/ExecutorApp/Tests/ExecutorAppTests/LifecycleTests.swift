@testable import ExecutorApp
import Foundation
import GitHubDomain
import LoggingDomain
import TartCommon
import VirtualMachineDomain
import XCTest

final class LifecycleTests: XCTestCase {
    private let store = LifecycleStore()
}

extension LifecycleTests {
    var labels: Set<String> { ["runner", "image"] }

    func handler(
        slots: Int = 1,
        store: LifecycleStore? = nil,
        status: GitHubQueuedJobsProviding? = nil,
        provisioning: Duration = .seconds(5),
        idle: Duration = .seconds(600)
    ) -> ExecutorJobHandler {
        ExecutorJobHandler(
            routerUrl: nil, virtualMachineProvider: store ?? self.store, logger: LifecycleLogger(), numberOfMachines: slots,
            cpuLimit: 6, totalMemory: 16_384, statusProvider: status, provisioningTimeout: provisioning,
            idleTimeout: idle, cleanupRetryDelay: .milliseconds(15)
        ) { try await Task.sleep(for: .milliseconds(10)) }
    }

    func job(_ id: Int, _ action: WorkflowAction = .queued, cpu: Int = 2, labels override: Set<String>? = nil) -> sending ExecutorPendingJob {
        let context = GitHubJobContext(workflowJobId: String(id), repository: "owner/repo", status: action.rawValue)
        return ExecutorPendingJob(
            workflowJob: .init(id: id, action: action, labels: override ?? labels, github: context),
            plan: .init(imageName: "image", cpu: cpu, memory: 4_096, isInsecure: false),
            netBridgedAdapter: nil, isHeadless: true
        )
    }

    func wait(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for lifecycle transition", file: file, line: line)
                throw LifecycleFailure.timedOut
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func testFailedCleanupHoldsCapacityAndPreventsMaintenanceUntilConfirmed() async throws {
        let handler = handler()
        await store.blockDeletes(true)
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        await handler.setPaused(true)
        await handler.cancelAll()
        try await wait { await handler.jobStatus.cleanupFailedVMs.count == 1 }
        let failed = await handler.jobStatus
        XCTAssertEqual(failed.virtualMachines, 1)
        XCTAssertEqual(failed.cpuUsed, 2)
        XCTAssertEqual(failed.memoryUsed, 4_096)
        XCTAssertFalse(failed.readyForMaintenance)
        await store.blockDeletes(false)
        try await wait { await handler.jobStatus.readyForMaintenance }
        let names = await store.names
        XCTAssertTrue(names.isEmpty)
        let status = await handler.jobStatus
        XCTAssertEqual(status.cleanupFailedVMs, [])
        XCTAssertEqual(status.virtualMachines, 0)
    }

    func testStartupSweepBlocksAdmissionUntilInventoryAndDeletionSucceed() async throws {
        let handler = handler()
        let old = "tart-executor-99-\(UUID().uuidString)"
        await store.seed([old, "tart-executor-base"])
        await store.blockDeletes(true)
        await handler.beginStartup()
        let startup = Task { await handler.finishStartup() }
        try await wait { await handler.jobStatus.cleanupFailedVMs == [old] }
        _ = await handler.handle(pendingJob: job(1))
        let rejected = await handler.handle(pendingJob: job(2, .routerStart))
        XCTAssertFalse(rejected)
        let outcome = await handler.dispatch(pendingJob: job(3), force: true)
        guard case .skippedPaused = outcome else { return XCTFail("Forced admission during sweep") }
        let creations = await store.creations
        XCTAssertEqual(creations, 0)
        await store.blockDeletes(false)
        await startup.value
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        await handler.cancelAll()
        try await wait { await handler.jobStatus.virtualMachines == 0 }
        let names = await store.names
        XCTAssertEqual(names, ["tart-executor-base"])
    }

    func testCreationFailureAfterHandoffReturnsReservationToWaitingJob() async throws {
        let handler = handler()
        await store.holdFirstCreation()
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await self.store.creations == 1 }
        _ = await handler.handle(pendingJob: job(2))
        _ = await handler.handle(pendingJob: job(1, .completed))
        let loan = await handler.job(id: 2)
        XCTAssertEqual(loan?.didStart, true)
        await store.failFirstCreation()
        try await wait { await handler.job(id: 2)?.vmState == "ready" }
        let attempts = await store.creations
        XCTAssertEqual(attempts, 2)
        await handler.cancelAll()
    }

    func testTimeoutReleasesFailedCreationAndRetries() async throws {
        await store.holdFirstCreation()
        let handler = handler(provisioning: .milliseconds(50))
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let count = await store.creations
        XCTAssertEqual(count, 2)
        await handler.cancelAll()
    }

    func testCancelledAndCompletedIDsCannotReturnOnResume() async throws {
        let handler = handler()
        await handler.setPaused(true)
        _ = await handler.handle(pendingJob: job(1))
        _ = await handler.handle(pendingJob: job(1, .completed))
        _ = await handler.handle(pendingJob: job(2))
        _ = await handler.cancel(jobId: 2)
        for id in [1, 2] {
            _ = await handler.handle(pendingJob: job(id))
            _ = await handler.handle(pendingJob: job(id, .inProgress))
        }
        await handler.setPaused(false)
        let jobs = await handler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testExactLookupPreventsRetryAfterMissedCompletionEvenWhenDisplaySaysQueued() async throws {
        let handler = handler(status: FinishedJobs())
        await store.holdFirstCreation()
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await self.store.creations == 1 }
        await store.failFirstCreation()
        try await wait { await handler.job(id: 1) == nil }
        let attempts = await store.creations
        XCTAssertEqual(attempts, 1)
    }

    func testCancelTargetsActualAssignmentWhenJobsSwap() async throws {
        let handler = handler(slots: 2)
        for id in [1, 2] { _ = await handler.handle(pendingJob: job(id)) }
        try await wait { await handler.jobsSnapshot().filter { $0.vmState == "ready" }.count == 2 }
        let names = await handler.jobsSnapshot().compactMap(\.vmName)
        _ = await handler.handle(pendingJob: job(1, .inProgress), runnerName: names[1])
        _ = await handler.handle(pendingJob: job(2, .inProgress), runnerName: names[0])
        let cancelled = await handler.cancel(jobId: 1)
        XCTAssertTrue(cancelled)
        try await wait { await self.store.names.count == 1 }
        let remaining = await store.names
        XCTAssertEqual(remaining, [names[0]])
        let assignment = await handler.job(id: 1)?.assignedJobId
        XCTAssertEqual(assignment, 2)
        await handler.cancelAll()
        try await wait { await handler.jobsSnapshot().isEmpty }
    }

    func testLabelCancellationClearsRunningStateAndPendingDemand() async throws {
        let handler = handler()
        _ = await handler.handle(pendingJob: job(1))
        _ = await handler.handle(pendingJob: job(1, .inProgress))
        _ = await handler.handle(pendingJob: job(2))
        let count = await handler.cancelJobsByLabels(labels)
        XCTAssertEqual(count, 2)
        try await wait { await handler.jobsSnapshot().isEmpty }
    }

    func testLargeMachineReleasesMultipleSlots() async throws {
        let handler = handler(slots: 2)
        _ = await handler.handle(pendingJob: job(1, cpu: 6))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        for id in [2, 3] { _ = await handler.handle(pendingJob: job(id, cpu: 3)) }
        _ = await handler.cancel(jobId: 1)
        try await wait { await handler.jobsSnapshot().filter { $0.vmState == "ready" }.count == 2 }
        let status = await handler.jobStatus
        XCTAssertEqual(status.cpuUsed, 6)
        await handler.cancelAll()
    }

    func testIdleRetirementChecksCurrentActivityAndGeneration() async throws {
        let handler = handler()
        _ = await handler.handle(pendingJob: job(1, .routerStart))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let machines = await handler.activeJobs
        let (uuid, vm) = try XCTUnwrap(machines.first)
        await store.allowIdle(false)
        await handler.retireIfIdle(uuid)
        XCTAssertFalse(vm.task.isCancelled)
        await store.allowIdle(true)
        await handler.retireIfIdle(uuid)
        try await wait { await handler.jobStatus.virtualMachines == 0 }
        _ = await handler.handle(pendingJob: job(2, .routerStart))
        try await wait { await handler.job(id: 2)?.vmState == "ready" }
        await handler.retireIfIdle(uuid)
        let accepted = await handler.retire(jobId: 2, name: vm.vmName)
        XCTAssertFalse(accepted)
        let status = await handler.jobStatus
        XCTAssertEqual(status.virtualMachines, 1)
        await handler.cancelAll()
    }

    func testIdleTimeoutProtectsConfirmedBusyRunnerAndRejectsDisplacedDuplicate() async throws {
        let handler = handler(idle: .milliseconds(50))
        _ = await handler.handle(pendingJob: job(1, .routerStart))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let dto = await handler.job(id: 1)
        let name = try XCTUnwrap(dto?.vmName)
        await handler.recordRunnerEvent(.init(jobId: 2, runnerName: name, completed: false))
        let accepted = await handler.handle(pendingJob: job(1, .routerStart))
        XCTAssertFalse(accepted)
        try await Task.sleep(for: .milliseconds(80))
        let existing = await handler.job(id: 1)
        XCTAssertEqual(existing?.assignedJobId, 2)
        XCTAssertEqual(existing?.vmState, "running")
        await handler.cancelAll()
    }

    func testIdleRoutedRunnerExpiresWithoutWebhook() async throws {
        let handler = handler(idle: .milliseconds(30))
        _ = await handler.handle(pendingJob: job(1, .routerStart))
        try await wait { await self.store.deletions == 1 }
        try await wait { await handler.jobsSnapshot().isEmpty }
    }
}

extension LifecycleTests {
    func testStandaloneExactLookupRepairsMissedCompletion() async throws {
        let handler = handler(status: FinishedJobs())
        _ = await handler.handle(pendingJob: job(1, .inProgress))
        let before = await handler.jobStatus
        XCTAssertEqual(before.inProgressJobs, 1)
        await handler.reconcileStandaloneJobs()
        _ = await handler.handle(pendingJob: job(1))
        let jobs = await handler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testCancelledJobChangesRunnerWhileIdleCheckIsPending() async throws {
        let handler = handler(slots: 2)
        for id in [1, 2] { _ = await handler.handle(pendingJob: job(id)) }
        try await wait { await handler.jobsSnapshot().filter { $0.vmState == "ready" }.count == 2 }
        let names = await handler.jobsSnapshot().compactMap(\.vmName)
        await store.blockIdle(true)
        let cancel = Task { await handler.cancel(jobId: 1) }
        try await wait { await self.store.idleChecks > 0 }
        _ = await handler.handle(pendingJob: job(1, .inProgress), runnerName: names[1])
        await store.blockIdle(false)
        let cancelled = await cancel.value
        XCTAssertTrue(cancelled)
        try await wait { await self.store.names.count == 1 }
        let remaining = await store.names
        XCTAssertEqual(remaining, [names[0]])
        await handler.cancelAll()
    }

    func testUnknownAssignmentDoesNotCancelCreatorOrReportSuccess() async throws {
        let handler = handler()
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        _ = await handler.handle(pendingJob: job(1, .inProgress))
        let cancelled = await handler.cancel(jobId: 1)
        let status = await handler.jobStatus
        XCTAssertFalse(cancelled)
        XCTAssertEqual(status.inProgressJobs, 1)
        XCTAssertEqual(status.virtualMachines, 1)
        await handler.cancelAll()
    }

    func testFailedInventoryNeverMeansEmptyStoreAndPauseSurvivesStartup() async throws {
        let handler = handler()
        await store.blockInventory(true)
        await handler.beginStartup()
        let sweep = Task { await handler.finishStartup() }
        try await wait { await self.store.inventoryChecks > 1 }
        await handler.setPaused(true)
        let blocked = await handler.jobStatus
        XCTAssertFalse(blocked.startupComplete)
        XCTAssertFalse(blocked.readyForMaintenance)
        let inventory = await handler.jobsResponse()
        XCTAssertTrue(inventory.jobs.isEmpty)
        XCTAssertEqual(inventory.startupComplete, false)
        _ = await handler.handle(pendingJob: job(1))
        let filtered = await handler.jobsResponse(state: .pending)
        XCTAssertEqual(filtered.jobs.map(\.id), [1])
        XCTAssertEqual(filtered.startupComplete, false)
        await store.blockInventory(false)
        await sweep.value
        let finished = await handler.jobStatus
        XCTAssertTrue(finished.startupComplete)
        XCTAssertTrue(finished.paused)
        XCTAssertTrue(finished.readyForMaintenance)
        let paused = await handler.jobsResponse()
        XCTAssertEqual(paused.startupComplete, true)
        XCTAssertEqual(paused.jobs.map(\.id), [1])
        await handler.cancelAll()
    }

    func testFailedAndMismatchedLookupsHoldRetryUntilGitHubConfirmsQueue() async throws {
        let provider = RecoveringStatus()
        let handler = handler(status: provider)
        await store.holdFirstCreation()
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await self.store.creations == 1 }
        await store.failFirstCreation()
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let lookups = await provider.lookups
        let creations = await store.creations
        XCTAssertEqual(lookups, 3)
        XCTAssertEqual(creations, 2)
        await handler.cancelAll()
    }

    func testRouterCannotReplaceMachineDuringCleanupOrDeleteBehindRouter() async throws {
        let handler = handler()
        let admission = await handler.routerAdmission(job(1, .routerStart))
        XCTAssertEqual(admission, .accepted)
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let dto = await handler.job(id: 1)
        let name = try XCTUnwrap(dto?.vmName)
        let result = await handler.requestDeletion(name: name)
        guard case .conflict = result else { return XCTFail("Routed deletion should require router cancellation") }
        await store.blockDeletes(true)
        let stopped = await handler.cancel(jobId: 1)
        XCTAssertTrue(stopped)
        try await wait { await handler.jobStatus.cleanupFailedVMs == [name] }
        let duplicate = await handler.routerAdmission(job(1, .routerStart))
        XCTAssertEqual(duplicate, .cleaningUp)
        let forced = await handler.routerAdmission(job(1, .routerStart), force: true)
        XCTAssertEqual(forced, .cleaningUp)
        await store.blockDeletes(false)
        try await wait { await handler.jobStatus.virtualMachines == 0 }
    }

    func testCancelDuringProvisioningSuppressesRecovery() async throws {
        let handler = handler()
        await store.holdFirstCreation()
        _ = await handler.handle(pendingJob: job(1))
        try await wait { await self.store.creations == 1 }
        let cancelled = await handler.cancel(jobId: 1)
        XCTAssertTrue(cancelled)
        try await wait { await handler.jobsSnapshot().isEmpty }
        let retries = await handler.pendingRetryCount
        XCTAssertEqual(retries, 0)
    }

    func testForcedOvercommitCannotOverflowAccounting() async throws {
        let handler = handler()
        _ = await handler.handle(pendingJob: job(1))
        _ = await handler.dispatch(pendingJob: job(2, cpu: .max), force: true)
        let status = await handler.jobStatus
        XCTAssertEqual(status.cpuUsed, Int.max)
        await handler.cancelAll()
        try await wait { await handler.jobStatus.cpuUsed == 0 }
    }

    func testOneHundredManagedDeletionsDoNotRetryOrLeakAllocations() async throws {
        let handler = handler()
        for id in 1...100 {
            _ = await handler.handle(pendingJob: job(id))
            try await wait { await handler.job(id: id)?.vmState == "ready" }
            let item = await handler.job(id: id)
            let name = try XCTUnwrap(item?.vmName)
            let result = await handler.requestDeletion(name: name)
            guard case .accepted = result else { return XCTFail("Unhandled deletion") }
            try await wait { await handler.jobStatus.virtualMachines == 0 }
        }
        let creations = await store.creations
        let deletions = await store.deletions
        let remaining = await store.names
        XCTAssertEqual(creations, 100)
        XCTAssertEqual(deletions, 100)
        XCTAssertTrue(remaining.isEmpty)
        let retries = await handler.pendingRetryCount
        let bindings = await handler.createdJobIDs.count
        let status = await handler.jobStatus
        XCTAssertEqual(retries, 0)
        XCTAssertEqual(bindings, 0)
        XCTAssertEqual(status.cpuUsed + status.memoryUsed + status.pendingJobs, 0)
    }
}
