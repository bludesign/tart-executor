import Foundation

/// Standard error body returned by the management API.
public struct ErrorResponse: Codable {
    public let error: String

    public init(error: String) {
        self.error = error
    }
}

/// Response for `GET /api/v1/health`.
public struct HealthResponse: Codable {
    public let status: String
    public let service: String
    public let version: String
    public let startedAt: Date
    public let uptimeSeconds: Double

    public init(status: String = "ok", service: String, version: String, startedAt: Date, uptimeSeconds: Double) {
        self.status = status
        self.service = service
        self.version = version
        self.startedAt = startedAt
        self.uptimeSeconds = uptimeSeconds
    }
}

/// Request body for cancelling jobs by their label set. Shared by the executor `POST /cancel`
/// endpoint (router → executor) and the management API cancel endpoints.
public struct CancelJobsRequest: Codable {
    public let labels: Set<String>

    public init(labels: Set<String>) {
        self.labels = labels
    }
}

/// Response for the management API cancel endpoints.
public struct CancelResponse: Codable, Sendable {
    public let cancelled: Bool
    public let cancelledCount: Int?

    /// Exact assignments stopped during label cancellation, excluding idle VMs and queued demand.
    public let cancelledAssignmentIds: [Int]?
    /// False when some matching runners could not be verified. Older executors omit this field.
    public let confirmed: Bool?
    public let error: String?

    public init(
        cancelled: Bool, cancelledCount: Int? = nil, cancelledAssignmentIds: [Int]? = nil,
        confirmed: Bool? = nil, error: String? = nil
    ) {
        self.cancelled = cancelled
        self.cancelledCount = cancelledCount
        self.cancelledAssignmentIds = cancelledAssignmentIds
        self.confirmed = confirmed
        self.error = error
    }
}

/// Sent by the router for a specific executor allocation after its creator job finishes.
public struct RetireRunnerRequest: Codable, Sendable {
    public let vmName: String

    public init(vmName: String) {
        self.vmName = vmName
    }
}

/// A lifecycle event from a webhook or an exact GitHub lookup, independent of display enrichment.
public struct RunnerEvent: Codable, Sendable {
    public let jobId: Int
    public let runnerName: String
    public let completed: Bool
    /// The assigned job can require only a subset of the registered runner's labels.
    public let labels: Set<String>?

    public init(jobId: Int, runnerName: String, completed: Bool, labels: Set<String>? = nil) {
        self.jobId = jobId
        self.runnerName = runnerName
        self.completed = completed
        self.labels = labels
    }
}
