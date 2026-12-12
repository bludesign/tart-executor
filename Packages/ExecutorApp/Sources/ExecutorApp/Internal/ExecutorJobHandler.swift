import Foundation
import GitHubDomain
import LoggingDomain
import TartCommon
import VirtualMachineDomain

enum MachineState: String {
    case provisioning, booting, registering, ready, running, stopping
    case activityUnknown = "activity_unknown"
    case cleanupFailed = "cleanup_failed"
}

struct ActiveJob {
    let jobId: Int
    let labels: Set<String>
    let task: Task<(), Never>
    let cpu: Int?
    let memory: Int?
    let vmName: String
    let startedAt: Date
    let imageName: String
    var state: MachineState = .provisioning
    var assignedJobId: Int?
    var assignedLabels: Set<String>?
    var machine: VirtualMachine?
    var routed = false
    var idleTask: Task<Void, Never>?
    var completedAssignment = false
}

actor ExecutorJobHandler {
    // Module-internal rather than private so the dispatch and recovery extensions can reach them; the
    // actor itself is internal, so this widens nothing outside ExecutorApp.
    let numberOfMachines: Int
    let cpuLimit: Int
    let totalMemory: Int
    private var manuallyPaused = false
    var startupPending = false
    var startupFailures = [String]()
    var paused: Bool { manuallyPaused || startupPending }
    var terminalJobs = [Int: Date]()
    let statusProvider: GitHubQueuedJobsProviding?
    let provisioningTimeout: Duration
    let idleTimeout: Duration
    let cleanupRetryDelay: Duration
    var activeJobs = [UUID: ActiveJob]()
    var inProgressJobs = [Int: ExecutorPendingJob]()
    var pendingJobs = [Int: ExecutorPendingJob]()
    var lifecycleRefreshCursor = 0
    var metadataWaitingRefreshCursor = 0
    var metadataRefreshCursor = 0
    var jobContexts = [Int: GitHubJobContext]()
    var createdJobIDs = [String: Int]()
    var assignedJobs = [String: GitHubJobContext]()
    var pendingJobRetries = [Int: PendingJobRetry]()
    let waitForPendingJobRetry: @Sendable () async throws -> Void
    nonisolated private let routerUrl: String?
    nonisolated let virtualMachineProvider: VirtualMachineProvider
    nonisolated let logger: Logger

    // Forced dispatch can exceed the normal budget. Keep status readable even if the
    // sum of requested values exceeds the range of Int.
    private func allocated(_ key: KeyPath<ActiveJob, Int?>) -> Int {
        activeJobs.values.reduce(0) { total, job in
            let value = job[keyPath: key] ?? 0
            return value > Int.max - total ? Int.max : total + value
        }
    }

    var jobStatus: JobStatus {
        .init(
            inProgressJobs: inProgressJobs.count,
            pendingJobs: pendingJobs.count,
            startedPendingJobs: pendingJobs.filter { $1.didStart }.count,
            virtualMachines: activeJobs.count,
            cpuUsed: allocated(\.cpu),
            memoryUsed: allocated(\.memory),
            paused: paused,
            startupComplete: !startupPending,
            cleanupFailedVMs: (startupFailures + activeJobs.values.filter { $0.state == .cleanupFailed }.map(\.vmName)).sorted(),
            readyForMaintenance: manuallyPaused && !startupPending && activeJobs.isEmpty
        )
    }

    init(
        routerUrl: String?,
        virtualMachineProvider: VirtualMachineProvider,
        logger: Logger,
        numberOfMachines: Int,
        cpuLimit: Int,
        totalMemory: Int,
        statusProvider: GitHubQueuedJobsProviding? = nil,
        provisioningTimeout: Duration = .seconds(1_800),
        idleTimeout: Duration = .seconds(600),
        cleanupRetryDelay: Duration = .seconds(30),
        waitForPendingJobRetry: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(30))
        }
    ) {
        self.routerUrl = routerUrl
        self.virtualMachineProvider = virtualMachineProvider
        self.logger = logger
        self.numberOfMachines = numberOfMachines
        self.cpuLimit = cpuLimit
        self.totalMemory = totalMemory
        self.statusProvider = statusProvider
        self.provisioningTimeout = provisioningTimeout
        self.idleTimeout = idleTimeout
        self.cleanupRetryDelay = cleanupRetryDelay
        self.waitForPendingJobRetry = waitForPendingJobRetry
    }

    /// Pause scheduling only. Active machines finish normally and pending work retains its place.
    func setPaused(_ requested: Bool) {
        guard manuallyPaused != requested else { return }
        manuallyPaused = requested
        logger.info(paused ? "Executor Paused" : "Executor Resumed")
        if !paused {
            // Several slots may have opened while paused. Check resources after each start.
            while startNextPendingJob() {}
        }
        Task { await notifyRouter() }
    }

    func handle(pendingJob: ExecutorPendingJob, runnerName: String? = nil, forceRouterAdmission: Bool = false) -> Bool {
        guard pendingJob.id > 0 else { return false }
        if pendingJob.action == .queued || pendingJob.action == .inProgress, isTerminal(pendingJob.id) {
            return true
        }
        defer { pruneContexts() }
        if let context = pendingJob.workflowJob.github {
            rememberContext(context)
            observeJob(context)
        }
        switch pendingJob.action {
        case .routerStart:
            return handleRouterStart(pendingJob: pendingJob, force: forceRouterAdmission)
        case .waiting:
            logger.info("Job Handle Waiting", pendingJob: pendingJob)
        case .queued:
            handleQueued(pendingJob: pendingJob)
        case .inProgress:
            handleInProgress(pendingJob: pendingJob, runnerName: runnerName)
        case .completed:
            handleCompleted(pendingJob: pendingJob, runnerName: runnerName)
        case .unknown:
            logger.info("Job Unknown Added", pendingJob: pendingJob)
        }
        return true
    }

    /// Read the inventory and its startup state in the same actor turn.
    func jobsResponse(state: ExecutorJobState? = nil) -> ExecutorJobsResponse {
        var jobs = jobsSnapshot()
        if let state { jobs = jobs.filter { $0.state == state } }
        return ExecutorJobsResponse(jobs: jobs, startupComplete: !startupPending)
    }

    /// Snapshot of every job currently tracked (queued, in-progress, or with a lingering VM),
    /// one entry per job id, most-advanced state winning.
    func jobsSnapshot() -> [ExecutorJobDTO] {
        var vmByJobId = [Int: (uuid: UUID, job: ActiveJob)]()
        for (uuid, job) in activeJobs where vmByJobId[job.jobId] == nil {
            vmByJobId[job.jobId] = (uuid, job)
        }

        func makeDTO(id: Int, pending: ExecutorPendingJob?, state: ExecutorJobState) -> ExecutorJobDTO {
            let vm = vmByJobId[id]
            let labels: Set<String>
            if let pendingLabels = pending?.workflowJob.labels {
                labels = pendingLabels
            } else if let vmLabels = vm?.job.labels {
                labels = vmLabels
            } else {
                labels = []
            }
            return ExecutorJobDTO(
                id: id,
                action: pending?.workflowJob.action ?? .unknown,
                state: state,
                labels: labels.sorted(),
                didStart: state != .pending || pending?.didStart == true,
                cpu: pending?.cpu ?? vm?.job.cpu,
                memory: pending?.memory ?? vm?.job.memory,
                imageName: pending?.imageName ?? vm?.job.imageName,
                vmName: vm?.job.vmName,
                vmUUID: vm?.uuid.uuidString,
                queuedAt: pending?.queuedAt,
                startedAt: vm?.job.startedAt,
                github: jobContexts[id] ?? pending?.workflowJob.github,
                assignedJobId: vm?.job.assignedJobId,
                vmState: vm?.job.state.rawValue
            )
        }

        var byId = [Int: ExecutorJobDTO]()
        for (id, job) in inProgressJobs {
            byId[id] = makeDTO(id: id, pending: job, state: .inProgress)
        }
        for (id, job) in pendingJobs where byId[id] == nil {
            byId[id] = makeDTO(id: id, pending: job, state: .pending)
        }
        for (id, _) in vmByJobId where byId[id] == nil {
            byId[id] = makeDTO(id: id, pending: nil, state: .active)
        }
        return byId.values.sorted { $0.id < $1.id }
    }

    func job(id: Int) -> ExecutorJobDTO? {
        jobsSnapshot().first { $0.id == id }
    }

    func notifyRouter() async {
        guard let routerUrl = routerUrl.flatMap({ URL(string: $0) }) else { return }
        var request = URLRequest(url: routerUrl.appending(path: "runner"))
        request.httpMethod = "POST"
        do {
            _ = try await URLSession.shared.data(for: request)
        } catch {
            logger.error("Router API Call Error", error: error, [
                LogParameterKey.routerUrl: routerUrl.absoluteString
            ])
        }
    }
}
