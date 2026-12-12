import Foundation
import GitHubDomain
import LoggingDomain
import TartCommon

extension ExecutorJobHandler {
    struct PendingJobRetry {
        let token: UUID
        let job: ExecutorPendingJob
        let task: Task<Void, Never>
        var checkingStatus = false
    }

    func fillCapacity() {
        while startNextPendingJob() {}
    }

    @discardableResult
    func startNextPendingJob() -> Bool {
        guard !paused, hasVirtualMachineSlot else { return false }
        let activeJobIds = Set(activeJobs.values.map(\.jobId))
        // Bound simultaneous exact lookups by the number of free VM slots. Ready jobs
        // that don't require a lookup can still start while GitHub is slow.
        let checking = pendingJobRetries.values.filter(\.checkingStatus).count
        let canCheck = checking < numberOfMachines - activeJobs.count
        guard let pendingJob = pendingJobs.values
            .filter({ job in
                !job.didStart && pendingJobRetries[job.id] == nil &&
                    !activeJobIds.contains(job.id) && hasResources(for: job) &&
                    (canCheck || !job.needsStatusCheck || statusProvider == nil || job.workflowJob.github?.repository == nil)
            })
            .min(by: { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }) else { return false }
        if pendingJob.needsStatusCheck, let statusProvider, let repository = pendingJob.workflowJob.github?.repository {
            verifyBeforeRetry(pendingJob, repository: repository, provider: statusProvider)
        } else {
            start(pendingJob: pendingJob)
        }
        return true
    }

    func cancelPendingJobRetry(id: Int) {
        pendingJobRetries.removeValue(forKey: id)?.task.cancel()
    }

    func schedulePendingJobRetry(_ pendingJob: ExecutorPendingJob) {
        cancelPendingJobRetry(id: pendingJob.id)
        pendingJob.reservation = nil
        pendingJob.needsStatusCheck = true
        let token = UUID()
        let task = Task { [weak self, waitForPendingJobRetry, id = pendingJob.id] in
            do {
                // A failed image pull or boot must not spin indefinitely at full speed.
                try await waitForPendingJobRetry()
                try Task.checkCancellation()
                await self?.retryPendingJob(id: id, token: token)
            } catch {
                // Completion, cancellation, or a new VM makes the retry unnecessary.
            }
        }
        pendingJobRetries[pendingJob.id] = PendingJobRetry(token: token, job: pendingJob, task: task)
    }

    // Keep the pending job on the actor. Only its ID and the attempt token leave for the wait or lookup.
    private func takeRetry(id: Int, token: UUID) -> ExecutorPendingJob? {
        guard let retry = pendingJobRetries[id], retry.token == token else { return nil }
        pendingJobRetries[id] = nil
        guard pendingJobs[id] === retry.job else { return nil }
        return retry.job
    }

    private func retryPendingJob(id: Int, token: UUID) {
        guard let pendingJob = takeRetry(id: id, token: token), inProgressJobs[id] == nil,
              !activeJobs.values.contains(where: { $0.jobId == id }) else { return }
        logger.info("Job Executor Retrying Pending Job", pendingJob: pendingJob)
        fillCapacity()
    }

    // Check immediately before provisioning. A retry whose backoff expires while paused
    // should not rely on the state GitHub reported before a long maintenance window.
    private func verifyBeforeRetry(_ job: ExecutorPendingJob, repository: String, provider: GitHubQueuedJobsProviding) {
        let token = UUID()
        let task = Task { [weak self, id = job.id] in
            let result = try? await provider.job(id: id, repository: repository)
            guard !Task.isCancelled else { return }
            await self?.verifiedRetry(id: id, repository: repository, token: token, status: result)
        }
        pendingJobRetries[job.id] = .init(token: token, job: job, task: task, checkingStatus: true)
    }

    private func verifiedRetry(id: Int, repository: String, token: UUID, status: GitHubJobStatus?) {
        guard let job = takeRetry(id: id, token: token) else { return }
        defer { fillCapacity() }
        guard let status, status.id == job.id, status.repository.caseInsensitiveCompare(repository) == .orderedSame else {
            schedulePendingJobRetry(job)
            return
        }
        switch status.status {
        case "queued":
            guard !paused, hasVirtualMachineSlot, hasResources(for: job) else { return }
            job.needsStatusCheck = false
            start(pendingJob: job)
        case "in_progress", "completed":
            applyStatus(status, to: job)
        default:
            schedulePendingJobRetry(job)
        }
    }

    /// A missed completion must not leave a standalone job in progress forever. Only
    /// inspect running jobs and confirmed guest activity. Cached display metadata and
    /// a job disappearing from a scan never authorize a state change.
    func reconcileStandaloneJobs() async {
        guard let statusProvider else { return }
        let busy = pendingJobs.values.filter { job in
            guard let uuid = job.reservation, let vm = activeJobs[uuid] else { return false }
            return vm.state == .running && !vm.routed
        }
        let candidates = (Array(inProgressJobs.values) + busy)
            .filter { $0.workflowJob.github?.repository != nil }
            .sorted { $0.id < $1.id }
        guard !candidates.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        for _ in 0..<min(4, candidates.count) {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            let job = candidates[lifecycleRefreshCursor % candidates.count]
            lifecycleRefreshCursor = (lifecycleRefreshCursor + 1) % candidates.count
            guard let repository = job.workflowJob.github?.repository,
                  let result = try? await statusProvider.job(id: job.id, repository: repository),
                  !Task.isCancelled, result.id == job.id, result.repository.caseInsensitiveCompare(repository) == .orderedSame,
                  pendingJobs[job.id] === job || inProgressJobs[job.id] === job else { continue }
            if result.status == "completed" || (result.status == "in_progress" && result.runnerName != nil) {
                applyStatus(result, to: job)
            }
        }
    }

    private func applyStatus(_ status: GitHubJobStatus, to job: ExecutorPendingJob) {
        let action: WorkflowAction = status.status == "completed" ? .completed : .inProgress
        let labels = status.labels.isEmpty ? job.workflowJob.labels : status.labels
        let event = ExecutorPendingJob(
            workflowJob: WorkflowJob(id: job.id, action: action, labels: labels, github: status.context),
            plan: job.plan, netBridgedAdapter: job.netBridgedAdapter, isHeadless: job.isHeadless
        )
        _ = handle(pendingJob: event, runnerName: status.runnerName)
    }
}
