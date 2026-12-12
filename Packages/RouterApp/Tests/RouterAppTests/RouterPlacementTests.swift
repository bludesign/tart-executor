import Foundation
@testable import RouterApp
import TartCommon
import XCTest

extension RouterReconciliationTests {
    func testForceOnAnotherHostWaitsForPreviousCleanup() async {
        let (handler, source) = await fleet()
        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-1", vmState: "cleanup_failed")], "two": []
        ])
        let result = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
        guard case .uncertain(hostname: "one") = result else { return XCTFail("Expected cleanup hold on one") }
        await handler.updateStatus()
        XCTAssertTrue(deliveryRequests.isEmpty)

        await source.setOwnership(["one": [], "two": []])
        await handler.updateStatus()
        XCTAssertTrue(deliveryRequests.isEmpty)
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["two.test"])
    }

    func testForceWaitsForCompleteInventoryBeforeFirstDelivery() async throws {
        let (handler, source) = await fleet()
        await source.setOwnershipFailure(true)
        _ = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
        await handler.updateStatus()
        XCTAssertTrue(deliveryRequests.isEmpty)
        await source.setOwnershipFailure(false)
        await source.setOwnership(["two": []])
        await handler.updateStatus()
        XCTAssertTrue(deliveryRequests.isEmpty)

        await source.setOwnership(["one": [], "two": []])
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["two.test"])
        let request = try XCTUnwrap(deliveryRequests.first)
        XCTAssertEqual(try JSONDecoder.api.decode(WebhookResponse.self, from: request.body).force, true)
    }

    func testForceRechecksOwnershipAfterPinnedHostResumes() async {
        let (handler, source) = await fleet()
        HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0, paused: true), hostname: "two.test")
        _ = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
        XCTAssertTrue(deliveryRequests.isEmpty)

        // The first inventory was empty. The resumed host must wait for a fresh one.
        await source.setOwnership(["two": []])
        HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0), hostname: "two.test")
        await handler.updateStatus()
        XCTAssertTrue(deliveryRequests.isEmpty)

        await source.setOwnership(["one": [smallRunner(1)], "two": []])
        await handler.updateStatus()
        let job = await handler.job(id: 1)
        XCTAssertEqual(job?.sentToHost, "one")
        XCTAssertTrue(deliveryRequests.isEmpty)
    }

    private var displacedPendingJob: ExecutorJobDTO {
        ExecutorJobDTO(
            id: 1, action: .queued, state: .pending, labels: smallJobLabels.sorted(), didStart: false,
            cpu: 2, memory: 4_096, imageName: "image", vmName: "vm-1", vmUUID: nil,
            queuedAt: Date(), startedAt: Date(), assignedJobId: 2, vmState: "running"
        )
    }

    func testRecoveryLeavesDisplacedPendingJobAndAssignmentOnExecutor() async {
        let source = StubReconciler(snapshot: snapshot(jobs: [queuedJob(id: 1), queuedJob(id: 2)]))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost(hostname: "one"), makeHost(hostname: "two")])
        await source.setOwnership(["one": [displacedPendingJob], "two": []])
        for id in [1, 2] { await source.setStatus(jobStatus(id: id)) }

        await handler.reconcileGitHubJobs()

        let jobs = await handler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
        XCTAssertTrue(deliveryRequests.isEmpty)
    }

    func testForceRespectsPendingCreatorEvenWhenAnotherJobTookItsVM() async {
        let (handler, source) = await fleet()
        await source.setOwnership(["one": [displacedPendingJob], "two": []])
        _ = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
        await handler.handleJob(job: pendingJob(id: 2, action: .inProgress), runnerName: "vm-1")
        let job = await handler.job(id: 1)
        XCTAssertEqual(job?.sentToHost, "one")
        XCTAssertTrue(deliveryRequests.isEmpty)
    }

    private func smallRunner(_ id: Int, assigned: Int? = nil) -> ExecutorJobDTO {
        ExecutorJobDTO(
            id: id, action: .unknown, state: .active, labels: smallJobLabels.sorted(), didStart: true,
            cpu: 2, memory: 4_096, imageName: "image", vmName: "vm-\(id)", vmUUID: nil,
            queuedAt: nil, startedAt: nil, assignedJobId: assigned, vmState: assigned == nil ? "ready" : "running"
        )
    }

    private func swappedFleet() async -> (RouterJobHandler, StubReconciler) {
        let (handler, source) = await fleet()
        for id in [1, 2] {
            _ = await handler.dispatch(id: id, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await source.setOwnership(["one": [smallRunner(1), smallRunner(2)], "two": []])
        let event = RouterPendingJob(
            workflowJob: .init(id: 2, action: .inProgress, labels: smallJobLabels),
            headers: [:], bodyData: Data(), pinnedHostname: nil
        )
        await handler.handleJob(job: event, runnerName: "vm-1")
        await source.setOwnership(["one": [smallRunner(1, assigned: 2), smallRunner(2)], "two": []])
        return (handler, source)
    }

    func testDisplacedJobKeepsSpareThroughCreatorCompletionAndRetiresItOnItsOwnCompletion() async throws {
        let (handler, _) = await swappedFleet()
        await handler.updateStatus()
        await handler.handleJob(job: pendingJob(id: 2, action: .completed), runnerName: "vm-1")
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        let job = await handler.job(id: 1)
        XCTAssertEqual(job?.sentToHost, "one")
        XCTAssertEqual(deliveryRequests.count, 2)
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/retire") })

        await handler.handleJob(job: pendingJob(id: 1, action: .completed))
        let retirements = HandlerReconciliationURLProtocol.requests.filter { $0.path.hasSuffix("/retire") }
        XCTAssertEqual(retirements.map(\.path), ["/api/v1/jobs/2/retire"])
        let request = try XCTUnwrap(retirements.first)
        XCTAssertEqual(try JSONDecoder.api.decode(RetireRunnerRequest.self, from: request.body).vmName, "vm-2")
    }

    func testBorrowerCancellationOnlyRetiresSpecificSpare() async throws {
        let (handler, _) = await swappedFleet()
        let cancelled = try await handler.cancelJob(id: 1)
        XCTAssertTrue(cancelled)
        let requests = HandlerReconciliationURLProtocol.requests
        XCTAssertFalse(requests.contains { $0.path.hasSuffix("/cancel") })
        XCTAssertEqual(requests.filter { $0.path.hasSuffix("/retire") }.map(\.path), ["/api/v1/jobs/2/retire"])
        let running = await handler.job(id: 2)
        XCTAssertEqual(running?.action, .inProgress)
    }

    func testDisplacedJobRetriesWhenSpareExits() async {
        let (handler, source) = await swappedFleet()
        await source.setOwnership(["one": [smallRunner(1, assigned: 2)], "two": []])
        await handler.updateStatus()
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "one.test", "two.test"])
    }

    func testDisplacedJobOnlyBorrowsFromItsPinnedHost() async {
        let (pinned, owner) = await fleet()
        _ = await pinned.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "one", force: false)
        _ = await pinned.dispatch(id: 2, labels: smallJobLabels, pinnedHostname: "two", force: false)
        await owner.setOwnership(["one": [smallRunner(1, assigned: 2)], "two": [smallRunner(2)]])
        await pinned.updateStatus()
        let waiting = await pinned.job(id: 1)
        XCTAssertNil(waiting?.sentToHost)
    }

    func testRestartFindsSpareForDisplacedCreator() async {
        let source = StubReconciler(snapshot: snapshot(jobs: [queuedJob(id: 1, labels: smallJobLabels)]))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost(hostname: "one"), makeHost(hostname: "two")])
        await source.setOwnership(["one": [smallRunner(1, assigned: 2)], "two": [smallRunner(2)]])
        await source.setStatus(jobStatus(id: 1, labels: smallJobLabels))
        await handler.reconcileGitHubJobs()
        let recovered = await handler.job(id: 1)
        XCTAssertEqual(recovered?.sentToHost, "two")
        XCTAssertTrue(deliveryRequests.isEmpty)
    }

    func testTrackedJobUsesExactGitHubLabelsOnAssignment() async throws {
        let (handler, source) = await fleet()
        _ = await handler.dispatch(
            id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false, repository: "owner/repository"
        )
        let actual: Set<String> = ["tartelet", "image"]
        await source.setStatus(jobStatus(id: 1, status: "in_progress", labels: actual, runnerName: "vm-1"))
        await handler.reconcileGitHubJobs()
        let job = await handler.job(id: 1)
        XCTAssertEqual(job?.labels, actual.sorted())
        let event = try XCTUnwrap(HandlerReconciliationURLProtocol.requests.first { $0.path.hasSuffix("/runner-events") })
        XCTAssertEqual(try JSONDecoder.api.decode(RunnerEvent.self, from: event.body).labels, actual)
    }

    private func waitForPlacementChecks(_ handler: RouterJobHandler) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await !handler.checkingPlacements.isEmpty {
            guard ContinuousClock.now < deadline else { return XCTFail("Placement check did not finish") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func testMissingPlacementCheckDoesNotBlockNewWorkAndRechecksInventory() async throws {
        let (handler, source) = await fleet()
        _ = await handler.dispatch(
            id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false, repository: "owner/repository"
        )
        await handler.reconcilePlacements(now: .distantPast)
        await source.setStatus(jobStatus(id: 1))
        let lookup = expectation(description: "Verifying missing runner")
        let gate = ReconciliationGate(arrival: lookup)
        await source.setLookupGate(gate)
        let sent = expectation(description: "Unrelated job dispatched")
        let unrelated = Task { [smallJobLabels] in
            let result = await handler.dispatch(id: 2, labels: smallJobLabels, pinnedHostname: nil, force: false)
            if case .sent = result { sent.fulfill() }
        }
        await fulfillment(of: [lookup, sent], timeout: 3)
        await source.setOwnership(["one": [smallRunner(1), smallRunner(2)], "two": []])
        await gate.release()
        await unrelated.value
        try await waitForPlacementChecks(handler)
        XCTAssertEqual(deliveryRequests.count, 2)
        let restored = await handler.job(id: 1)
        XCTAssertEqual(restored?.sentToHost, "one")
    }

    func testMissingPlacementLookupFailureHoldsJobUntilVerified() async throws {
        let (handler, source) = await fleet()
        _ = await handler.dispatch(
            id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false, repository: "owner/repository"
        )
        await handler.reconcilePlacements(now: .distantPast)
        await source.setLookupFailure(true)
        await handler.updateStatus()
        try await waitForPlacementChecks(handler)
        XCTAssertEqual(deliveryRequests.count, 1)
        await source.setLookupFailure(false)
        await source.setStatus(jobStatus(id: 1))
        await handler.updateStatus()
        try await waitForPlacementChecks(handler)
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
    }

    func testMissingPlacementChecksAreBoundedAndRotatePastFailures() async throws {
        let (handler, source) = await fleet()
        HandlerReconciliationURLProtocol.setReply(502, hostname: "one.test")
        let limit = RouterJobHandler.Constants.maxPlacementChecks
        for id in 1...(limit + 1) {
            _ = await handler.dispatch(
                id: id, labels: smallJobLabels, pinnedHostname: nil, force: false, repository: "owner/repository"
            )
        }
        // Only the last job can be verified. Repeated errors for the others cannot starve it.
        await source.setStatus(jobStatus(id: limit + 1, status: "completed"))
        await handler.reconcilePlacements(now: .distantFuture)
        try await waitForPlacementChecks(handler)
        let attempts = await source.lookupCount
        XCTAssertEqual(attempts, limit)
        await handler.reconcilePlacements(now: .distantFuture)
        try await waitForPlacementChecks(handler)
        let completed = await handler.job(id: limit + 1)
        XCTAssertNil(completed)
    }
}
