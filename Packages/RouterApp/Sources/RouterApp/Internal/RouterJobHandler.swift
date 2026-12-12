import Foundation
import LoggingDomain
import TartCommon

actor RouterJobHandler {
    typealias AdmissionRequest = @Sendable (URLRequest) async throws -> URLResponse

    struct StatusCounts {
        let pendingJobs: Int
        let pendingJobsUnsent: Int
        let pendingJobsQueued: Int
        let availableVirtualMachines: Int
        let availableHosts: Int
    }

    enum Constants {
        /// Grace period for a completed webhook to arrive after the VM exits.
        static let lostJobRequeueInterval: TimeInterval = 15
        static let maxPlacementChecks = 4
    }

    // Module-internal rather than private so `RouterJobHandler+Dispatch` can reach them; the
    // actor itself is internal, so this widens nothing outside RouterApp.
    let logger: Logger
    let inventorySource: any RouterGitHubReconciling
    var jobs = [Int: RouterPendingJob]()
    let reconciler: (any RouterGitHubReconciling)?
    let runnerLabels: Set<String>
    let session: URLSession
    let requestAdmission: AdmissionRequest
    let executorApiToken: String?
    var completedJobs = [Int: Date]()
    var reconciledAt = [Int: Date]()
    var isReconciling = false
    var recoveryAttemptedAt = [Int: Date]()
    var checkingPlacements = Set<Int>()
    let hosts: [TartHost]
    private var isUpdatingStatus = false
    private var needsAnotherUpdate = false

    var pendingJobs: Int {
        jobs.count
    }

    var pendingJobsUnsent: Int {
        jobs.reduce(0) { $0 + ($1.value.sentToHost != nil ? 0 : 1) }
    }

    var pendingJobsQueued: Int {
        jobs.reduce(0) { $0 + ($1.value.workflowJob.action == .queued ? 1 : 0) }
    }

    private var availableStatuses: [TartHostStatus] {
        hosts.compactMap(\.lastStatus).filter { $0.paused != true }
    }

    var availableVirtualMachines: Int {
        availableStatuses.reduce(0) { $0 + max(0, $1.virtualMachineLimit - $1.activeVirtualMachines) }
    }

    var availableHosts: Int {
        availableStatuses.count
    }

    init(
        hosts: [TartHost], logger: Logger, reconciler: (any RouterGitHubReconciling)? = nil,
        runnerLabels: Set<String> = [], session: URLSession = .shared, executorApiToken: String? = nil,
        requestAdmission: AdmissionRequest? = nil
    ) {
        self.hosts = hosts
        self.logger = logger
        self.reconciler = reconciler
        // Inventory is required for safe delivery even when GitHub reconciliation is disabled.
        inventorySource = reconciler ?? RouterGitHubReconciler(
            hosts: hosts, labels: runnerLabels, logger: logger, apiToken: executorApiToken, session: session
        )
        self.runnerLabels = runnerLabels
        self.session = session
        self.requestAdmission = requestAdmission ?? { try await session.data(for: $0).1 }
        self.executorApiToken = executorApiToken
    }

    func handleJob(job newJob: RouterPendingJob, runnerName: String? = nil) async {
        logger.info("Job Router Handle", job: newJob)

        guard newJob.workflowJob.action != .queued || newJob.workflowJob.hasValidResourceLabels else { return }
        let job: RouterPendingJob
        switch newJob.workflowJob.action {
        case .queued, .inProgress:
            guard completedJobs[newJob.id] == nil else {
                logger.info("Job Router Ignored Event For Completed Job", job: newJob)
                return
            }
            if let existingJob = jobs[newJob.id] {
                job = existingJob
                if let repository = newJob.repository {
                    job.repository = repository
                }
            } else {
                jobs[newJob.id] = newJob
                job = newJob
            }
            // A redelivered or out-of-order "queued" webhook must not regress a job that
            // GitHub already reported as in progress, or the job would be sent out again.
            if !(job.workflowJob.action == .inProgress && newJob.workflowJob.action == .queued) {
                let context = newJob.workflowJob.github.map { incoming in
                    job.workflowJob.github.map { $0.merging(incoming) } ?? incoming
                } ?? job.workflowJob.github
                job.workflowJob = WorkflowJob(
                    id: newJob.id, action: newJob.workflowJob.action,
                    labels: newJob.workflowJob.labels, github: context
                )
            }
        case .completed:
            let removed = finishJob(id: newJob.id)
            await completeRunner(
                jobId: newJob.id, runnerName: runnerName ?? removed?.confirmedRunnerName,
                known: removed != nil, borrowed: removed?.borrowedRunner
            )
            await updateStatus()
            return
        case .waiting, .unknown, .routerStart:
            return
        }

        if newJob.workflowJob.action == .inProgress, let runnerName, !runnerName.isEmpty {
            job.confirmedRunnerName = runnerName
            let inventory = await fleetInventory()
            guard jobs[job.id] === job, job.confirmedRunnerName == runnerName else { return }
            await confirmAssignment(job, runnerName: runnerName, ownership: inventory)
        }
        await updateStatus()
    }

    func updateStatus() async {
        // The timer, executor callbacks, and webhooks can all trigger an update while one is
        // already running. Re-entrant runs would send the same job to multiple hosts, so
        // coalesce concurrent calls into a follow-up pass of the running update instead.
        guard !isUpdatingStatus else {
            needsAnotherUpdate = true
            return
        }
        isUpdatingStatus = true
        defer {
            isUpdatingStatus = false
        }
        repeat {
            needsAnotherUpdate = false
            await pollHostStatuses()
            let checkedForceRequests = await reconcilePlacements()
            await sendQueuedJobs(checkedForceRequests: checkedForceRequests)
        } while needsAnotherUpdate
    }

    // MARK: - Management API support

    func jobsSnapshot() -> [RouterJobDTO] {
        jobs.values
            .map { routerJobDTO(for: $0) }
            .sorted { $0.id < $1.id }
    }

    func job(id: Int) -> RouterJobDTO? {
        jobs[id].map { routerJobDTO(for: $0) }
    }

    func hostsSnapshot() -> [RouterHostDTO] {
        hosts.map { host in
            let status = host.lastStatus
            return RouterHostDTO(
                hostname: host.hostname,
                url: host.url.absoluteString,
                priority: host.priority,
                cpuLimit: host.cpuLimit,
                memoryLimit: host.memoryLimit,
                reachable: status != nil,
                lastStatus: status
            )
        }
    }

    func host(named hostname: String) -> RouterHostDTO? {
        hostsSnapshot().first { $0.hostname == hostname }
    }

    func statusCounts() -> StatusCounts {
        StatusCounts(
            pendingJobs: pendingJobs,
            pendingJobsUnsent: pendingJobsUnsent,
            pendingJobsQueued: pendingJobsQueued,
            availableVirtualMachines: availableVirtualMachines,
            availableHosts: availableHosts
        )
    }

    private func routerJobDTO(for job: RouterPendingJob) -> RouterJobDTO {
        RouterJobDTO(
            id: job.id,
            action: job.workflowJob.action,
            labels: job.workflowJob.labels.sorted(),
            sentToHost: job.sentToHost?.hostname,
            receivedAt: job.receivedAt,
            sentAt: job.sentAt,
            repository: job.repository,
            github: job.workflowJob.github,
            uncertainHost: job.uncertainHost?.hostname,
            cancellationRequested: job.cancellationRequested
        )
    }

    private func pollHostStatuses() async {
        // Child tasks return immutable snapshots. Publish the complete poll in one actor turn.
        let results = await withTaskGroup(of: (Int, Result<TartHostStatus, Error>).self) { group in
            for (index, host) in hosts.enumerated() {
                let url = host.url.appending(path: "/status")
                group.addTask { [session] in
                    do {
                        var request = URLRequest(url: url, timeoutInterval: 5)
                        request.cachePolicy = .reloadIgnoringLocalCacheData
                        let (data, response) = try await session.data(for: request)
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                            throw URLError(.badServerResponse)
                        }
                        return (index, .success(try JSONDecoder().decode(TartHostStatus.self, from: data)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var results = [(Int, Result<TartHostStatus, Error>)]()
            for await result in group { results.append(result) }
            return results
        }
        for (index, result) in results {
            let host = hosts[index]
            do {
                host.lastStatus = try result.get()
            } catch {
                host.lastStatus = nil
                logger.error("Executor API Get Status Error", host: host, error: error)
            }
        }
    }
}
