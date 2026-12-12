@testable import ExecutorApp
import FlyingFox
import Foundation
import GitHubDomain
import LoggingDomain
import TartCommon
import VirtualMachineDomain
import XCTest

final class ObservationAPITests: XCTestCase {
    func testPauseRequiresAuthenticationAndBooleanState() async {
        let server = makeServer()
        let denied = await server.pauseResponse(for: request(path: "/api/v1/pause", body: Data(#"{"paused":true}"#.utf8)))
        XCTAssertEqual(denied.statusCode, .unauthorized)
        for body in ["{}", #"{"paused":"false"}"#, "bad JSON"] {
            let response = await server.pauseResponse(for: request(path: "/api/v1/pause", body: Data(body.utf8), token: "test-token"))
            XCTAssertEqual(response.statusCode, .badRequest)
        }
        let status = await server.jobHandler.jobStatus
        XCTAssertFalse(status.paused)
    }

    func testPauseIsIdempotentAndResetsOnRestart() async throws {
        let server = makeServer()
        for paused in [true, true, false, false, true] {
            let body = try JSONEncoder.api.encode(ExecutorPauseState(paused: paused))
            let response = await server.pauseResponse(for: request(path: "/api/v1/pause", body: body, token: "test-token"))
            XCTAssertEqual(response.statusCode, .ok)
            let state = try await JSONDecoder.api.decode(ExecutorPauseState.self, from: response.bodyData)
            let status = await server.jobHandler.jobStatus
            XCTAssertEqual(state.paused, paused)
            XCTAssertEqual(status.paused, paused)
        }
        let restarted = await makeServer().jobHandler.jobStatus
        XCTAssertFalse(restarted.paused)
    }

    func testPausedDispatchRejectsForceWithoutQueuing() async throws {
        let server = makeServer()
        await server.jobHandler.setPaused(true)
        for force in [false, true] {
            let dispatch = ExecutorDispatchRequest(id: 42, labels: ["runner", "image"], force: force)
            let body = try JSONEncoder.api.encode(dispatch)
            let response = await server.dispatchResponse(for: request(path: "/api/v1/jobs/dispatch", body: body, token: "test-token"))
            XCTAssertEqual(response.statusCode, .conflict)
            let result = try await JSONDecoder.api.decode(ExecutorDispatchResponse.self, from: response.bodyData)
            XCTAssertEqual(result.reason, .paused)
            XCTAssertEqual(result.forced, force)
            XCTAssertFalse(result.started)
        }
        let jobs = await server.jobHandler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testConcurrentDispatchesShareOneReservationAndReportItsPlan() async throws {
        let server = ExecutorServer(logger: APILogger(), virtualMachineProvider: LifecycleStore(), settings: APISettings())
        let dispatch = ExecutorDispatchRequest(id: 42, labels: ["runner", "image", "cpu:3", "memory:6144"], force: false)
        let body = try JSONEncoder.api.encode(dispatch)
        let first = request(path: "/api/v1/jobs/dispatch", body: body, token: "test-token")
        let second = request(path: "/api/v1/jobs/dispatch", body: body, token: "test-token")
        async let firstResponse = server.dispatchResponse(for: first)
        async let secondResponse = server.dispatchResponse(for: second)
        let responses = await [firstResponse, secondResponse]
        let status = await server.jobHandler.jobStatus
        await server.jobHandler.cancelAll()

        XCTAssertEqual(status.virtualMachines, 1)
        XCTAssertEqual(status.cpuUsed, 3)
        XCTAssertEqual(status.memoryUsed, 6_144)
        let accepted = try XCTUnwrap(responses.first { $0.statusCode == .ok })
        let rejected = try XCTUnwrap(responses.first { $0.statusCode == .conflict })
        let started = try await JSONDecoder.api.decode(ExecutorDispatchResponse.self, from: accepted.bodyData)
        let duplicate = try await JSONDecoder.api.decode(ExecutorDispatchResponse.self, from: rejected.bodyData)
        XCTAssertTrue(started.started)
        XCTAssertEqual(started.imageName, "image")
        XCTAssertEqual(started.cpu, 3)
        XCTAssertEqual(started.memory, 6_144)
        XCTAssertEqual(duplicate.reason, .virtualMachineExists)
        XCTAssertEqual(duplicate.vmName, started.vmName)
    }

    func testRunnerEventsRequireAuthenticationAndValidIdentity() async throws {
        let server = makeServer()
        let path = "/api/v1/github/runner-events"
        let denied = await server.runnerEventResponse(for: request(path: path, body: Data()))
        XCTAssertEqual(denied.statusCode, .unauthorized)
        for event in [RunnerEvent(jobId: 0, runnerName: "vm", completed: true), RunnerEvent(jobId: 1, runnerName: "", completed: false)] {
            let body = try JSONEncoder.api.encode(event)
            let response = await server.runnerEventResponse(for: request(path: path, body: body, token: "test-token"))
            XCTAssertEqual(response.statusCode, .badRequest)
        }
        let body = try JSONEncoder.api.encode(RunnerEvent(jobId: 1, runnerName: "absent", completed: false))
        let response = await server.runnerEventResponse(for: request(path: path, body: body, token: "test-token"))
        XCTAssertEqual(response.statusCode, .ok)
        let jobs = await server.jobHandler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testRouterOverrideRequiresManagementAuthorization() async throws {
        let server = makeServer()
        await server.jobHandler.rememberTerminal(42)
        let payload = WebhookResponse.WorkflowJobResponse(id: 42, labels: ["runner", "image"])
        let forced = try JSONEncoder.api.encode(WebhookResponse(action: .queued, workflow_job: payload, force: true))
        let denied = await server.routerResponse(for: request(path: "/router", body: forced))
        XCTAssertEqual(denied.statusCode, .unauthorized)
        let normal = try JSONEncoder.api.encode(WebhookResponse(action: .queued, workflow_job: payload))
        let blocked = await server.routerResponse(for: request(path: "/router", body: normal))
        XCTAssertEqual(blocked.statusCode, .conflict)
        let retry = await server.routerResponse(for: request(path: "/router", body: forced, token: "test-token"))
        XCTAssertEqual(retry.statusCode, .ok)
    }

    func testForceCannotOverrideInvalidResources() async throws {
        let server = makeServer()
        let dispatch = ExecutorDispatchRequest(id: 42, labels: ["runner", "image", "memory:-1"], force: true)
        let body = try JSONEncoder.api.encode(dispatch)
        let result = await server.dispatchResponse(for: request(path: "/api/v1/jobs/dispatch", body: body, token: "test-token"))
        XCTAssertEqual(result.statusCode, .unprocessableContent)
        let jobs = await server.jobHandler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testAuthenticationPrecedesObservationProcessing() async throws {
        let server = makeServer()
        let response = await server.jobObservationsResponse(for: request(body: Data("bad JSON".utf8)))
        XCTAssertEqual(response.statusCode, .unauthorized)
    }

    func testAuthorizedObservationNeverCreatesJobOrVM() async throws {
        let server = makeServer()
        let body = try JSONEncoder.api.encode(GitHubJobObservationsRequest(jobs: [
            .init(workflowJobId: "9000000001", status: "in_progress", runnerName: "unknown-vm")
        ]))
        let response = await server.jobObservationsResponse(for: request(body: body, token: "test-token"))
        XCTAssertEqual(response.statusCode, .ok)
        let jobs = await server.jobHandler.jobsSnapshot()
        XCTAssertTrue(jobs.isEmpty)
        let status = await server.jobHandler.jobStatus
        XCTAssertEqual(status.virtualMachines, 0)
    }

    func testInvalidObservationIDsAndOversizedBatchesAreRejected() async throws {
        let server = makeServer()
        for jobs in [
            [GitHubJobContext(workflowJobId: "-1")],
            [GitHubJobContext(workflowJobId: "0001")],
            Array(repeating: GitHubJobContext(workflowJobId: "1"), count: 1_001)
        ] {
            let body = try JSONEncoder.api.encode(GitHubJobObservationsRequest(jobs: jobs))
            let response = await server.jobObservationsResponse(for: request(body: body, token: "test-token"))
            XCTAssertEqual(response.statusCode, .badRequest)
        }
    }

    private func request(path: String = "/api/v1/github/job-observations", body: Data, token: String? = nil) -> HTTPRequest {
        HTTPRequest(
            method: .POST, version: .http11, path: path, query: [],
            headers: token.map { [.authorization: "Bearer \($0)"] } ?? [:], body: body
        )
    }

    private func makeServer() -> ExecutorServer {
        ExecutorServer(logger: APILogger(), virtualMachineProvider: APIProvider(), settings: APISettings())
    }
}

private struct APISettings: ExecutorServerSettings {
    let numberOfMachines = 2
    let runnerLabels = "runner"
    let webhookPort = 0
    let routerUrl: String? = nil
    let localUrl: String? = nil
    let isHeadless = true
    let isInsecure = false
    let insecureDomains = [String]()
    let netBridgedAdapter: String? = nil
    let defaultCpu: Int? = 2
    let defaultMemory: Int? = 4_096
    let hostname = "test-host"
    let cpuLimit = 8
    let totalMemory = 16_384
    let loggingEndpoint: String? = nil
    let apiToken: String? = "test-token"
    let gitHubScan = GitHubScanConfiguration()
}

private final class APILogger: Logger {
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
}

private final class APIProvider: VirtualMachineProvider {
    func createVirtualMachine(
        imageName _: String, name _: String, runnerLabels _: String?, isInsecure _: Bool, cpu _: Int?, memory _: Int?
    ) async throws -> VirtualMachine { throw CocoaError(.featureUnsupported) }
    func removeVirtualMachines(namePrefix _: String) async throws -> [String] { [] }
    func listVirtualMachines() async throws -> [String] { [] }
    func listVirtualMachineDetails() async throws -> [VirtualMachineListItem] { [] }
    func hostDiskUsage() -> TartDiskUsage? { nil }
    func deleteVirtualMachine(name _: String) async throws {}
    func pullImage(name _: String, isInsecure _: Bool) async throws {}
    func ipAddress(ofVirtualMachineNamed _: String) async throws -> String { "" }
}
