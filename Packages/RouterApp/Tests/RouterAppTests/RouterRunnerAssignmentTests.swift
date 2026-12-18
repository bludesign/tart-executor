import Foundation
@testable import RouterApp
import TartCommon
import XCTest

extension RouterReconciliationTests {
    // GitHub gave job 1's VM to job 2 from another repository. The router missed
    // job 2's webhooks, so the executor knows the VM is busy but not its assignment.
    private func observedAssignmentFleet(
        trackedCreator: Bool = true, scannedAt: Date = Date()
    ) async -> (RouterJobHandler, StubReconciler) {
        let queued = queuedJob(id: 1)
        let observation = GitHubJobContext(
            workflowJobId: "2", repository: "owner/other", status: "in_progress",
            runnerName: "vm-a", observedAt: scannedAt, source: "github_api"
        )
        let source = StubReconciler(snapshot: GitHubQueuedJobsResponse(
            hostname: "one", jobs: [queued], scannedAt: scannedAt, repositoriesScanned: 2,
            truncated: false, warnings: [], rateLimitRemaining: nil, rateLimitResetAt: nil, runnerJobs: [observation]
        ))
        let handler = await makeHandler(reconciler: source, hosts: [
            makeHost(hostname: "one"), makeHost(hostname: "two", priority: 1)
        ])
        for name in ["one.test", "two.test"] {
            HandlerReconciliationURLProtocol.setStatus(hostStatus(activeMachines: 0), hostname: name)
        }
        if trackedCreator {
            _ = await handler.dispatch(
                id: queued.id, labels: Set(queued.labels), pinnedHostname: nil, force: false, repository: queued.repository
            )
        }
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a", vmState: "running")], "two": []])
        return (handler, source)
    }

    private func observedJobStatus(runnerName: String = "vm-a") -> GitHubJobStatusDTO {
        GitHubJobStatusDTO(
            id: 2, repository: "owner/other", status: "in_progress", labels: ["tartelet", "image"], runnerName: runnerName
        )
    }

    func testVerifiedRunnerObservationReplacesDisplacedVMOnce() async throws {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())

        await handler.reconcileGitHubJobs()
        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-a", vmState: "running")],
            "two": [executorJob(id: 1, vmName: "replacement", vmState: "ready")]
        ])
        await handler.reconcileGitHubJobs()

        let creator = await handler.job(id: 1)
        XCTAssertEqual(creator?.sentToHost, "two")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
        let payload = try JSONDecoder.api.decode(WebhookResponse.self, from: XCTUnwrap(deliveryRequests.last).body)
        XCTAssertEqual(payload.workflow_job.id, 1)
        XCTAssertEqual(payload.workflow_job.labels, Set(jobStatus(id: 1).labels))
        XCTAssertNil(payload.force)
        let requests = HandlerReconciliationURLProtocol.requests
        let event = try XCTUnwrap(requests.first { $0.hostname == "one.test" && $0.path.hasSuffix("/runner-events") })
        let assignment = try JSONDecoder.api.decode(RunnerEvent.self, from: event.body)
        XCTAssertEqual(assignment.jobId, 2)
        XCTAssertEqual(assignment.runnerName, "vm-a")
        XCTAssertEqual(assignment.labels, Set(observedJobStatus().labels))
        XCTAssertFalse(assignment.completed)
        XCTAssertFalse(requests.contains { $0.path.hasSuffix("/cancel") || $0.path.hasSuffix("/retire") })
    }

    func testRestartRecoversVerifiedDisplacementWithNeitherJobTracked() async {
        let (handler, source) = await observedAssignmentFleet(trackedCreator: false)
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())

        await handler.reconcileGitHubJobs()

        let creator = await handler.job(id: 1)
        XCTAssertEqual(creator?.sentToHost, "two")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["two.test"])
    }

    func testRunnerObservationRequiresExactAssignment() async {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(jobStatus(id: 1))

        // The first lookup for job 2 fails. Later replies disagree with the observation.
        await handler.reconcileGitHubJobs()
        await source.setStatus(observedJobStatus(runnerName: "different-vm"))
        await handler.reconcileGitHubJobs()
        await source.setStatus(jobStatus(id: 2, status: "in_progress", runnerName: "vm-a"))
        await handler.reconcileGitHubJobs()
        await source.setStatus(GitHubJobStatusDTO(
            id: 2, repository: "owner/other", status: "completed", labels: [], runnerName: "vm-a"
        ))
        await handler.reconcileGitHubJobs()

        let creator = await handler.job(id: 1)
        XCTAssertEqual(creator?.sentToHost, "one")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/runner-events") })
    }

    func testRunnerObservationDoesNotOverrideExistingAssignmentOrCleanup() async {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())
        for runner in [
            executorJob(id: 1, vmName: "vm-a", assignedJobId: 1, vmState: "running"),
            executorJob(id: 1, vmName: "vm-a", vmState: "stopping"),
            executorJob(id: 1, vmName: "vm-a", vmState: "cleanup_failed")
        ] {
            await source.setOwnership(["one": [runner], "two": []])
            await handler.reconcileGitHubJobs()
        }
        let lookupCount = await source.lookupCount
        XCTAssertEqual(lookupCount, 3)
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/runner-events") })
    }

    func testVerifiedAssignmentReusesCompatibleSpare() async {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())
        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-a", vmState: "activity_unknown")],
            "two": [executorJob(id: 2, vmName: "spare", vmState: "ready")]
        ])

        await handler.reconcileGitHubJobs()
        await handler.updateStatus()

        let creator = await handler.job(id: 1)
        XCTAssertEqual(creator?.sentToHost, "two")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
    }

    func testStaleRunnerScanDoesNotDisplaceCreator() async {
        let (handler, source) = await observedAssignmentFleet(scannedAt: Date().addingTimeInterval(-300))
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())

        await handler.reconcileGitHubJobs()

        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/runner-events") })
    }

    func testDisplacedCreatorWaitsForExactQueuedStatus() async {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(observedJobStatus())

        await handler.reconcileGitHubJobs()
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])

        await source.setStatus(jobStatus(id: 1))
        await handler.reconcileGitHubJobs()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test", "two.test"])
    }

    func testCompletionDuringAssignmentCheckDoesNotResurrectEitherJob() async {
        for completedID in [1, 2] {
            HandlerReconciliationURLProtocol.reset()
            let (handler, source) = await observedAssignmentFleet()
            await source.setStatus(jobStatus(id: 1))
            await source.setStatus(observedJobStatus())
            let started = expectation(description: "Checking the other job's runner")
            let gate = ReconciliationGate(arrival: started)
            await source.setLookupGate(gate, for: 2)
            let recovery = Task { await handler.reconcileGitHubJobs() }
            await fulfillment(of: [started], timeout: 3)

            await handler.handleJob(job: pendingJob(id: completedID, action: .completed))
            await gate.release()
            await recovery.value

            let completed = await handler.job(id: completedID)
            XCTAssertNil(completed)
            XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
            XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/runner-events") })
        }
    }

    func testDisplacedJobWaitsForFreshInventoryAndAdoptsExistingReplacement() async {
        let (handler, source) = await observedAssignmentFleet()
        await source.setStatus(jobStatus(id: 1))
        await source.setStatus(observedJobStatus())
        let started = expectation(description: "Checking the other job's runner")
        let gate = ReconciliationGate(arrival: started)
        await source.setLookupGate(gate, for: 2)
        let recovery = Task { await handler.reconcileGitHubJobs() }
        await fulfillment(of: [started], timeout: 3)
        await source.setOwnershipFailure(true)
        await gate.release()
        await recovery.value
        await handler.updateStatus()
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])

        await source.setOwnership([
            "one": [executorJob(id: 1, vmName: "vm-a", assignedJobId: 2, vmState: "running")],
            "two": [executorJob(id: 1, vmName: "replacement", vmState: "ready")]
        ])
        await source.setOwnershipFailure(false)
        await handler.updateStatus()
        let creator = await handler.job(id: 1)
        XCTAssertEqual(creator?.sentToHost, "two")
        XCTAssertEqual(deliveryRequests.map(\.hostname), ["one.test"])
    }
}
