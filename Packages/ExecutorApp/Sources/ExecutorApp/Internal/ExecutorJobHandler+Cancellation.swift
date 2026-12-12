import Foundation
import LoggingDomain
import TartCommon
import VirtualMachineDomain

extension ExecutorJobHandler {
    @discardableResult
    private func dropDemand(_ id: Int) -> Bool {
        cancelPendingJobRetry(id: id)
        let pending = pendingJobs.removeValue(forKey: id)
        let running = inProgressJobs.removeValue(forKey: id)
        rememberTerminal(id)
        return pending != nil || running != nil
    }

    func cancelAll() {
        _ = cancelMatching(labels: nil)
    }

    @discardableResult
    func cancelJobsByLabels(_ labels: Set<String>) -> Int {
        cancelMatching(labels: labels)
    }

    private func cancelMatching(labels: Set<String>?) -> Int {
        var ids = Set<Int>()
        for job in Array(pendingJobs.values) + Array(inProgressJobs.values)
        where labels == nil || job.workflowJob.labels == labels {
            ids.insert(job.id)
        }
        for (uuid, vm) in activeJobs where labels == nil || vm.labels == labels {
            ids.insert(vm.assignedJobId ?? vm.jobId)
            stop(uuid)
        }
        for id in ids { dropDemand(id) }
        pruneContexts()
        fillCapacity()
        return ids.count
    }

    /// Cancel an exact assignment, or a machine that can still be proven unassigned.
    /// An executor must never treat a creator ID as proof that a running job owns the VM.
    @discardableResult
    func cancel(jobId: Int) async -> Bool {
        defer {
            pruneContexts()
            fillCapacity()
        }
        if let assigned = activeJobs.first(where: { $0.value.assignedJobId == jobId }) {
            dropDemand(jobId)
            stop(assigned.key)
            return true
        }
        // GitHub has already assigned the job, but no local runner identity is confirmed.
        // Dropping the record or stopping the creator would report a misleading success.
        guard inProgressJobs[jobId] == nil else { return false }
        let reservation = pendingJobs[jobId]?.reservation
        if let (uuid, vm) = activeJobs.first(where: { uuid, vm in
            (reservation == uuid || vm.jobId == jobId) && vm.assignedJobId == nil &&
                !pendingJobs.values.contains { $0.reservation == uuid && $0.id != jobId }
        }) {
            if vm.state == .stopping || vm.state == .cleanupFailed {
                dropDemand(jobId)
                return true
            }
            // Another runner may claim this job while the SSH probe is in flight.
            let idle = await canStopUnassigned(uuid, for: jobId)
            if let assigned = activeJobs.first(where: { $0.value.assignedJobId == jobId }) {
                dropDemand(jobId)
                stop(assigned.key)
                return true
            }
            guard idle, inProgressJobs[jobId] == nil, pendingJobs[jobId]?.reservation == reservation else { return false }
            dropDemand(jobId)
            stop(uuid)
            return true
        }
        guard pendingJobs[jobId] != nil else { return false }
        return dropDemand(jobId)
    }

    enum DeletionResult {
        case unmanaged, accepted, conflict
    }

    func requestDeletion(name: String) -> DeletionResult {
        guard !startupPending else { return .conflict }
        guard let (uuid, vm) = activeJobs.first(where: { $0.value.vmName.caseInsensitiveCompare(name) == .orderedSame }) else {
            return .unmanaged
        }
        // A routed allocation must first be withdrawn at its source or the router will
        // correctly observe the lost VM and re-create it.
        guard !vm.routed else { return .conflict }
        let reserved = pendingJobs.values.filter { $0.reservation == uuid }.map(\.id)
        for id in reserved { dropDemand(id) }
        if let id = vm.assignedJobId { dropDemand(id) }
        stop(uuid)
        pruneContexts()
        return .accepted
    }

    func stop(_ uuid: UUID) {
        guard let vm = activeJobs[uuid], vm.state != .cleanupFailed, vm.state != .stopping else { return }
        activeJobs[uuid]?.state = .stopping
        vm.idleTask?.cancel()
        vm.task.cancel()
    }

    private func canStopUnassigned(_ uuid: UUID, for id: Int) async -> Bool {
        guard let vm = activeJobs[uuid], vm.assignedJobId == nil else { return false }
        if vm.state == .provisioning || vm.state == .booting || vm.state == .registering { return true }
        guard vm.state == .ready || vm.state == .activityUnknown,
              await vm.machine?.confirmIdle() == true, !Task.isCancelled,
              let current = activeJobs[uuid], current.assignedJobId == nil,
              current.state == .ready || current.state == .activityUnknown,
              !pendingJobs.values.contains(where: { $0.reservation == uuid && $0.id != id }) else { return false }
        return true
    }

    func retire(jobId: Int, name: String) -> Bool {
        guard let (uuid, vm) = activeJobs.first(where: { $0.value.vmName == name }),
              vm.routed, vm.jobId == jobId, vm.assignedJobId == nil,
              vm.state != .stopping, vm.state != .cleanupFailed, vm.state != .running else { return false }
        scheduleRetirement(uuid: uuid)
        return true
    }

    func scheduleRetirement(uuid: UUID, delay: Duration = .seconds(ExecutorConstants.idleMachineCancellationDelay)) {
        activeJobs[uuid]?.idleTask?.cancel()
        activeJobs[uuid]?.idleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.retireIfIdle(uuid)
        }
    }

    func retireIfIdle(_ uuid: UUID) async {
        guard let vm = activeJobs[uuid], !Task.isCancelled else { return }
        if vm.completedAssignment {
            stop(uuid)
            return
        }
        guard vm.assignedJobId == nil, vm.state != .running, vm.state != .stopping, vm.state != .cleanupFailed else {
            return
        }
        let owner = pendingJobs.values.first { $0.reservation == uuid }?.id ?? vm.jobId
        if await canStopUnassigned(uuid, for: owner) {
            stop(uuid)
        } else if !Task.isCancelled, activeJobs[uuid]?.assignedJobId == nil {
            // A failed probe is inconclusive. Keep the allocation and try again later.
            scheduleRetirement(uuid: uuid)
        }
    }
}
