import Foundation
@testable import GitHubData
import GitHubDomain
import Synchronization
import XCTest

final class GitHubRateLimitTests: XCTestCase {
    private let clock = TestClock()
    private let repository = "owner/repository"
    private let job = #"{"id":42,"run_id":7,"name":"Build","status":"queued","labels":["image"]}"#

    override func setUp() {
        super.setUp()
        JobURLProtocol.reset()
    }

    func testHTTPDatePausesEveryEndpointAndResumesWithoutUsingDisplayCacheForExactLookup() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        JobURLProtocol.enqueue(status: 200, body: job)
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "Sun, 06 Nov 1994 08:50:37 GMT"])
        JobURLProtocol.enqueue(status: 200, body: job.replacingOccurrences(of: "queued", with: "completed"))

        // Optional run enrichment was throttled. The job remains usable for display only.
        let partial = try await scanner.jobDetails(id: 42, repository: repository)
        XCTAssertNil(partial.runTitle)
        let cached = try await scanner.jobDetails(id: 42, repository: repository)
        XCTAssertEqual(cached.status, "queued")
        clock.advance(59)
        await expectPaused(scanner)
        let display = try? await scanner.jobDetails(id: 43, repository: repository)
        let queue = try? await scanner.queuedJobs(refresh: true)
        XCTAssertNil(display)
        XCTAssertNil(queue)
        XCTAssertEqual(JobURLProtocol.requests.count, 2)

        clock.advance(1)
        let fresh = try await scanner.job(id: 42, repository: repository)
        XCTAssertEqual(fresh.status, "completed")
        XCTAssertEqual(JobURLProtocol.requests.count, 3)
    }

    func testSecondaryDenialWithQuotaRemainingHonorsSecondsAndStopsConcurrentPolls() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        JobURLProtocol.enqueue(status: 403, body: "", headers: [
            "Retry-After": "12", "x-ratelimit-remaining": "750", "x-ratelimit-reset": "4102444800"
        ])
        JobURLProtocol.enqueue(status: 200, body: job)
        await expectPaused(scanner)
        clock.advance(11)
        await withTaskGroup(of: Bool.self) { group in
            for id in 1...10 {
                group.addTask { [repository] in
                    (try? await scanner.job(id: id, repository: repository)) == nil
                }
            }
            for await failed in group { XCTAssertTrue(failed) }
        }
        XCTAssertEqual(JobURLProtocol.requests.count, 1)
        clock.advance(1)
        _ = try await scanner.job(id: 42, repository: repository)
    }

    func testExhaustedQuotaUsesLaterResetEvenWithZeroFloor() async throws {
        let scanner = makeScanner(scanConfiguration: .init(rateLimitFloor: 0))
        await scanner.useClock(clock)
        let reset = Int(clock.date.timeIntervalSince1970) + 90
        JobURLProtocol.enqueue(status: 403, body: "", headers: [
            "Retry-After": "20", "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(reset)
        ])
        JobURLProtocol.enqueue(status: 200, body: job)
        await expectPaused(scanner)
        clock.advance(89)
        await expectPaused(scanner)
        XCTAssertEqual(JobURLProtocol.requests.count, 1)
        clock.advance(1)
        _ = try await scanner.job(id: 42, repository: repository)
    }

    func testMalformedOrMissingRetryAfterBacksOffThenResetsAfterSuccess() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        let message = #"{"message":"You have exceeded a secondary rate limit."}"#
        JobURLProtocol.enqueue(status: 403, body: message)
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "n/a"])
        JobURLProtocol.enqueue(status: 200, body: job)
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT"])
        JobURLProtocol.enqueue(status: 200, body: job)

        await expectPaused(scanner)
        clock.advance(59)
        await expectPaused(scanner)
        XCTAssertEqual(JobURLProtocol.requests.count, 1)
        clock.advance(1)
        await expectPaused(scanner)
        clock.advance(119)
        await expectPaused(scanner)
        XCTAssertEqual(JobURLProtocol.requests.count, 2)
        clock.advance(1)
        _ = try await scanner.job(id: 42, repository: repository)
        await expectPaused(scanner)
        clock.advance(60)
        _ = try await scanner.job(id: 42, repository: repository)
        XCTAssertEqual(JobURLProtocol.requests.count, 5)
    }

    func testLateSuccessCannotClearPauseOrShorterDenialOverrideIt() throws {
        var cooldown = GitHubRequestCooldown { [clock] in clock.date }
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let limit = GitHubActionsScanner.RateLimit(remaining: 1_000, resetAt: nil)
        for (status, headers) in [(429, ["Retry-After": "180"]), (200, [:]), (429, ["Retry-After": "5"])] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            _ = cooldown.record(response, body: Data(), limit: limit)
        }
        clock.advance(179)
        XCTAssertNotNil(cooldown.warning)
        clock.advance(1)
        XCTAssertNil(cooldown.warning)
    }

    func testDeniedRefreshPreservesJobsAndOriginalTimestamp() async throws {
        let scanner = makeScanner(scanConfiguration: .init(maxConcurrentRequests: 1, rateLimitFloor: 0))
        await scanner.useClock(clock)
        let repositories = #"{"total_count":2,"repositories":[{"full_name":"owner/repository"},{"full_name":"owner/second"}]}"#
        JobURLProtocol.enqueue(status: 200, body: repositories)
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[{"id":7,"status":"queued"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"jobs":["# + job + "]}")
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[]}"#)
        let previous = try await scanner.queuedJobs(refresh: true)
        XCTAssertEqual(previous.jobs.map(\.id), [42])

        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "45"])
        for refresh in [true, false, true] {
            let snapshot = try await scanner.queuedJobs(refresh: refresh)
            XCTAssertEqual(snapshot.jobs, previous.jobs)
            XCTAssertEqual(snapshot.scannedAt, previous.scannedAt)
            XCTAssertTrue(snapshot.truncated)
            XCTAssertEqual(snapshot.warnings.count, 1)
            XCTAssertTrue(snapshot.warnings.first?.contains("1994-11-06T08:50:22Z") == true)
        }
        XCTAssertEqual(JobURLProtocol.requests.count, 5)
    }

    func testThrottledScanWithUnrelatedRunnerPreservesQueue() async throws {
        let scanner = makeScanner(scanConfiguration: .init(maxConcurrentRequests: 1))
        await scanner.useClock(clock)
        let repositories = #"{"total_count":2,"repositories":[{"full_name":"owner/first"},{"full_name":"owner/second"}]}"#
        JobURLProtocol.enqueue(status: 200, body: repositories)
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[{"id":7,"status":"queued"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"jobs":["# + job + "]}")
        let previous = try await scanner.queuedJobs(refresh: true)
        XCTAssertEqual(previous.jobs.map(\.id), [42])

        let running = #"{"id":43,"run_id":8,"name":"Test","status":"in_progress","labels":["image"],"runner_name":"runner-1"}"#
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[{"id":8,"status":"in_progress"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"jobs":["# + running + "]}")
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "45"])
        for refresh in [true, false] {
            let snapshot = try await scanner.queuedJobs(refresh: refresh)
            XCTAssertEqual(snapshot.jobs, previous.jobs)
            XCTAssertEqual(snapshot.scannedAt, previous.scannedAt)
            XCTAssertTrue(snapshot.truncated)
        }
        XCTAssertEqual(JobURLProtocol.requests.count, 7)
    }

    func testThrottledRepositoryPaginationDoesNotCachePartialList() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        let entries = (1...100).map { ["full_name": "owner/repo\($0)"] }
        let page = try JSONSerialization.data(withJSONObject: ["total_count": 101, "repositories": entries])
        JobURLProtocol.enqueue(status: 200, body: try XCTUnwrap(String(data: page, encoding: .utf8)))
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "5"])
        JobURLProtocol.enqueue(status: 200, body: #"{"total_count":0,"repositories":[]}"#)
        let partial = try? await scanner.queuedJobs(refresh: true)
        XCTAssertNil(partial)
        clock.advance(5)
        let refreshed = try await scanner.queuedJobs(refresh: true)
        XCTAssertFalse(refreshed.truncated)
        XCTAssertEqual(JobURLProtocol.requests.count, 3)
        XCTAssertEqual(JobURLProtocol.requests.first?.url, JobURLProtocol.requests.last?.url)
    }

    func testFirstDeniedScanCannotReportFreshEmptyQueue() async throws {
        let scanner = makeScanner()
        JobURLProtocol.enqueue(status: 200, body: #"{"total_count":1,"repositories":[{"full_name":"owner/repository"}]}"#)
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "30"])
        for refresh in [true, false] {
            let result = try? await scanner.queuedJobs(refresh: refresh)
            XCTAssertNil(result)
        }
        XCTAssertEqual(JobURLProtocol.requests.count, 2)
    }

    func testConfirmedEmptyQueueOnLastRequestReplacesStaleJobs() async throws {
        let scanner = makeScanner()
        JobURLProtocol.enqueue(status: 200, body: #"{"total_count":1,"repositories":[{"full_name":"owner/repository"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[{"id":7,"status":"queued"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: #"{"jobs":["# + job + "]}")
        let previous = try await scanner.queuedJobs(refresh: true)
        XCTAssertEqual(previous.jobs.count, 1)

        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[]}"#, headers: ["x-ratelimit-remaining": "0"])
        let refreshed = try await scanner.queuedJobs(refresh: true)
        XCTAssertTrue(refreshed.jobs.isEmpty)
        XCTAssertFalse(refreshed.truncated)
        XCTAssertEqual(refreshed.rateLimitRemaining, 0)
        await expectPaused(scanner)
        XCTAssertEqual(JobURLProtocol.requests.count, 4)
    }

    func testLastRequestFindingUninspectedRunKeepsOriginalQueueUntilResume() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        let runs = #"{"workflow_runs":[{"id":7,"status":"queued"}]}"#
        JobURLProtocol.enqueue(status: 200, body: #"{"total_count":1,"repositories":[{"full_name":"owner/repository"}]}"#)
        JobURLProtocol.enqueue(status: 200, body: runs)
        JobURLProtocol.enqueue(status: 200, body: #"{"jobs":["# + job + "]}")
        let previous = try await scanner.queuedJobs(refresh: true)
        JobURLProtocol.enqueue(status: 200, body: runs, headers: ["x-ratelimit-remaining": "0"])
        let partial = try await scanner.queuedJobs(refresh: true)
        XCTAssertEqual(partial.scannedAt, previous.scannedAt)
        XCTAssertEqual(partial.jobs.map(\.id), [42])
        XCTAssertTrue(partial.truncated)
        XCTAssertEqual(JobURLProtocol.requests.count, 4)

        clock.advance(60)
        let cached = try await scanner.queuedJobs(refresh: false)
        XCTAssertTrue(cached.warnings.isEmpty)
        JobURLProtocol.enqueue(status: 200, body: #"{"workflow_runs":[]}"#)
        let refreshed = try await scanner.queuedJobs(refresh: true)
        XCTAssertTrue(refreshed.jobs.isEmpty)
        XCTAssertFalse(refreshed.truncated)
    }

    func testHeaderlessDenialAfterShortRetryStillWaitsAMinute() async throws {
        let scanner = makeScanner()
        await scanner.useClock(clock)
        JobURLProtocol.enqueue(status: 429, body: "", headers: ["Retry-After": "2"])
        JobURLProtocol.enqueue(status: 429, body: "")
        JobURLProtocol.enqueue(status: 200, body: job)
        await expectPaused(scanner)
        clock.advance(2)
        await expectPaused(scanner)
        clock.advance(59)
        await expectPaused(scanner)
        XCTAssertEqual(JobURLProtocol.requests.count, 2)
        clock.advance(1)
        _ = try await scanner.job(id: 42, repository: repository)
    }

    private func expectPaused(_ scanner: GitHubActionsScanner) async {
        do {
            _ = try await scanner.job(id: 42, repository: repository)
            XCTFail("Throttled status must be unavailable")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("rate limit"), error.localizedDescription)
        }
    }
}

private final class TestClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 784_111_777))
    var date: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0.addTimeInterval(seconds) } }
}

private extension GitHubActionsScanner {
    func useClock(_ clock: TestClock) {
        cooldown = GitHubRequestCooldown { clock.date }
    }
}
