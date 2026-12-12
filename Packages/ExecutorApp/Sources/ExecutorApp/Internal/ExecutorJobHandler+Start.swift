import Foundation
import LoggingDomain
import TartCommon
import VirtualMachineDomain

extension ExecutorJobHandler {
    /// Reserve the slot before suspending. A single task owns provisioning, running and
    /// teardown, including when the caller cancels before Tart launches.
    @discardableResult
    func start(pendingJob: ExecutorPendingJob) -> String {
        rememberContext(pendingJob.workflowJob.github ?? .init(workflowJobId: String(pendingJob.id)))
        if let existingJob = activeJobs.values.first(where: { $0.jobId == pendingJob.id }) {
            return existingJob.vmName
        }
        cancelPendingJobRetry(id: pendingJob.id)
        let uuid = UUID()
        pendingJob.reservation = uuid
        let name = "\(ExecutorConstants.virtualMachineNamePrefix)\(pendingJob.id)-\(uuid.uuidString)"
        createdJobIDs[name] = pendingJob.id
        let task = Task { await execute(pendingJob, name: name, uuid: uuid) }
        activeJobs[uuid] = ActiveJob(
            jobId: pendingJob.id, labels: pendingJob.workflowJob.labels, task: task,
            cpu: pendingJob.cpu, memory: pendingJob.memory, vmName: name, startedAt: Date(),
            imageName: pendingJob.imageName, routed: pendingJob.action == .routerStart
        )
        return name
    }

    private func execute(_ job: ExecutorPendingJob, name: String, uuid: UUID) async {
        let machine: VirtualMachine
        do {
            try Task.checkCancellation()
            logger.info("Virtual Machine Creating", pendingJob: job, uuid: uuid)
            let runnerLabels = job.workflowJob.labels.sorted().joined(separator: ",")
            machine = try await withDeadline(provisioningTimeout) { [virtualMachineProvider, plan = job.plan] in
                try Task.checkCancellation()
                return try await virtualMachineProvider.createVirtualMachine(
                    imageName: plan.imageName, name: name, runnerLabels: runnerLabels,
                    isInsecure: plan.isInsecure, cpu: plan.cpu, memory: plan.memory
                )
            }
        } catch {
            logger.error("Virtual Machine Creation Failed", pendingJob: job, uuid: uuid, error: error)
            if let failure = error as? VirtualMachineCleanupError, failure.name == name {
                await finishCleanup(name: name, uuid: uuid, machine: nil)
            } else {
                finishRemoval(uuid: uuid, name: name)
            }
            return
        }

        activeJobs[uuid]?.machine = machine
        do {
            try Task.checkCancellation()
            activeJobs[uuid]?.state = .booting
            logger.info("Virtual Machine Starting", pendingJob: job, virtualMachine: machine, uuid: uuid)
            try await machine.start(netBridgedAdapter: job.netBridgedAdapter, isHeadless: job.isHeadless) { [weak self] event in
                await self?.progress(event, uuid: uuid)
            }
        } catch {
            if !Task.isCancelled {
                logger.error("Virtual Machine Run Failed", pendingJob: job, virtualMachine: machine, uuid: uuid, error: error)
            }
        }
        await finishCleanup(name: name, uuid: uuid, machine: machine)
    }

    private func progress(_ progress: VirtualMachineProgress, uuid: UUID) {
        guard let vm = activeJobs[uuid], !vm.task.isCancelled, vm.assignedJobId == nil else { return }
        switch progress {
        case .registering:
            activeJobs[uuid]?.state = .registering
        case .ready:
            activeJobs[uuid]?.state = .ready
            if vm.idleTask == nil { scheduleRetirement(uuid: uuid, delay: idleTimeout) }
        case .busy:
            activeJobs[uuid]?.state = .running
            vm.idleTask?.cancel()
        case .activityUnknown:
            activeJobs[uuid]?.state = .activityUnknown
            if vm.idleTask == nil { scheduleRetirement(uuid: uuid, delay: idleTimeout) }
        }
    }

    private func finishCleanup(name: String, uuid: UUID, machine: VirtualMachine?) async {
        activeJobs[uuid]?.idleTask?.cancel()
        activeJobs[uuid]?.state = .stopping
        // Cleanup must survive cancellation of the runner. The one owner awaits this task
        // and keeps the reservation until deletion succeeds or Tart confirms absence.
        await Task {
            var needsInventory = machine == nil
            while true {
                do {
                    try await withDeadline(.seconds(60)) { [virtualMachineProvider, needsInventory] in
                        if needsInventory {
                            guard try await virtualMachineProvider.listVirtualMachines().contains(name) else { return }
                        }
                        if let machine {
                            try await machine.delete()
                        } else {
                            try await virtualMachineProvider.deleteVirtualMachine(name: name)
                        }
                    }
                    logger.info("Virtual Machine Deleted", uuid: uuid, [LogParameterKey.vmName: name])
                    finishRemoval(uuid: uuid, name: name)
                    return
                } catch {
                    activeJobs[uuid]?.state = .cleanupFailed
                    logger.error("Virtual Machine Cleanup Failed", uuid: uuid, deleteError: error, [LogParameterKey.vmName: name])
                    needsInventory = true
                    try? await Task.sleep(for: cleanupRetryDelay)
                }
            }
        }.value
    }

    private func finishRemoval(uuid: UUID, name: String) {
        assignedJobs[name] = nil
        createdJobIDs[name] = nil
        remove(uuid: uuid)
    }
}

/// Always join the operation, even if cancellation races a successful clone. A timeout
/// requests cancellation without losing a VM that still needs to be deleted.
func withDeadline<Value: Sendable>(_ timeout: Duration, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    let work = Task { try await operation() }
    let timer = Task {
        try await Task.sleep(for: timeout)
        work.cancel()
    }
    defer { timer.cancel() }
    return try await withTaskCancellationHandler {
        try await work.value
    } onCancel: {
        work.cancel()
    }
}
