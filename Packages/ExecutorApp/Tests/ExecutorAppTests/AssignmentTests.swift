@testable import ExecutorApp
import Foundation
import TartCommon
import XCTest

extension LifecycleTests {
    func testLabelCancellationFollowsAssignedJobWithFewerLabels() async throws {
        let handler = handler()
        let larger = labels.union(["cpu:4"])
        _ = await handler.handle(pendingJob: job(1, cpu: 4, labels: larger))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let creator = await handler.job(id: 1)
        let name = try XCTUnwrap(creator?.vmName)
        _ = await handler.handle(pendingJob: job(2, .inProgress), runnerName: name)
        await handler.setPaused(true)

        let response = await handler.cancelMatching(labels: labels)
        XCTAssertEqual(response.confirmed, true)
        XCTAssertEqual(response.cancelledCount, 1)
        XCTAssertEqual(response.cancelledAssignmentIds, [2])
        try await wait { await handler.jobStatus.virtualMachines == 0 }
        let remaining = await handler.jobsSnapshot()
        XCTAssertEqual(remaining.map(\.id), [1])
        XCTAssertFalse(try XCTUnwrap(remaining.first).didStart)
        await handler.cancelAll()
    }

    func testRoutedAssignmentNeverInheritsAnotherJobsLabels() async throws {
        let handler = handler()
        let larger = labels.union(["cpu:4"])
        _ = await handler.routerAdmission(job(1, .routerStart, cpu: 4, labels: larger))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let creator = await handler.job(id: 1)
        let name = try XCTUnwrap(creator?.vmName)
        // Older routers omit the assigned labels. Wait for positive evidence.
        await handler.recordRunnerEvent(.init(jobId: 2, runnerName: name, completed: false))
        let unknown = await handler.cancelJobsByLabels(larger)
        XCTAssertEqual(unknown, 0)
        await handler.recordRunnerEvent(.init(jobId: 2, runnerName: name, completed: false, labels: labels))
        let cancelledCreator = await handler.cancelJobsByLabels(larger)
        let state = await handler.job(id: 1)?.vmState
        XCTAssertEqual(cancelledCreator, 0)
        XCTAssertEqual(state, "running")
        let count = await handler.cancelJobsByLabels(labels)
        XCTAssertEqual(count, 1)
        try await wait { await handler.jobsSnapshot().isEmpty }
    }

    func testLabelCancellationProtectsUnidentifiedWorkerAndRechecksAfterIdleProbe() async throws {
        let store = LifecycleStore()
        let handler = handler(store: store)
        let larger = labels.union(["cpu:4"])
        _ = await handler.routerAdmission(job(1, .routerStart, cpu: 4, labels: larger))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let creator = await handler.job(id: 1)
        let name = try XCTUnwrap(creator?.vmName)
        await store.allowIdle(false)
        let unconfirmed = await handler.cancelMatching(labels: larger)
        XCTAssertEqual(unconfirmed.confirmed, false)
        XCTAssertFalse(unconfirmed.cancelled)
        XCTAssertEqual(unconfirmed.cancelledAssignmentIds, [])
        let remaining = await store.names
        XCTAssertEqual(remaining, [name])

        await store.allowIdle(true)
        await store.blockIdle(true)
        let cancel = Task { await handler.cancelMatching(labels: larger) }
        try await wait { await store.idleChecks > 1 }
        await handler.recordRunnerEvent(.init(jobId: 2, runnerName: name, completed: false, labels: labels))
        await store.blockIdle(false)
        let result = await cancel.value
        XCTAssertEqual(result.cancelledCount, 0)
        let state = await handler.job(id: 1)?.vmState
        XCTAssertEqual(state, "running")
        await handler.cancelAll()
    }

    func testLabelCancellationWithdrawsDemandDisplacedDuringTheProbe() async throws {
        let store = LifecycleStore()
        let handler = handler(store: store)
        let larger = labels.union(["cpu:4"])
        _ = await handler.handle(pendingJob: job(1, cpu: 4, labels: larger))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        let creator = await handler.job(id: 1)
        let name = try XCTUnwrap(creator?.vmName)
        await store.blockIdle(true)
        let cancel = Task { await handler.cancelMatching(labels: larger) }
        try await wait { await store.idleChecks == 1 }
        _ = await handler.handle(pendingJob: job(2, .inProgress), runnerName: name)
        await store.blockIdle(false)
        let result = await cancel.value
        XCTAssertEqual(result.cancelledCount, 1)
        XCTAssertEqual(result.cancelledAssignmentIds, [])
        let status = await handler.jobStatus
        XCTAssertEqual(status.pendingJobs, 0)
        XCTAssertEqual(status.inProgressJobs, 1)
        XCTAssertEqual(status.virtualMachines, 1)
        await handler.cancelAll()
    }

    func testPartialLabelCancellationReportsAssignmentsBeforeTheyDisappear() async throws {
        let store = LifecycleStore()
        let handler = handler(slots: 2, store: store)
        for id in [1, 2] { _ = await handler.routerAdmission(job(id, .routerStart)) }
        try await wait { await handler.jobsSnapshot().filter { $0.vmState == "ready" }.count == 2 }
        let creator = await handler.job(id: 1)
        let name = try XCTUnwrap(creator?.vmName)
        await handler.recordRunnerEvent(.init(jobId: 3, runnerName: name, completed: false, labels: labels))
        await store.allowIdle(false)

        let partial = await handler.cancelMatching(labels: labels)
        XCTAssertEqual(partial.confirmed, false)
        XCTAssertTrue(partial.cancelled)
        XCTAssertEqual(partial.cancelledCount, 1)
        XCTAssertEqual(partial.cancelledAssignmentIds, [3])
        XCTAssertNotNil(partial.error)
        try await wait { await handler.jobStatus.virtualMachines == 1 }

        await store.allowIdle(true)
        let retry = await handler.cancelMatching(labels: labels)
        XCTAssertEqual(retry.confirmed, true)
        XCTAssertEqual(retry.cancelledAssignmentIds, [])
        try await wait { await handler.jobsSnapshot().isEmpty }
    }

    func testRouterForceOnlyOverridesCancellationAfterSuccessfulAdmission() async throws {
        let store = LifecycleStore()
        let handler = handler(store: store)
        _ = await handler.routerAdmission(job(1, .routerStart))
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        _ = await handler.cancel(jobId: 1)
        try await wait { await handler.jobStatus.virtualMachines == 0 }

        await handler.setPaused(true)
        let paused = await handler.routerAdmission(job(1, .routerStart), force: true)
        XCTAssertEqual(paused, .rejected)
        await handler.setPaused(false)
        let oversized = await handler.routerAdmission(job(1, .routerStart, cpu: 7), force: true)
        XCTAssertEqual(oversized, .rejected)
        let ordinary = await handler.routerAdmission(job(1, .routerStart))
        XCTAssertEqual(ordinary, .rejected)

        let retry = await handler.routerAdmission(job(1, .routerStart), force: true)
        XCTAssertEqual(retry, .accepted)
        try await wait { await handler.job(id: 1)?.vmState == "ready" }
        _ = await handler.routerAdmission(job(1, .routerStart), force: true)
        let blocked = await handler.routerAdmission(job(2, .routerStart), force: true)
        let creations = await store.creations
        let terminal = await handler.isTerminal(1)
        XCTAssertEqual(blocked, .rejected)
        XCTAssertEqual(creations, 2)
        XCTAssertFalse(terminal)
        await handler.cancelAll()
    }
}
