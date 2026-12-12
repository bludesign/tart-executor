import Foundation
import TartCommon

extension RouterJobHandler {
    /// Aggregate VM counts cannot identify which runner failed. Confirm the exact job is
    /// absent from the fleet before releasing a placement or retrying a lost response.
    /// Return the exact requests checked in this pass so a forced dispatch cannot
    /// reuse an earlier poll after waiting for capacity or a host to resume.
    @discardableResult
    func reconcilePlacements(now: Date = Date()) async -> Set<UUID> {
        let candidates = jobs.values.filter { job in
            !job.cancellationRequested && job.workflowJob.action == .queued &&
                (job.force || job.uncertainHost != nil || job.sentToHost != nil || job.displacedRunner != nil)
        }
        let inventoryStarted = Date()
        guard !candidates.isEmpty, let ownership = await fleetInventory() else { return [] }
        // Rotate checks so an unavailable repository cannot starve later jobs.
        for job in candidates.sorted(by: { ($0.lastPlacementCheck, $0.id) < ($1.lastPlacementCheck, $1.id) }) {
            guard jobs[job.id] === job, !job.cancellationRequested, job.workflowJob.action == .queued else { continue }
            if let displaced = job.displacedRunner,
               ownership[displaced.host]?.contains(where: { $0.vmName == displaced.name }) == false {
                job.displacedRunner = nil
            }
            if reconcileAllocation(job, ownership: ownership) { continue }
            guard let host = job.sentToHost ?? job.uncertainHost else { continue }
            guard let missing = job.missingSince else {
                job.missingSince = now
                continue
            }
            if let queued = job.verifiedQueued, queued.repository == job.repository,
               Date().timeIntervalSince(queued.at) < Constants.lostJobRequeueInterval {
                // A lookup completed during this poll. Its follow-up pass will have newer inventory.
                guard queued.at <= inventoryStarted else { continue }
            } else {
                guard now.timeIntervalSince(missing) >= Constants.lostJobRequeueInterval else { continue }
                if let reconciler, let repository = job.repository {
                    verifyMissing(job, since: missing, repository: repository, using: reconciler)
                    continue
                }
            }
            logger.info("Job Router Requeued Missing Runner", job: job, host: host)
            job.lastFailedHost = host.hostname
            job.borrowedRunner = nil
            job.sentToHost = nil
        }
        return Set(candidates.compactMap(\.forceRequestID))
    }

    private func reconcileAllocation(_ job: RouterPendingJob, ownership: Inventory) -> Bool {
        for host in hosts {
            guard let runner = ownership[host.hostname]?.first(where: { vm in
                if vm.id == job.id && vm.tracksCreator { return true }
                if let assigned = vm.assignedJobId { return assigned == job.id }
                return job.reserved(vm, on: host)
            }) else { continue }
            // A deleting VM still blocks replacement, including force, but cannot run work.
            if runner.vmState == "stopping" || runner.vmState == "cleanup_failed" {
                job.sentToHost = nil
                job.uncertainHost = host
            } else if job.sentToHost !== host {
                job.sentToHost = host
            }
            job.missingSince = nil
            return true
        }
        guard let host = job.sentToHost ?? job.uncertainHost,
              let busy = ownership[host.hostname]?.first(where: { job.reserved($0, on: host) }),
              let assigned = busy.assignedJobId, let name = busy.vmName else { return false }
        displace(job, from: host, name: name, assignedTo: assigned, ownership: ownership)
        return true
    }

    /// A stalled GitHub request must hold only its own job. A positive result schedules
    /// another inventory pass so a runner that appeared during the lookup takes precedence.
    private func verifyMissing(
        _ job: RouterPendingJob, since missing: Date, repository: String, using reconciler: any RouterGitHubReconciling
    ) {
        guard checkingPlacements.count < Constants.maxPlacementChecks, checkingPlacements.insert(job.id).inserted else { return }
        job.lastPlacementCheck = Date()
        Task {
            defer { checkingPlacements.remove(job.id) }
            do {
                let status = try await reconciler.job(id: job.id, repository: repository)
                let ownership = status.status == "in_progress" ? await fleetInventory() : nil
                guard jobs[job.id] === job, !job.cancellationRequested, job.workflowJob.action == .queued,
                      job.missingSince == missing, job.repository == repository,
                      status.id == job.id, status.repository == repository else { return }
                if status.status == "queued" {
                    job.verifiedQueued = (repository, Date())
                    await updateStatus()
                } else {
                    await applyGitHubStatus(status, to: job, ownership: ownership)
                }
            } catch {
                logger.error("Job Router Lost Runner Status Unavailable", job: job, error: error)
            }
        }
    }

    private func needsDispatch(_ job: RouterPendingJob) -> Bool {
        jobs[job.id] === job && completedJobs[job.id] == nil && job.sentToHost == nil &&
            !job.cancellationRequested && job.uncertainHost == nil && job.workflowJob.action == .queued
    }

    func sendQueuedJobs(checkedForceRequests: Set<UUID>) async {
        // Recheck identity on both sides of every suspension.
        for job in jobs.values.sorted(by: { $0.receivedAt < $1.receivedAt }) where needsDispatch(job) {
            if let request = job.forceRequestID, !checkedForceRequests.contains(request) { continue }
            await sendQueuedJob(job)
        }
    }

    private func sendQueuedJob(_ job: RouterPendingJob) async {
        var foundPerJobEligibleHost = false
        var foundUnpausedHost = false
        var foundResourceCapacity = false
        var foundVirtualMachineSlot = false
        // After confirmed absence, let other eligible hosts try first. A pin still applies.
        let candidates = hosts.filter { $0.hostname != job.lastFailedHost } + hosts.filter { $0.hostname == job.lastFailedHost }
        for host in candidates {
            guard needsDispatch(job) else { return }
            guard let lastStatus = host.lastStatus else { continue }
            let requirements = job.resourceRequirements(for: lastStatus)
            guard job.hostCanRun(host, requirements: requirements) else { continue }
            foundPerJobEligibleHost = true
            guard lastStatus.paused != true else { continue }
            foundUnpausedHost = true
            guard lastStatus.resourceCapacity.canFit(requirements) else { continue }
            foundResourceCapacity = true
            guard lastStatus.activeVirtualMachines < lastStatus.virtualMachineLimit else { continue }
            foundVirtualMachineSlot = true
            let delivery = Task { await self.deliver(job, to: host, status: lastStatus, requirements: requirements) }
            job.delivery = delivery
            let done = await delivery.value
            job.delivery = nil
            if done { return }
        }
        if !foundPerJobEligibleHost {
            logger.error("Job Router No Host Matches Per-Job Limits", job: job)
        } else if !foundUnpausedHost {
            logger.info("Job Router All Eligible Hosts Paused", job: job)
        } else if !foundResourceCapacity {
            logger.info("Job Router No Host Has Aggregate Resource Capacity", job: job)
        } else if !foundVirtualMachineSlot {
            logger.info("Job Router No Host Has Virtual Machine Capacity", job: job)
        }
    }

    /// A concurrent cancellation waits for admission to finish before asking the executor to
    /// cancel. This closes the gap where cancellation could run just before VM creation.
    private func deliver(_ job: RouterPendingJob, to host: TartHost, status: TartHostStatus, requirements: ResourceRequirements) async -> Bool {
        guard needsDispatch(job) else { return true }
        do {
            guard try await sendJob(host: host, job: job) else { return false }
            var reserved = status
            reserved.activeVirtualMachines += 1
            reserved.reserve(requirements)
            host.lastStatus = reserved
            if jobs[job.id] === job, job.sentToHost == nil, job.workflowJob.action == .queued {
                job.sentToHost = host
            }
        } catch {
            // The executor may have accepted the request before the connection failed.
            logger.error("Executor Delivery Unconfirmed", job: job, host: host, error: error)
            if jobs[job.id] === job, job.sentToHost == nil, job.workflowJob.action == .queued {
                job.uncertainHost = host
                job.missingSince = Date()
            }
        }
        if jobs[job.id] == nil {
            // Completion overlapped admission. Only retire this job's exact idle VM.
            await completeRunner(jobId: job.id, runnerName: nil, known: true)
        }
        return true
    }

    /// Only definite rejections permit an immediate fallback. A gateway error could be
    /// from an intervening proxy that lost a successful response.
    private func sendJob(host: TartHost, job: RouterPendingJob) async throws -> Bool {
        logger.info("Executor Send Job", job: job, host: host)
        var request = URLRequest(url: host.url.appending(path: "/router"), timeoutInterval: 10)
        request.httpMethod = "POST"
        var payload = (try? JSONDecoder.api.decode(WebhookResponse.self, from: job.bodyData))?.workflow_job
            ?? .init(id: job.id, labels: job.workflowJob.labels)
        payload.github = job.workflowJob.github
        request.httpBody = try JSONEncoder.api.encode(WebhookResponse(
            action: .queued, workflow_job: payload,
            repository: job.repository.map { .init(fullName: $0) },
            force: job.force ? true : nil
        ))
        if job.force, let executorApiToken, !executorApiToken.isEmpty {
            request.setValue("Bearer \(executorApiToken)", forHTTPHeaderField: "Authorization")
        }
        // Preserve webhook tracing without copying client credentials or signatures
        // that no longer match the re-encoded request body.
        for (header, value) in job.headers where ["x-github-event", "x-github-delivery"].contains(header.rawValue.lowercased()) {
            request.setValue(value, forHTTPHeaderField: header.rawValue)
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = try await requestAdmission(request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            return true
        case 400, 401, 403, 404, 409, 422:
            return false
        case 423:
            // The creator's VM is stopping or cleanup failed. Wait for inventory to
            // confirm removal before considering another executor.
            throw URLError(.resourceUnavailable)
        default:
            throw URLError(.badServerResponse)
        }
    }
}
