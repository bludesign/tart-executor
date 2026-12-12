import Foundation
@testable import RouterApp
import TartCommon
import XCTest

extension RouterReconciliationTests {
    func testRetryAfterLostCancellationReplyRequiresCompleteInventory() async throws {
        let (handler, source) = await fleet()
        let assignment = executorJob(id: 1, vmName: "vm-a", assignedJobId: 7, vmState: "running")
        await source.setOwnership(["one": [assignment], "two": []])
        await handler.handleJob(job: pendingJob(id: 7, action: .inProgress), runnerName: "vm-a")
        let path = "/api/v1/jobs/7/cancel"
        HandlerReconciliationURLProtocol.setReply(0, hostname: "one.test", path: path)
        let first = try? await handler.cancelJob(id: 7)
        XCTAssertNil(first)

        await source.setOwnership(["two": []])
        let partial = try? await handler.cancelJob(id: 7)
        XCTAssertNil(partial)
        let suspended = await handler.job(id: 7)
        XCTAssertEqual(suspended?.cancellationRequested, true)

        await source.setOwnership(["one": [], "two": []])
        let retried = try await handler.cancelJob(id: 7)
        XCTAssertTrue(retried)
        let remaining = await handler.job(id: 7)
        XCTAssertNil(remaining)
        let cancellations = HandlerReconciliationURLProtocol.requests.filter { $0.path == path }
        XCTAssertEqual(cancellations.map(\.hostname), ["one.test"])
    }

    func testMissingRunnerWithoutPriorCancellationIsNotConfirmation() async {
        let (handler, _) = await fleet()
        await handler.handleJob(job: pendingJob(id: 7, action: .inProgress), runnerName: "unknown")
        for _ in 0..<2 {
            let result = try? await handler.cancelJob(id: 7)
            XCTAssertNil(result)
        }
        let job = await handler.job(id: 7)
        XCTAssertEqual(job?.cancellationRequested, true)
        XCTAssertFalse(HandlerReconciliationURLProtocol.requests.contains { $0.path.hasSuffix("/cancel") })
    }

    func testLostReplyCannotConfirmCancellationOfADifferentRunner() async {
        let (handler, source) = await fleet()
        await source.setOwnership(["one": [executorJob(id: 1, vmName: "vm-a", assignedJobId: 7, vmState: "running")], "two": []])
        await handler.handleJob(job: pendingJob(id: 7, action: .inProgress), runnerName: "vm-a")
        HandlerReconciliationURLProtocol.setReply(0, hostname: "one.test", path: "/api/v1/jobs/7/cancel")
        let first = try? await handler.cancelJob(id: 7)
        XCTAssertNil(first)
        await source.setOwnership(["one": [], "two": []])
        await handler.handleJob(job: pendingJob(id: 7, action: .inProgress), runnerName: "vm-b")
        let retry = try? await handler.cancelJob(id: 7)
        XCTAssertNil(retry)
        let job = await handler.job(id: 7)
        XCTAssertEqual(job?.cancellationRequested, true)
    }

    func testPartialLabelConflictRetainsOnlyUnconfirmedAssignments() async {
        let source = StubReconciler(snapshot: snapshot(jobs: []))
        let handler = await makeHandler(reconciler: source, hosts: [makeHost()])
        let first = pendingJob(id: 7, action: .inProgress)
        let labels = first.workflowJob.labels
        await handler.handleJob(job: first, runnerName: "vm-a")
        await handler.handleJob(job: pendingJob(id: 8, action: .inProgress), runnerName: "vm-b")
        let path = "/api/v1/jobs/cancel"
        HandlerReconciliationURLProtocol.setReply(409, hostname: "executor.test", path: path)
        HandlerReconciliationURLProtocol.setCancelledAssignments([7])

        let partial = await handler.cancelJobsWithLabels(labels)
        XCTAssertNil(partial)
        let remaining = await handler.jobsSnapshot()
        XCTAssertEqual(remaining.map(\.id), [8])
        XCTAssertEqual(remaining.first?.cancellationRequested, true)

        HandlerReconciliationURLProtocol.setReply(200, hostname: "executor.test", path: path)
        HandlerReconciliationURLProtocol.setCancelledAssignments([8])
        let retried = await handler.cancelJobsWithLabels(labels)
        XCTAssertEqual(retried, true)
        let finished = await handler.jobsSnapshot()
        XCTAssertTrue(finished.isEmpty)
    }
}
