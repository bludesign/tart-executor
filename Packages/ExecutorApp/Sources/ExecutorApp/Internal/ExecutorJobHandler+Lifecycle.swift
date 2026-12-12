import Foundation
import LoggingDomain
import TartCommon

extension ExecutorJobHandler {
    func rememberTerminal(_ id: Int) {
        let now = Date()
        if terminalJobs.count >= 10_000 {
            terminalJobs = terminalJobs.filter { now.timeIntervalSince($0.value) < 86_400 }
            if terminalJobs.count >= 10_000, let oldest = terminalJobs.min(by: { $0.value < $1.value }) {
                terminalJobs[oldest.key] = nil
            }
        }
        terminalJobs[id] = now
    }

    func isTerminal(_ id: Int) -> Bool {
        guard let date = terminalJobs[id] else { return false }
        if Date().timeIntervalSince(date) < 86_400 { return true }
        terminalJobs[id] = nil
        return false
    }

    enum RouterAdmission { case accepted, cleaningUp, rejected }

    func routerAdmission(_ job: ExecutorPendingJob, force: Bool = false) -> RouterAdmission {
        if activeJobs.values.contains(where: { vm in
            (vm.assignedJobId ?? vm.jobId) == job.id && (vm.state == .stopping || vm.state == .cleanupFailed)
        }) { return .cleaningUp }
        return handle(pendingJob: job, forceRouterAdmission: force) ? .accepted : .rejected
    }

    func handleRouterStart(pendingJob: ExecutorPendingJob, force: Bool) -> Bool {
        guard force || !isTerminal(pendingJob.id) else { return false }
        if let existing = activeJobs.values.first(where: { $0.jobId == pendingJob.id }) {
            // A runner already assigned to another job cannot satisfy this dispatch.
            return (existing.assignedJobId == nil || existing.assignedJobId == pendingJob.id)
                && existing.state != .stopping && existing.state != .cleanupFailed
        }
        if pendingJobs[pendingJob.id] != nil || inProgressJobs[pendingJob.id] != nil ||
            activeJobs.values.contains(where: { $0.assignedJobId == pendingJob.id }) { return true }
        guard !paused, hasVirtualMachineSlot, hasResources(for: pendingJob) else { return false }
        // A rejected override must leave the cancellation in effect for ordinary deliveries.
        terminalJobs[pendingJob.id] = nil
        start(pendingJob: pendingJob)
        return true
    }

    func handleQueued(pendingJob: ExecutorPendingJob) {
        guard pendingJobs[pendingJob.id] == nil, inProgressJobs[pendingJob.id] == nil,
              !activeJobs.values.contains(where: { $0.jobId == pendingJob.id || $0.assignedJobId == pendingJob.id }) else {
            logger.info("Job Handle Pending Duplicate Skipped", pendingJob: pendingJob)
            return
        }
        pendingJobs[pendingJob.id] = pendingJob
        startIfCapacityAllows(pendingJob)
    }

    func handleInProgress(pendingJob: ExecutorPendingJob, runnerName: String?) {
        let id = pendingJob.id
        cancelPendingJobRetry(id: id)
        let previous = pendingJobs.removeValue(forKey: id)?.reservation
        inProgressJobs[id] = pendingJob
        if let runnerName {
            applyRunnerEvent(.init(jobId: id, runnerName: runnerName, completed: false, labels: pendingJob.workflowJob.labels))
            if let previous, activeJobs[previous]?.vmName != runnerName {
                offerSpareMachine(previous)
            }
        }
        fillCapacity()
    }

    func handleCompleted(pendingJob: ExecutorPendingJob, runnerName: String?) {
        let id = pendingJob.id
        rememberTerminal(id)
        cancelPendingJobRetry(id: id)
        let previous = pendingJobs.removeValue(forKey: id)?.reservation
        inProgressJobs[id] = nil
        if let runnerName {
            applyRunnerEvent(.init(jobId: id, runnerName: runnerName, completed: true, labels: pendingJob.workflowJob.labels))
        } else if let assigned = activeJobs.first(where: { $0.value.assignedJobId == id }) {
            applyRunnerEvent(.init(jobId: id, runnerName: assigned.value.vmName, completed: true))
        }
        if let previous {
            offerSpareMachine(previous)
        } else if let created = activeJobs.first(where: { $0.value.jobId == id && !$0.value.routed }) {
            offerSpareMachine(created.key)
        }
        fillCapacity()
    }

    /// Only direct lifecycle webhooks, the router's dedicated event channel, and exact lookups
    /// call this method. Display metadata is never used to select a VM to stop.
    func recordRunnerEvent(_ event: RunnerEvent) {
        applyRunnerEvent(event)
        fillCapacity()
    }

    private func applyRunnerEvent(_ event: RunnerEvent) {
        guard let (uuid, vm) = activeJobs.first(where: { $0.value.vmName == event.runnerName }),
              vm.state != .stopping, vm.state != .cleanupFailed,
              vm.assignedJobId == nil || vm.assignedJobId == event.jobId,
              !vm.completedAssignment else { return }
        vm.idleTask?.cancel()
        activeJobs[uuid]?.assignedJobId = event.jobId
        activeJobs[uuid]?.assignedLabels = event.labels ?? vm.assignedLabels
            ?? inProgressJobs[event.jobId]?.workflowJob.labels ?? pendingJobs[event.jobId]?.workflowJob.labels
            ?? (event.jobId == vm.jobId ? vm.labels : nil)
        activeJobs[uuid]?.state = .running
        activeJobs[uuid]?.completedAssignment = event.completed
        for pending in pendingJobs.values where pending.reservation == uuid && pending.id != event.jobId {
            pending.reservation = nil
        }
        if event.completed {
            rememberTerminal(event.jobId)
            cancelPendingJobRetry(id: event.jobId)
            pendingJobs[event.jobId] = nil
            inProgressJobs[event.jobId] = nil
            scheduleRetirement(uuid: uuid)
        } else if let pending = pendingJobs.removeValue(forKey: event.jobId) {
            cancelPendingJobRetry(id: pending.id)
            inProgressJobs[pending.id] = pending
        }
    }

    /// An unassigned VM can cover one other waiting job. Tie the loan to its UUID so
    /// provisioning failure and cancellation can return the correct job to the queue.
    private func offerSpareMachine(_ uuid: UUID) {
        guard let vm = activeJobs[uuid], vm.assignedJobId == nil, !vm.routed,
              vm.state != .running, vm.state != .stopping, vm.state != .cleanupFailed,
              !pendingJobs.values.contains(where: { $0.reservation == uuid }) else { return }
        if let next = pendingJobs.values.filter({ candidate in
            !candidate.didStart && candidate.workflowJob.labels == vm.labels && pendingJobRetries[candidate.id] == nil
        }).min(by: { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }) {
            next.reservation = uuid
            // A prior completion may already have scheduled this VM for retirement.
            vm.idleTask?.cancel()
            activeJobs[uuid]?.idleTask = nil
            if vm.state == .ready || vm.state == .activityUnknown { scheduleRetirement(uuid: uuid, delay: idleTimeout) }
        } else {
            scheduleRetirement(uuid: uuid)
        }
    }

    func remove(uuid: UUID) {
        guard let vm = activeJobs.removeValue(forKey: uuid) else { return }
        vm.idleTask?.cancel()
        for pending in pendingJobs.values where pending.reservation == uuid {
            pending.reservation = nil
            schedulePendingJobRetry(pending)
        }
        pruneContexts()
        fillCapacity()
        Task { await notifyRouter() }
    }
}
