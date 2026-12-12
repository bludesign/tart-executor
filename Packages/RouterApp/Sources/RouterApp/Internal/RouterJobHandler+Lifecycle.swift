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
            if let donor = jobs[runner.id], donor.id != job.id, donor.workflowJob.action == .queued,
               donor.sentToHost === host || donor.uncertainHost === host {
                donor.sentToHost = nil
                donor.displacedRunner = (host.hostname, runnerName)
            }
        }
        await sendRunnerEvent(.init(jobId: job.id, runnerName: runnerName, completed: false))
    }

    func completeRunner(jobId: Int, runnerName: String?, known: Bool, inventory: Inventory? = nil) async {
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
            guard jobs[jobId] == nil, completedJobs[jobId] != nil else { return }
            guard let runner = ownership[host.hostname]?.first(where: { $0.id == jobId }),
                  let name = runner.vmName, name != runnerName, runner.assignedJobId == nil else { continue }
            // The executor rechecks this exact VM generation and only retires an idle runner.
            do {
                let body = try JSONEncoder.api.encode(RetireRunnerRequest(vmName: name))
                _ = try await Self.post(
                    url: host.url.appending(path: "/api/v1/jobs/\(jobId)/retire"), body: body,
                    token: executorApiToken, session: session
                )
            } catch {
                logger.error("Executor Idle Retirement Unconfirmed", host: host, error: error, [LogParameterKey.vmName: name])
            }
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
        guard let host = assigned ?? job.sentToHost ?? job.uncertainHost else { throw URLError(.resourceUnavailable) }
        let runners = inventory[host.hostname] ?? []
        if let name = job.confirmedRunnerName {
            guard let runner = runners.first(where: { $0.vmName == name }),
                  runner.assignedJobId == nil || runner.assignedJobId == id,
                  runner.id == id || runner.vmState != nil else { throw URLError(.resourceUnavailable) }
            if runner.assignedJobId == nil, runner.vmState != nil {
                // Refresh the binding on this host before asking it to cancel a displaced job.
                let event = RunnerEvent(jobId: id, runnerName: name, completed: false)
                _ = try await Self.post(
                    url: host.url.appending(path: "/api/v1/github/runner-events"),
                    body: try JSONEncoder.api.encode(event), token: executorApiToken, session: session
                )
            }
        } else if assigned == nil {
            guard job.workflowJob.action == .queued else { throw URLError(.resourceUnavailable) }
            guard let runner = runners.first(where: { $0.id == id }) else {
                if job.uncertainHost != nil,
                   Date().timeIntervalSince(job.missingSince ?? Date()) < Constants.lostJobRequeueInterval {
                    throw URLError(.resourceUnavailable)
                }
                return
            }
            // A legacy executor cannot distinguish a busy VM from the VM's creator.
            if runner.assignedJobId != nil { return }
            guard runner.vmName == nil || runner.vmState != nil else { throw URLError(.resourceUnavailable) }
        }
        guard jobs[id] === job else { return }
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
        for job in matches { finishJob(id: job.id) }
        for job in matches { _ = await job.delivery?.value }
        guard let body = try? JSONEncoder.api.encode(CancelJobsRequest(labels: labels)) else { return nil }
        let results = await broadcast(path: "/api/v1/jobs/cancel", body: body)
        guard results.count == hosts.count else { return nil }
        var cancelled = !matches.isEmpty
        for data in results {
            guard let result = try? JSONDecoder.api.decode(CancelResponse.self, from: data) else { return nil }
            if result.cancelled { cancelled = true }
        }
        return cancelled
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
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
