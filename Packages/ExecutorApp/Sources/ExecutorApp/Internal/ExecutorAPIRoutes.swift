import FlyingFox
import Foundation
import GitHubDomain
import TartCommon
import VirtualMachineDomain

extension ExecutorServer {
    /// Registers the `/api/v1/*` management & debugging routes on the shared HTTP server.
    /// All routes except `health`, `openapi.yaml`, and `docs` require the bearer token when one
    /// is configured.
    func registerManagementRoutes(on server: HTTPServer) async {
        // MARK: Health & status

        await server.appendRoute("GET /api/v1/health") { [weak self] _ in
            guard let self else { return .init(statusCode: .badGateway) }
            let now = Date()
            let health = HealthResponse(
                service: "tart-executor",
                version: TartVersion.current,
                startedAt: startedAt,
                uptimeSeconds: now.timeIntervalSince(startedAt)
            )
            return .json(health, encoder: apiEncoder)
        }

        await server.appendRoute("GET /api/v1/status") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            let jobStatus = await jobHandler.jobStatus
            let disk = virtualMachineProvider.hostDiskUsage()
            let response = ExecutorStatusResponse(
                hostname: settings.hostname,
                inProgressJobs: jobStatus.inProgressJobs,
                pendingJobs: jobStatus.pendingJobs,
                startedPendingJobs: jobStatus.startedPendingJobs,
                activeVirtualMachines: jobStatus.virtualMachines,
                virtualMachineLimit: settings.numberOfMachines,
                cpuLimit: settings.cpuLimit,
                cpuUsed: jobStatus.cpuUsed,
                totalMemory: settings.totalMemory,
                memoryUsed: jobStatus.memoryUsed,
                defaultCpu: settings.defaultCpu,
                defaultMemory: settings.defaultMemory,
                diskTotalBytes: disk?.totalBytes,
                diskFreeBytes: disk?.freeBytes,
                diskUsedBytes: disk?.usedBytes,
                paused: jobStatus.paused,
                startupComplete: jobStatus.startupComplete,
                cleanupFailedVMs: jobStatus.cleanupFailedVMs,
                readyForMaintenance: jobStatus.readyForMaintenance
            )
            return .json(response, encoder: apiEncoder)
        }

        await server.appendRoute("POST /api/v1/pause") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            return await pauseResponse(for: request)
        }

        await server.appendRoute("GET /api/v1/settings") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            let response = ExecutorSettingsResponse(
                hostname: settings.hostname,
                numberOfMachines: settings.numberOfMachines,
                runnerLabels: settings.runnerLabels,
                webhookPort: settings.webhookPort,
                routerUrl: settings.routerUrl,
                localUrl: settings.localUrl,
                isHeadless: settings.isHeadless,
                isInsecure: settings.isInsecure,
                insecureDomains: settings.insecureDomains,
                netBridgedAdapter: settings.netBridgedAdapter,
                defaultCpu: settings.defaultCpu,
                defaultMemory: settings.defaultMemory,
                cpuLimit: settings.cpuLimit,
                totalMemory: settings.totalMemory,
                loggingEndpoint: settings.loggingEndpoint,
                authEnabled: settings.apiToken?.isEmpty == false,
                provisioningTimeoutSeconds: settings.provisioningTimeoutSeconds,
                startupTimeoutSeconds: settings.startupTimeoutSeconds,
                idleTimeoutSeconds: settings.idleTimeoutSeconds
            )
            return .json(response, encoder: apiEncoder)
        }

        // MARK: Jobs

        await server.appendRoute("GET /api/v1/jobs") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            var jobs = await jobHandler.jobsSnapshot()
            if let stateValue = request.query["state"] {
                guard let state = ExecutorJobState(rawValue: stateValue) else {
                    return .jsonError("Invalid state filter", statusCode: .badRequest)
                }
                jobs = jobs.filter { $0.state == state }
            }
            return .json(ExecutorJobsResponse(jobs: jobs), encoder: apiEncoder)
        }

        await server.appendRoute("GET /api/v1/jobs/:id") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let id = request.routeParameters["id", of: Int.self] else {
                return .jsonError("Invalid job id", statusCode: .badRequest)
            }
            guard let job = await jobHandler.job(id: id) else {
                return .jsonError("Job not found", statusCode: .notFound)
            }
            return .json(job, encoder: apiEncoder)
        }

        await server.appendRoute("POST /api/v1/jobs/:id/cancel") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let id = request.routeParameters["id", of: Int.self] else {
                return .jsonError("Invalid job id", statusCode: .badRequest)
            }
            let cancelled = await jobHandler.cancel(jobId: id)
            if !cancelled, await jobHandler.job(id: id) != nil {
                return .jsonError("Cannot safely identify an idle or assigned runner for this job", statusCode: .conflict)
            }
            let response = CancelResponse(cancelled: cancelled, cancelledCount: cancelled ? 1 : 0)
            return .json(response, statusCode: cancelled ? .ok : .notFound, encoder: apiEncoder)
        }

        await server.appendRoute("POST /api/v1/jobs/:id/retire") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let id = request.routeParameters["id", of: Int.self], id > 0,
                  let body = try? await apiDecoder.decode(RetireRunnerRequest.self, from: request.bodyData),
                  !body.vmName.isEmpty else {
                return .jsonError("Invalid retirement request", statusCode: .badRequest)
            }
            let accepted = await jobHandler.retire(jobId: id, name: body.vmName)
            return .json(["accepted": accepted], encoder: apiEncoder)
        }

        await server.appendRoute("POST /api/v1/jobs/cancel") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            do {
                let bodyData = try await request.bodyData
                let cancelRequest = try apiDecoder.decode(CancelJobsRequest.self, from: bodyData)
                guard let response = await jobHandler.cancelMatching(labels: cancelRequest.labels) else {
                    return .jsonError("Could not confirm cancellation of every matching runner", statusCode: .conflict)
                }
                return .json(response, encoder: apiEncoder)
            } catch {
                return .jsonError("Invalid request body", statusCode: .badRequest)
            }
        }

        await server.appendRoute("POST /api/v1/jobs/cancel-all") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            await jobHandler.cancelAll()
            return .json(CancelResponse(cancelled: true), encoder: apiEncoder)
        }

        // Two path segments, so this never collides with `POST /api/v1/jobs/:id/cancel`.
        await server.appendRoute("POST /api/v1/jobs/dispatch") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            return await dispatchResponse(for: request)
        }

        // MARK: GitHub

        await server.appendRoute("POST /api/v1/github/runner-events") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            return await runnerEventResponse(for: request)
        }

        await server.appendRoute("GET /api/v1/github/jobs/:id") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            return await gitHubJobStatusResponse(for: request)
        }

        await server.appendRoute("POST /api/v1/github/job-observations") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            return await jobObservationsResponse(for: request)
        }

        await server.appendRoute("GET /api/v1/github/queued-jobs") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let queuedJobsProvider else {
                return .jsonError("GitHub scanning is not configured", statusCode: .serviceUnavailable)
            }
            let snapshot: GitHubQueuedJobsSnapshot
            do {
                snapshot = try await queuedJobsProvider.queuedJobs(refresh: request.query["refresh"] == "true")
            } catch {
                // Only reached when there is no usable snapshot at all; a partial scan comes back
                // as a 200 with warnings so a degraded scan never reads as an empty queue.
                return .jsonError("Failed to scan GitHub: \(error.localizedDescription)", statusCode: .badGateway)
            }
            var jobs = snapshot.jobs.map { self.queuedJobDTO(for: $0) }
            if request.query["matching"] != "all" {
                jobs = jobs.filter(\.matchesRunnerLabels)
            }
            let response = GitHubQueuedJobsResponse(
                hostname: settings.hostname,
                jobs: jobs,
                scannedAt: snapshot.scannedAt,
                repositoriesScanned: snapshot.repositoriesScanned,
                truncated: snapshot.truncated,
                warnings: snapshot.warnings,
                rateLimitRemaining: snapshot.rateLimitRemaining,
                rateLimitResetAt: snapshot.rateLimitResetAt,
                runnerJobs: snapshot.runnerJobs.map(\.context)
            )
            return .json(response, encoder: apiEncoder)
        }

        // MARK: Virtual machines & images

        await server.appendRoute("GET /api/v1/vms") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            do {
                let items = try await virtualMachineProvider.listVirtualMachineDetails()
                await jobHandler.confirmInventory(names: Set(items.map(\.name)))
                var vms = [VirtualMachineDTO]()
                for item in items { vms.append(await virtualMachineDTO(from: item, ipAddress: nil)) }
                return .json(VirtualMachineListResponse(virtualMachines: vms), encoder: apiEncoder)
            } catch {
                return .jsonError("Failed to list virtual machines", statusCode: .init(500, phrase: "Internal Server Error"))
            }
        }

        await server.appendRoute("GET /api/v1/vms/:name") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let name = request.routeParameters["name"] else {
                return .jsonError("Invalid virtual machine name", statusCode: .badRequest)
            }
            let items: [VirtualMachineListItem]
            do { items = try await virtualMachineProvider.listVirtualMachineDetails() } catch {
                return .jsonError("Failed to inspect virtual machine inventory", statusCode: .badGateway)
            }
            guard let item = items.first(where: { $0.name == name }) else {
                return .jsonError("Virtual machine not found", statusCode: .notFound)
            }
            let ipAddress = try? await virtualMachineProvider.ipAddress(
                ofVirtualMachineNamed: name, shouldUseArpResolver: settings.netBridgedAdapter != nil
            )
            let detail = (try? await virtualMachineProvider.virtualMachineDetails(name: name)) ?? item
            return .json(await virtualMachineDTO(from: detail, ipAddress: ipAddress), encoder: apiEncoder)
        }

        await server.appendRoute("DELETE /api/v1/vms/:name") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            guard let name = request.routeParameters["name"] else {
                return .jsonError("Invalid virtual machine name", statusCode: .badRequest)
            }
            switch await jobHandler.requestDeletion(name: name) {
            case .conflict:
                return .jsonError("Wait for startup cleanup or cancel routed work on its router", statusCode: .conflict)
            case .accepted:
                return .init(statusCode: .accepted)
            case .unmanaged:
                break
            }
            do {
                try await virtualMachineProvider.deleteVirtualMachine(name: name)
                return .init(statusCode: .noContent)
            } catch {
                return .jsonError("Failed to delete virtual machine", statusCode: .init(500, phrase: "Internal Server Error"))
            }
        }

        await server.appendRoute("POST /api/v1/images/pull") { [weak self] request in
            guard let self else { return .init(statusCode: .badGateway) }
            if let denied = authorizationFailure(for: request) { return denied }
            let pullRequest: ImagePullRequest
            do {
                let bodyData = try await request.bodyData
                pullRequest = try apiDecoder.decode(ImagePullRequest.self, from: bodyData)
            } catch {
                return .jsonError("Invalid request body", statusCode: .badRequest)
            }
            do {
                try await virtualMachineProvider.pullImage(
                    name: pullRequest.name,
                    isInsecure: pullRequest.isInsecure ?? settings.isInsecure
                )
                return .json(["status": "pulled", "name": pullRequest.name], encoder: apiEncoder)
            } catch {
                return .jsonError("Failed to pull image", statusCode: .init(500, phrase: "Internal Server Error"))
            }
        }

        // MARK: OpenAPI spec & docs

        await server.appendRoute("GET /api/v1/openapi.yaml") { _ in
            APIDocs.yamlResponse(Data(OpenAPISpec.yaml.utf8))
        }

        await server.appendRoute("GET /api/v1/docs") { _ in
            APIDocs.redocResponse(title: "tart-executor API")
        }
    }

    func pauseResponse(for request: HTTPRequest) async -> HTTPResponse {
        if let denied = authorizationFailure(for: request) { return denied }
        do {
            let state = try await apiDecoder.decode(ExecutorPauseState.self, from: request.bodyData)
            await jobHandler.setPaused(state.paused)
            return .json(ExecutorPauseState(paused: await jobHandler.paused), encoder: apiEncoder)
        } catch {
            return .jsonError("Expected a boolean paused field", statusCode: .badRequest)
        }
    }

    /// Returns a `401` response when a token is configured and the request is not authorized,
    /// otherwise `nil`.
    nonisolated func authorizationFailure(for request: HTTPRequest) -> HTTPResponse? {
        guard APIAuth.isAuthorized(authorizationHeader: request.headers[.authorization], token: settings.apiToken) else {
            return .jsonError("Unauthorized", statusCode: .unauthorized)
        }
        return nil
    }

    /// Builds a `VirtualMachineDTO` from a Tart listing item, deriving the owning job id for
    /// executor-managed VMs whose name follows the `tart-executor-<jobId>-<uuid>` convention and
    /// carrying through the state/size/source detail from `tart list --format json`.
    nonisolated func virtualMachineDTO(from item: VirtualMachineListItem, ipAddress: String?) async -> VirtualMachineDTO {
        let prefix = ExecutorConstants.virtualMachineNamePrefix
        let jobId = VirtualMachineIdentity.jobID(name: item.name, prefix: prefix)
        let attribution = await jobHandler.attribution(for: item.name)
        return VirtualMachineDTO(
            name: item.name,
            ipAddress: ipAddress,
            jobId: jobId,
            managedByExecutor: jobId != nil,
            state: item.state,
            running: item.running,
            sizeGB: item.sizeGB,
            diskGB: item.diskGB,
            source: item.source,
            createdForJob: attribution.createdFor,
            assignedJob: attribution.assigned,
            cpu: item.cpu, memory: item.memory, os: item.os
        )
    }
}
