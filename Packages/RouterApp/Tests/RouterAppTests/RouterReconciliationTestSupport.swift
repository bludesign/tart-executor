import Foundation
import LoggingDomain
@testable import RouterApp
import Synchronization
import TartCommon
import XCTest

actor StubReconciler: RouterGitHubReconciling {
    private let snapshot: GitHubQueuedJobsResponse
    private var statuses = [Int: GitHubJobStatusDTO]()
    private var scanFails = false
    private var lookupFails = false
    private var ownershipFails = false
    private var ownership: [String: [ExecutorJobDTO]]?
    private var lookupGate: ReconciliationGate?
    private var gatedJobID: Int?
    private(set) var lookupCount = 0

    init(snapshot: GitHubQueuedJobsResponse) { self.snapshot = snapshot }

    func setStatus(_ status: GitHubJobStatusDTO) { statuses[status.id] = status }
    func setScanFailure(_ fail: Bool) { scanFails = fail }
    func setLookupFailure(_ fail: Bool) { lookupFails = fail }
    func setLookupGate(_ gate: ReconciliationGate, for id: Int? = nil) {
        lookupGate = gate
        gatedJobID = id
    }
    func setOwnership(_ jobs: [String: [ExecutorJobDTO]]) { ownership = jobs }
    func setOwnershipFailure(_ fail: Bool) { ownershipFails = fail }
    func setDefaultOwnership(hostnames: [String]) {
        if ownership == nil { ownership = Dictionary(uniqueKeysWithValues: hostnames.map { ($0, []) }) }
    }

    func executorJobs() async throws -> [String: [ExecutorJobDTO]] {
        if ownershipFails { throw ReconciliationTestError.httpStatus(503) }
        return ownership ?? [:]
    }

    func queuedJobs() async throws -> GitHubQueuedJobsResponse {
        if scanFails { throw ReconciliationTestError.httpStatus(403) }
        return snapshot
    }

    func job(id: Int, repository _: String) async throws -> GitHubJobStatusDTO {
        lookupCount += 1
        if lookupFails { throw ReconciliationTestError.httpStatus(403) }
        guard let status = statuses[id] else { throw ReconciliationTestError.httpStatus(404) }
        if let gate = lookupGate, gatedJobID == nil || gatedJobID == id {
            lookupGate = nil
            await gate.wait()
        }
        return status
    }
}

enum ReconciliationTestError: Error {
    case httpStatus(Int)
}

actor ReconciliationGate {
    private let arrival: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(arrival: XCTestExpectation) { self.arrival = arrival }

    /// Hold the first reply after the executor has accepted the job, without blocking URLSession.
    nonisolated func delayedAdmission(in session: URLSession) -> RouterJobHandler.AdmissionRequest {
        { request in
            let (_, response) = try await session.data(for: request)
            await self.wait()
            return response
        }
    }

    func wait() async {
        guard !released, continuation == nil else { return }
        arrival.fulfill()
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

final class ReconciliationLogger: Logger {
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
}

final class HandlerReconciliationURLProtocol: URLProtocol {
    struct CapturedRequest {
        let hostname: String
        let path: String
        let body: Data
        let authorization: String?
    }

    private struct State {
        var capturedRequests = [CapturedRequest]()
        var activeMachines = 0
        var cpuUsed = 0
        var memoryUsed = 0
        var hostStatuses = [String: TartHostStatus]()
        var replies = [String: Int]()
        var cancelledAssignments: [Int]?
    }

    private static let state = Mutex(State())

    static var requests: [CapturedRequest] { state.withLock { $0.capturedRequests } }

    static func reset() {
        state.withLock { $0 = State() }
    }

    static func setCancelledAssignments(_ ids: [Int]) { state.withLock { $0.cancelledAssignments = ids } }
    static func setStatus(_ status: TartHostStatus, hostname: String) {
        state.withLock { $0.hostStatuses[hostname] = status }
    }

    /// Use zero for a connection loss after the executor accepted the request.
    static func setReply(_ status: Int, hostname: String, path: String = "/router") {
        state.withLock { $0.replies[hostname + path] = status }
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? readBodyStream()
        Self.state.withLock { state in
            let hostname = request.url?.host ?? ""
            state.capturedRequests.append(.init(
                hostname: hostname, path: request.url?.path ?? "", body: body,
                authorization: request.value(forHTTPHeaderField: "Authorization")
            ))
            guard request.url?.path == "/router" else { return }
            if let code = state.replies[hostname + "/router"], code >= 400 { return }
            if let payload = try? JSONDecoder().decode(WebhookResponse.self, from: body) {
                let job = WorkflowJob(id: payload.workflow_job.id, action: .queued, labels: payload.workflow_job.labels)
                if var status = state.hostStatuses[hostname] {
                    status.activeVirtualMachines += 1
                    status.reserve(.init(cpu: job.cpu, memory: job.memory))
                    state.hostStatuses[hostname] = status
                } else {
                    state.activeMachines += 1
                    state.cpuUsed += job.cpu ?? 0
                    state.memoryUsed += job.memory ?? 0
                }
            }
        }
        respond()
    }

    private func readBodyStream() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }

    private func respond() {
        guard let url = request.url else { return }
        let code = Self.state.withLock { $0.replies[(url.host ?? "") + url.path] ?? 200 }
        if code == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let data: Data
        if url.path == "/status" {
            let status = Self.state.withLock { state in
                state.hostStatuses[url.host ?? ""] ?? TartHostStatus(
                    inProgressJobs: 0, pendingJobs: 0, startedPendingJobs: 0,
                    activeVirtualMachines: state.activeMachines, virtualMachineLimit: 2,
                    cpuLimit: 10, cpuUsed: state.cpuUsed, totalMemory: 28_672, memoryUsed: state.memoryUsed
                )
            }
            do {
                data = try JSONEncoder().encode(status)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
        } else if url.path.hasSuffix("/retire") {
            data = Data(#"{"accepted":true}"#.utf8)
        } else if url.path == "/api/v1/jobs/cancel", let ids = Self.state.withLock({ $0.cancelledAssignments }) {
            let response = CancelResponse(
                cancelled: !ids.isEmpty, cancelledAssignmentIds: ids, confirmed: code == 409 ? false : nil
            )
            data = (try? JSONEncoder.api.encode(response)) ?? Data()
        } else if url.path.hasSuffix("/cancel") {
            data = Data(#"{"cancelled":true}"#.utf8)
        } else {
            data = Data()
        }
        let response = HTTPURLResponse(
            url: url, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
