import Foundation
import TartCommon

extension RouterJobHandler {
    typealias Inventory = [String: [ExecutorJobDTO]]

    /// A partial inventory cannot exclude an existing VM on an unreachable executor.
    func fleetInventory() async -> Inventory? {
        do {
            let result = try await inventorySource.executorJobs()
            guard Set(result.keys) == Set(hosts.map(\.hostname)) else { return nil }
            return result
        } catch {
            logger.error("Job Router Ownership Check Failed", error: error)
            return nil
        }
    }

    /// Invalidate queued work before suspending. Delayed deliveries and scans cannot
    /// recreate the demand while cancellation or retirement is in flight.
    @discardableResult
    func finishJob(id: Int) -> RouterPendingJob? {
        rememberCompletedJob(id: id)
        reconciledAt[id] = nil
        return jobs.removeValue(forKey: id)
    }

    /// Lifecycle events must originate from the raw webhook or a fresh exact lookup.
    /// Display observations (including manually submitted metadata) never reach this path.
    func confirmAssignment(_ job: RouterPendingJob, runnerName: String, ownership: Inventory?) async {
        job.confirmedRunnerName = runnerName
        if let ownership, let host = hosts.first(where: { host in
            ownership[host.hostname]?.contains { $0.vmName == runnerName } == true
        }), let runner = ownership[host.hostname]?.first(where: { $0.vmName == runnerName }),
           runner.assignedJobId == nil || runner.assignedJobId == job.id {
            if job.sentToHost !== host { job.sentToHost = host }
            let borrower = jobs.values.first { $0.borrowedRunner?.matches(runner, on: host) == true }
            if let donor = borrower ?? jobs[runner.id], donor.id != job.id, donor.workflowJob.action == .queued,
               donor.id != runner.id || !runner.tracksCreator,
               donor.reserved(runner, on: host), !donor.cancellationRequested,
               donor.sentToHost === host || donor.uncertainHost === host {
                displace(donor, from: host, name: runnerName, assignedTo: job.id, ownership: ownership)
            }
        }
        await sendRunnerEvent(.init(jobId: job.id, runnerName: runnerName, completed: false, labels: job.workflowJob.labels))
    }

    /// GitHub gave this VM to another job. Its own unassigned, compatible VM
    /// can cover the displaced demand without provisioning a third runner.
    func displace(
        _ job: RouterPendingJob, from host: TartHost, name: String, assignedTo: Int, ownership: Inventory
    ) {
        if job.borrowedRunner == nil {
            job.displacedRunner = (host.hostname, name)
        }
        job.borrowedRunner = nil
        job.sentToHost = nil
        for candidate in hosts where job.pinnedHostname == nil || job.pinnedHostname == candidate.hostname {
            guard let spare = ownership[candidate.hostname]?.first(where: { vm in
                guard let spareName = vm.vmName, spareName != name, vm.assignedJobId == nil,
                      vm.id == assignedTo || jobs[assignedTo]?.borrowedRunner?.matches(vm, on: candidate) == true,
                      ["provisioning", "booting", "registering", "ready"].contains(vm.vmState),
                      Set(vm.labels) == job.workflowJob.labels else { return false }
                return !jobs.values.contains { other in
                    (other.id != assignedTo && other.borrowedRunner?.name == spareName) || other.confirmedRunnerName == spareName
                }
            }), let spareName = spare.vmName else { continue }
            if spare.id != assignedTo { jobs[assignedTo]?.borrowedRunner = nil }
            job.borrowedRunner = .init(host: candidate, name: spareName, creatorID: spare.id)
            job.sentToHost = candidate
            return
        }
    }

    func completeRunner(
        jobId: Int, runnerName: String?, known: Bool, inventory: Inventory? = nil,
        borrowed: RouterPendingJob.BorrowedRunner? = nil
    ) async {
        if let runnerName, !runnerName.isEmpty {
            await sendRunnerEvent(.init(jobId: jobId, runnerName: runnerName, completed: true))
        }
        guard known else { return }
        let ownership: Inventory?
        if let inventory {
            ownership = inventory
        } else {
            ownership = await fleetInventory()
        }
        guard let ownership else { return }
        for host in hosts {
            for runner in ownership[host.hostname] ?? [] {
                guard jobs[jobId] == nil, completedJobs[jobId] != nil else { return }
                guard runner.id == jobId || borrowed?.matches(runner, on: host) == true,
                      let name = runner.vmName, name != runnerName, runner.assignedJobId == nil,
                      !jobs.values.contains(where: { $0.borrowedRunner?.matches(runner, on: host) == true }) else { continue }
                do {
                    try await retireRunner(on: host, creatorID: runner.id, name: name)
                } catch {
                    logger.error("Executor Idle Retirement Unconfirmed", host: host, error: error, [LogParameterKey.vmName: name])
                }
            }
        }
    }

    // The executor checks the exact VM generation and only retires an idle runner.
    private func retireRunner(on host: TartHost, creatorID: Int, name: String) async throws {
        let body = try JSONEncoder.api.encode(RetireRunnerRequest(vmName: name))
        let data = try await Self.post(
            url: host.url.appending(path: "/api/v1/jobs/\(creatorID)/retire"), body: body,
            token: executorApiToken, session: session
        )
        guard try JSONDecoder.api.decode([String: Bool].self, from: data)["accepted"] == true else {
            throw URLError(.resourceUnavailable)
        }
    }

    /// An explicit operator cancellation must never fall back to cancelling by labels.
    func cancelJob(id: Int) async throws -> Bool {
        guard let job = jobs[id] else { return false }
        // A failed request must be retriable without dispatching the same demand again.
        job.cancellationRequested = true
        _ = await job.delivery?.value
        guard jobs[id] === job else { return true }
        try await cancelOnExecutor(job)
        if jobs[id] === job { finishJob(id: id) }
        logger.info("Job Router Cancelled By Id", job: job)
        return true
    }

    private func cancelOnExecutor(_ job: RouterPendingJob) async throws {
        let id = job.id
        guard job.sentToHost != nil || job.uncertainHost != nil || job.workflowJob.action == .inProgress else { return }
        guard let inventory = await fleetInventory() else { throw URLError(.cannotLoadFromNetwork) }
        guard jobs[id] === job else { return }

        // Exact assignments take precedence over the host the job was provisioned on.
        let assigned = hosts.first { host in
            inventory[host.hostname]?.contains { runner in
                runner.assignedJobId == id || (job.confirmedRunnerName != nil && runner.vmName == job.confirmedRunnerName)
            } == true
        }
        // A lost reply can outlive the runner. Only a previous request for this exact
        // assignment and a complete inventory can confirm its disappearance on retry.
        if assigned == nil, let attempted = job.cancellationRunnerName,
           job.confirmedRunnerName == nil || job.confirmedRunnerName == attempted,
           !inventory.values.contains(where: { runners in
               runners.contains { $0.vmName == attempted || ($0.id == id && $0.tracksCreator) }
           }) { return }
        guard let host = assigned ?? job.sentToHost ?? job.uncertainHost else { throw URLError(.resourceUnavailable) }
        let runners = inventory[host.hostname] ?? []
        let confirmedName = job.confirmedRunnerName
        if let name = confirmedName {
            guard let runner = runners.first(where: { $0.vmName == name }),
                  runner.assignedJobId == nil || runner.assignedJobId == id,
                  runner.id == id || runner.vmState != nil else { throw URLError(.resourceUnavailable) }
            if runner.assignedJobId == nil, runner.vmState != nil {
                // Refresh the binding on this host before asking it to cancel a displaced job.
                let event = RunnerEvent(jobId: id, runnerName: name, completed: false, labels: job.workflowJob.labels)
                _ = try await Self.post(
                    url: host.url.appending(path: "/api/v1/github/runner-events"),
                    body: try JSONEncoder.api.encode(event), token: executorApiToken, session: session
                )
            }
        } else if assigned == nil {
            guard job.workflowJob.action == .queued else { throw URLError(.resourceUnavailable) }
            if let borrowed = job.borrowedRunner {
                guard let spare = runners.first(where: { borrowed.matches($0, on: host) }),
                      spare.assignedJobId == nil, spare.vmState != "stopping", spare.vmState != "cleanup_failed" else { return }
                // Cancelling by the creator ID would stop the job that took the original VM.
                try await retireRunner(on: host, creatorID: borrowed.creatorID, name: borrowed.name)
                return
            }
            guard let runner = runners.first(where: { $0.id == id }) else {
                if job.uncertainHost != nil {
                    if job.missingSince == nil { job.missingSince = Date() }
                    if let missing = job.missingSince, Date().timeIntervalSince(missing) < Constants.lostJobRequeueInterval {
                        throw URLError(.resourceUnavailable)
                    }
                }
                return
            }
            // A legacy executor cannot distinguish a busy VM from the VM's creator.
            if runner.assignedJobId != nil && !runner.tracksCreator { return }
            guard runner.vmName == nil || runner.vmState != nil else { throw URLError(.resourceUnavailable) }
        }
        guard jobs[id] === job else { return }
        guard job.confirmedRunnerName == confirmedName else { throw URLError(.resourceUnavailable) }
        job.cancellationRunnerName = confirmedName ?? runners.first { $0.assignedJobId == id }?.vmName
        let data = try await Self.post(
            url: host.url.appending(path: "/api/v1/jobs/\(id)/cancel"), body: nil,
            token: executorApiToken, session: session
        )
        guard try JSONDecoder.api.decode(CancelResponse.self, from: data).cancelled else {
            throw URLError(.badServerResponse)
        }
    }

    /// Only an explicit label cancellation is allowed to fan out a destructive label operation.
    /// nil indicates that one or more hosts could not confirm their result.
    func cancelJobsWithLabels(_ labels: Set<String>) async -> Bool? {
        let matches = jobs.values.filter { $0.workflowJob.labels == labels }
        for job in matches { job.cancellationRequested = true }
        for job in matches { _ = await job.delivery?.value }
        guard let body = try? JSONEncoder.api.encode(CancelJobsRequest(labels: labels)) else { return nil }
        let results = await broadcast(path: "/api/v1/jobs/cancel", body: body)
        let replies = results.compactMap { try? JSONDecoder.api.decode(CancelResponse.self, from: $0) }
        let assignments = Set(replies.flatMap { $0.cancelledAssignmentIds ?? [] })
        var confirmed = replies.count == hosts.count && replies.allSatisfy { $0.confirmed != false }
        var cancelled = replies.contains(where: \.cancelled)
        for job in matches where jobs[job.id] === job {
            // An idle VM or a different job with the same labels may have been
            // cancelled. Keep unconfirmed assignments suspended and retryable.
            if job.workflowJob.action == .inProgress && !assignments.contains(job.id) {
                confirmed = false
                continue
            }
            finishJob(id: job.id)
            cancelled = true
        }
        return confirmed ? cancelled : nil
    }

    func sendRunnerEvent(_ event: RunnerEvent) async {
        guard let body = try? JSONEncoder.api.encode(event) else { return }
        _ = await broadcast(path: "/api/v1/github/runner-events", body: body)
    }

    private func broadcast(path: String, body: Data) async -> [Data] {
        await withTaskGroup(of: (Int, Result<Data, Error>).self) { group in
            for (index, host) in hosts.enumerated() {
                let url = host.url.appending(path: path)
                group.addTask { [session, executorApiToken] in
                    do {
                        let data = try await Self.post(url: url, body: body, token: executorApiToken, session: session)
                        return (index, .success(data))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var results = [Data]()
            for await (index, result) in group {
                switch result {
                case let .success(data):
                    results.append(data)
                case let .failure(error):
                    logger.error("Executor Management Request Failed", host: hosts[index], error: error, ["path": path])
                }
            }
            return results
        }
    }

    private static func post(url: URL, body: Data?, token: String?, session: URLSession) async throws -> Data {
        // Cancellation can require a fresh guest idle check for each matching runner.
        var request = URLRequest(url: url, timeoutInterval: url.lastPathComponent == "cancel" ? 30 : 5)
        request.httpMethod = "POST"
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if (200..<300).contains(http.statusCode) { return data }
        // A label conflict can still acknowledge individual assignments. Never accept
        // conflicts from single-job cancellation or an older executor's error-only body.
        if http.statusCode == 409, url.path.hasSuffix("/api/v1/jobs/cancel"),
           try JSONDecoder.api.decode(CancelResponse.self, from: data).confirmed == false { return data }
        throw URLError(.badServerResponse)
    }
}
