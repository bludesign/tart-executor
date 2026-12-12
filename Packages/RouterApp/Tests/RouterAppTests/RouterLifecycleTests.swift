import Foundation
@testable import RouterApp
import TartCommon
import XCTest

extension RouterReconciliationTests {
    var smallJobLabels: Set<String> { ["tartelet", "image", "cpu:2", "memory:4096"] }
    var deliveryRequests: [HandlerReconciliationURLProtocol.CapturedRequest] {
        HandlerReconciliationURLProtocol.requests.filter { $0.path == "/router" }
    }

    func fleet(sendGate: ReconciliationGate? = nil) async -> (RouterJobHandler, StubReconciler) {
        let reconciler = StubReconciler(snapshot: snapshot(jobs: []))
        let handler = await makeHandler(reconciler: reconciler, hosts: [
            makeHost(hostname: "one"), makeHost(hostname: "two", priority: 1)
        ], sendGate: sendGate)
        for name in ["one.test", "two.test"] {
            HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0), hostname: name)
        }
        return (handler, reconciler)
    }

    func testOnlyManualForceSendsAuthorizedOverride() async throws {
        let source = StubReconciler(snapshot: snapshot(jobs: []))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost()])
        let small: Set<String> = ["tartelet", "image", "cpu:2"]
        let body = try JSONEncoder.api.encode(WebhookResponse(
            action: .queued, workflow_job: .init(id: 1, labels: small), force: true
        ))
        await handler.handleJob(job: RouterPendingJob(
            workflowJob: .init(id: 1, action: .queued, labels: small), headers: [.authorization: "Bearer external"],
            bodyData: body, pinnedHostname: nil
        ))
        _ = await handler.dispatch(id: 2, labels: small, pinnedHostname: "executor", force: true)

        let requests = HandlerReconciliationURLProtocol.requests.filter { $0.path == "/router" }
        let deliveries = try requests.map { try JSONDecoder.api.decode(WebhookResponse.self, from: $0.body) }
        XCTAssertEqual(deliveries.map(\.force), [nil, true])
        XCTAssertEqual(requests.map(\.authorization), [nil, "Bearer executor-token"])
    }

    func testCancellationByIDOnlyContactsConfirmedOwner() async throws {
        let (handler, source) = await fleet()
        for id in [1, 2] {
            _ = await handler.dispatch(id: id, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-a", assignedJobId: 2, vmState: "running")],
            "two": [executorJob(id: 2, vmName: "vm-b", assignedJobId: 1, vmState: "running")]
        ])

        let result = try await handler.cancelJob(id: 1)

        XCTAssertTrue(result)
        let cancellations = HandlerReconciliationURLProtocol.requests.filter { $0.path.hasSuffix("/cancel") }
        XCTAssertEqual(cancellations.map(\.hostname), ["two.test"])
        XCTAssertEqual(cancellations.map(\.path), ["/api/v1/jobs/1/cancel"])
        XCTAssertEqual(cancellations.first?.authorization, "Bearer executor-token")
        let jobs = await handler.jobsSnapshot()
        XCTAssertEqual(jobs.map(\.id), [2])
    }

    func testCancellationNeverGuessesLegacyOrBusyRunnerOwnership() async throws {
        let (handler, source) = await fleet()
        for id in [1, 2] {
            _ = await handler.dispatch(id: id, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await source.setOwnership([
            "one": [
                executorJob(id: 1, vmName: "legacy"),
                executorJob(id: 2, vmName: "vm-b", assignedJobId: 3, vmState: "running")
            ],
            "two": []
        ])

        do {
            _ = try await handler.cancelJob(id: 1)
            XCTFail("Legacy executor could not confirm ownership")
        } catch {}
        _ = try await handler.cancelJob(id: 2)
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/cancel") })
    }

    func testBulkCancelWithdrawsQueuedWorkAcrossResumeAndReportsPartialFailure() async {
        let (handler, _) = await fleet()
        for name in ["one.test", "two.test"] {
            HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0, paused: true), hostname: name)
        }
        _ = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        HandlerReconciliationURLProtocol.setReply(503, hostname: "one.test", path: "/api/v1/jobs/cancel")
        let cancelled = await handler.cancelJobsWithLabels(smallJobLabels)
        XCTAssertNil(cancelled)
        HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0), hostname: "one.test")
        await handler.updateStatus()
        let job = await handler.job(id: 1)
        XCTAssertNil(job)
        XCTAssertTrue(deliveryRequests.isEmpty)
        let cancellations = HandlerReconciliationURLProtocol.requests.filter { $0.path == "/api/v1/jobs/cancel" }
        XCTAssertEqual(cancellations.count, 2)
        XCTAssertTrue(cancellations.allSatisfy { $0.authorization == "Bearer executor-token" })
    }

    func testBulkCancellationRequiresExactAssignmentAcknowledgment() async {
        let (handler, _) = await fleet()
        let running = pendingJob(id: 7, action: .inProgress)
        let labels = running.workflowJob.labels
        await handler.handleJob(job: running, runnerName: "vm-1")
        HandlerReconciliationURLProtocol.setCancelledAssignments([6])
        let unconfirmed = await handler.cancelJobsWithLabels(labels)
        XCTAssertNil(unconfirmed)
        let suspended = await handler.job(id: 7)
        XCTAssertEqual(suspended?.cancellationRequested, true)
        HandlerReconciliationURLProtocol.setCancelledAssignments([7])
        let retried = await handler.cancelJobsWithLabels(labels)
        XCTAssertEqual(retried, true)
        let removed = await handler.job(id: 7)
        XCTAssertNil(removed)
    }

    func testBulkCancellationBlocksForceDuringAdmission() async {
        let sendStarted = expectation(description: "Executor send started")
        let gate = ReconciliationGate(arrival: sendStarted)
        let (handler, _) = await fleet(sendGate: gate)
        let delivery = Task { [smallJobLabels] in
            await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await fulfillment(of: [sendStarted], timeout: 3)
        let cancel = Task { [smallJobLabels] in await handler.cancelJobsWithLabels(smallJobLabels) }
        let deadline = Date().addingTimeInterval(3)
        while await handler.job(id: 1)?.cancellationRequested != true, Date() < deadline { await Task.yield() }
        let suspended = await handler.job(id: 1)
        XCTAssertEqual(suspended?.cancellationRequested, true)
        let forced = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
        await gate.release()
        _ = await delivery.value
        let cancelled = await cancel.value
        guard case .skippedAlreadyTracked = forced else { return XCTFail("Force bypassed label cancellation") }
        XCTAssertEqual(cancelled, true)
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        let removed = await handler.job(id: 1)
        XCTAssertNil(removed)
    }

    func testUnknownCompletionDoesNotCancelMatchingRunners() async {
        let (handler, _) = await fleet()
        await handler.handleJob(job: pendingJob(id: 7, action: .completed))
        XCTAssertTrue(HandlerReconciliationURLProtocol.requests.allSatisfy { $0.path == "/status" })
    }

    func testCompletionDuringDispatchRetiresOnlyExactIdleGeneration() async throws {
        let sendStarted = expectation(description: "Executor send started")
        let gate = ReconciliationGate(arrival: sendStarted)
        let (handler, source) = await fleet(sendGate: gate)
        let delivery = Task { [smallJobLabels] in
            await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await fulfillment(of: [sendStarted], timeout: 3)
        await handler.handleJob(job: pendingJob(id: 1, action: .completed))
        await source.setOwnership([
            "one": [
                executorJob(id: 1, vmName: "vm-a", vmState: "ready"),
                executorJob(id: 2, vmName: "vm-b", vmState: "ready")
            ],
            "two": []
        ])
        await gate.release()
        _ = await delivery.value

        let requests = HandlerReconciliationURLProtocol.requests
        XCTAssertFalse(requests.contains { $0.path.hasSuffix("/cancel") })
        let retirements = requests.filter { $0.path.hasSuffix("/retire") }
        XCTAssertEqual(retirements.map(\.path), ["/api/v1/jobs/1/retire"])
        let request = try XCTUnwrap(retirements.first)
        XCTAssertEqual(request.authorization, "Bearer executor-token")
        XCTAssertEqual(try JSONDecoder.api.decode(RetireRunnerRequest.self, from: request.body).vmName, "vm-a")
    }

    func testConfirmedDisplacementSkipsCreatorHostEvenWithFreeCapacity() async throws {
        let (handler, source) = await fleet()
        _ = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a")], "two": []])
        await handler.handleJob(job: pendingJob(id: 2, action: .inProgress), runnerName: "vm-a")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
        let events = HandlerReconciliationURLProtocol.requests.filter { $0.path == "/api/v1/github/runner-events" }
        XCTAssertEqual(events.count, 2)
        for request in events {
            XCTAssertEqual(request.authorization, "Bearer executor-token")
            let event = try JSONDecoder.api.decode(RunnerEvent.self, from: request.body)
            XCTAssertEqual(event.jobId, 2)
            XCTAssertEqual(event.runnerName, "vm-a")
            XCTAssertFalse(event.completed)
            XCTAssertEqual(event.labels, pendingJob(id: 2, action: .inProgress).workflowJob.labels)
        }
    }

    func testLostResponseDoesNotDispatchAgainWhenInventoryShowsAcceptance() async {
        let (handler, source) = await fleet()
        HandlerReconciliationURLProtocol.setReply(0, hostname: "one.test")
        let outcome = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        guard case .uncertain(hostname: "one") = outcome else { return XCTFail("Expected uncertain dispatch") }
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        let unresolved = await handler.job(id: 1)
        XCTAssertEqual(unresolved?.uncertainHost, "one")
        await source.setOwnershipFailure(true)
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        await source.setOwnershipFailure(false)
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a")], "two": []])
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        let job = await handler.job(id: 1)
        XCTAssertEqual(job?.sentToHost, "one")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
    }

    func testConfirmedAbsenceRespectsPinAfterAmbiguousGatewayFailure() async {
        let (handler, _) = await fleet()
        HandlerReconciliationURLProtocol.setReply(502, hostname: "two.test")
        let result = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: false)
        guard case .uncertain(hostname: "two") = result else { return XCTFail("Expected uncertain dispatch") }
        HandlerReconciliationURLProtocol.setReply(200, hostname: "two.test")
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["two.test", "two.test"])
    }

    func testExplicitRejectionCanImmediatelyFallThrough() async {
        let (handler, _) = await fleet()
        HandlerReconciliationURLProtocol.setReply(409, hostname: "one.test")
        let result = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        guard case .sent(hostname: "two") = result else { return XCTFail("Expected immediate fallback") }
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
    }

    func testLostPlacementUsesInventoryEvenWhenAggregateCountsMatch() async throws {
        let (handler, source) = await fleet()
        for id in [1, 2] {
            _ = await handler.dispatch(id: id, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await source.setOwnership([
            "one": [executorJob(id: 2, vmName: "retained"), executorJob(id: 90, vmName: "unrelated")],
            "two": []
        ])
        await handler.updateStatus()
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()

        let deliveries = try deliveryRequests.map { try JSONDecoder.api.decode(WebhookResponse.self, from: $0.body) }
        XCTAssertEqual(deliveries.map(\.workflow_job.id), [1, 2, 1])
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "one.test", "two.test"])
    }

    func testInvalidResourceLabelsCannotQueueThroughManualDispatchOrRecovery() async {
        let invalid = smallJobLabels.union(["cpu:4"])
        let source = StubReconciler(snapshot: snapshot(jobs: [queuedJob(id: 9, labels: invalid)]))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost()])
        await source.setStatus(jobStatus(id: 9, labels: invalid))
        let outcome = await handler.dispatch(id: 1, labels: invalid, pinnedHostname: nil, force: true)
        guard case .invalidResources = outcome else { return XCTFail("Expected resource validation") }
        await handler.reconcileGitHubJobs()
        let jobs = await handler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
        XCTAssertTrue(deliveryRequests.isEmpty)
    }
}

extension RouterReconciliationTests {
    func testCancelDuringAdmissionWaitsForExecutorAndFailedCancelCanBeRetried() async throws {
        let sendStarted = expectation(description: "Executor send started")
        let gate = ReconciliationGate(arrival: sendStarted)
        let (handler, source) = await fleet(sendGate: gate)
        let delivery = Task { [smallJobLabels] in
            await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        }
        await fulfillment(of: [sendStarted], timeout: 3)
        let cancelPath = "/api/v1/jobs/1/cancel"
        HandlerReconciliationURLProtocol.setReply(409, hostname: "one.test", path: cancelPath)
        let cancel = Task { try await handler.cancelJob(id: 1) }
        let deadline = Date().addingTimeInterval(3)
        while await handler.job(id: 1)?.cancellationRequested != true, Date() < deadline { await Task.yield() }
        let requested = await handler.job(id: 1)?.cancellationRequested
        XCTAssertEqual(requested, true)
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path == cancelPath })
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a", vmState: "ready")], "two": []])
        await gate.release()
        _ = await delivery.value
        do {
            _ = try await cancel.value
            XCTFail("An executor rejection must be reported")
        } catch {}

        let pending = await handler.job(id: 1)
        XCTAssertNotNil(pending)
        await source.setOwnership(["one": [], "two": []])
        await handler.updateStatus()
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.count, 1)
        HandlerReconciliationURLProtocol.setReply(200, hostname: "one.test", path: cancelPath)
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a", vmState: "ready")], "two": []])
        let result = try await handler.cancelJob(id: 1)
        XCTAssertTrue(result)
        let cancellations = HandlerReconciliationURLProtocol.requests.filter { $0.path == cancelPath }
        XCTAssertEqual(cancellations.map(\.hostname), ["one.test", "one.test"])
        let job = await handler.job(id: 1)
        XCTAssertNil(job)
    }

    func testLockedCreatorBlocksFallbackUntilCleanupIsConfirmed() async {
        let (handler, source) = await fleet()
        HandlerReconciliationURLProtocol.setReply(423, hostname: "one.test")
        let outcome = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: nil, force: false)
        guard case .uncertain(hostname: "one") = outcome else { return XCTFail("Expected cleanup hold") }
        for state in ["stopping", "cleanup_failed"] {
            await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a", vmState: state)], "two": []])
            await handler.updateStatus()
            await handler.reconcilePlacements(now: .distantFuture)
            await handler.updateStatus()
            let held = await handler.job(id: 1)
            XCTAssertEqual(held?.uncertainHost, "one")
            XCTAssertNil(held?.sentToHost)
            let forced = await handler.dispatch(id: 1, labels: smallJobLabels, pinnedHostname: "two", force: true)
            guard case .uncertain(hostname: "one") = forced else { return XCTFail("Force bypassed cleanup") }
            XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        }
        await source.setOwnership(["one": [], "two": []])
        await handler.updateStatus()
        await handler.reconcilePlacements(now: .distantFuture)
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
    }

    func testRestartRecoversDisplacedCreatorButNotActualAssignedJob() async {
        let source = StubReconciler(snapshot: snapshot(jobs: [queuedJob(id: 1), queuedJob(id: 2)]))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost(hostname: "one"), makeHost(hostname: "two")])
        for id in [1, 2] { await source.setStatus(jobStatus(id: id)) }
        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-a", assignedJobId: 2, vmState: "running")], "two": []
        ])
        await handler.reconcileGitHubJobs()
        let jobs = await handler.jobsSnapshot()
        XCTAssertEqual(jobs.map(\.id), [1])
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["two.test"])
    }

    func testFreshLookupForMissedWebhookSendsOnlyExactRunnerEvents() async throws {
        let source = StubReconciler(snapshot: snapshot(jobs: (1...3).map { queuedJob(id: $0) }))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost()])
        await source.setStatus(jobStatus(id: 1, status: "in_progress", runnerName: "vm-a"))
        await source.setStatus(jobStatus(id: 2, status: "completed", runnerName: "vm-b"))
        await source.setStatus(jobStatus(id: 3, status: "completed"))
        await handler.reconcileGitHubJobs()
        let requests = HandlerReconciliationURLProtocol.requests
        let events = try requests.filter { $0.path.hasSuffix("/runner-events") }.map { request in
            try JSONDecoder.api.decode(RunnerEvent.self, from: request.body)
        }
        XCTAssertEqual(events.map(\.jobId), [1, 2])
        XCTAssertEqual(events.map(\.runnerName), ["vm-a", "vm-b"])
        XCTAssertEqual(events.map(\.completed), [false, true])
        XCTAssertEqual(events.map(\.labels), [1, 2].map { Set(jobStatus(id: $0).labels) })
        XCTAssertTrue(deliveryRequests.isEmpty)
        XCTAssertFalse(requests.contains { $0.path.hasSuffix("/cancel") || $0.path.hasSuffix("/retire") })
    }
}
