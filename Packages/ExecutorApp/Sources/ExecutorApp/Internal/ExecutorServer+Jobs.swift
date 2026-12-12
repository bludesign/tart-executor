import FlyingFox
import Foundation
import GitHubDomain
import TartCommon

extension ExecutorServer {
    func routerResponse(for request: HTTPRequest) async -> HTTPResponse {
        guard let delivery = try? await apiDecoder.decode(WebhookResponse.self, from: request.bodyData) else {
            return .init(statusCode: .badRequest)
        }
        let force = delivery.force == true
        if force, let denied = authorizationFailure(for: request) { return denied }
        let job = WorkflowJob(
            id: delivery.workflow_job.id, action: .routerStart,
            labels: delivery.workflow_job.labels, github: delivery.jobContext
        )
        await jobHandler.observeJob(delivery.jobContext)
        return .init(statusCode: await handleWorkflowJob(job, forceRouterAdmission: force))
    }

    /// Validates a workflow job's labels and hands it to the job handler. Shared by the webhook
    /// routes (`POST /` and `POST /router`) so the management API can never take a different
    /// path to a virtual machine than GitHub does.
    func handleWorkflowJob(_ workflowJob: WorkflowJob, runnerName: String? = nil, forceRouterAdmission: Bool = false) async -> HTTPStatusCode {
        let pendingJob: ExecutorPendingJob
        do {
            pendingJob = try planner.makePendingJob(
                for: workflowJob,
                netBridgedAdapter: settings.netBridgedAdapter,
                isHeadless: settings.isHeadless
            )
        } catch {
            logPlanFailure(error, workflowJob: workflowJob)
            return workflowJob.action == .routerStart ? .conflict : .badGateway
        }

        logger.info("Executor Handle Workflow Job Received", parameters: [
            LogParameterKey.workflowJobId: "\(workflowJob.id)",
            LogParameterKey.action: workflowJob.action.rawValue,
            LogParameterKey.imageName: pendingJob.imageName,
            LogParameterKey.isInsecure: "\(pendingJob.isInsecure)",
            LogParameterKey.cpu: pendingJob.cpu.map { "\($0)" } ?? "default",
            LogParameterKey.memory: pendingJob.memory.map { "\($0)" } ?? "default"
        ])

        if workflowJob.action == .routerStart {
            switch await jobHandler.routerAdmission(pendingJob, force: forceRouterAdmission) {
            case .accepted:
                return .ok
            case .cleaningUp:
                return .locked
            case .rejected:
                return .conflict
            }
        }
        return await jobHandler.handle(pendingJob: pendingJob, runnerName: runnerName) ? .ok : .badGateway
    }

    /// Handles `POST /api/v1/jobs/dispatch`: starts a machine for a job the executor never heard
    /// about, or heard about and lost.
    func dispatchResponse(for request: HTTPRequest) async -> HTTPResponse {
        let dispatchRequest: ExecutorDispatchRequest
        do {
            let bodyData = try await request.bodyData
            dispatchRequest = try apiDecoder.decode(ExecutorDispatchRequest.self, from: bodyData)
        } catch {
            return .jsonError("Invalid request body", statusCode: .badRequest)
        }
        guard dispatchRequest.id > 0,
              dispatchRequest.github.map({ $0.workflowJobId == String(dispatchRequest.id) }) ?? true else {
            return .jsonError("Invalid or mismatched job id", statusCode: .badRequest)
        }
        guard !dispatchRequest.labels.isEmpty else {
            return .jsonError("labels must not be empty", statusCode: .badRequest)
        }

        var context = dispatchRequest.github ?? GitHubJobContext(workflowJobId: String(dispatchRequest.id))
        if let repository = dispatchRequest.repository {
            guard context.repository == nil || context.repository == repository else {
                return .jsonError("Repository does not match job context", statusCode: .badRequest)
            }
            context.repository = repository
        }
        let force = dispatchRequest.force ?? false
        let workflowJob = WorkflowJob(
            id: dispatchRequest.id,
            action: .queued,
            labels: Set(dispatchRequest.labels),
            github: context
        )

        let pendingJob: ExecutorPendingJob
        do {
            pendingJob = try planner.makePendingJob(
                for: workflowJob,
                netBridgedAdapter: settings.netBridgedAdapter,
                isHeadless: settings.isHeadless
            )
        } catch {
            logPlanFailure(error, workflowJob: workflowJob)
            // 422 rather than 400: the body parsed fine, these labels just cannot run here.
            let response = ExecutorDispatchResponse(
                started: false,
                jobId: workflowJob.id,
                hostname: settings.hostname,
                forced: force,
                reason: .labelMismatch,
                message: error.localizedDescription
            )
            return .json(response, statusCode: .unprocessableContent, encoder: apiEncoder)
        }

        let plan = pendingJob.plan
        let outcome = await jobHandler.dispatch(pendingJob: pendingJob, force: force)
        switch outcome {
        case let .started(vmName):
            let response = ExecutorDispatchResponse(
                started: true,
                jobId: workflowJob.id,
                hostname: settings.hostname,
                vmName: vmName,
                imageName: plan.imageName,
                cpu: plan.cpu,
                memory: plan.memory,
                forced: force
            )
            return .json(response, encoder: apiEncoder)
        case let .skippedVirtualMachineExists(vmName):
            return .json(
                ExecutorDispatchResponse(
                    started: false,
                    jobId: workflowJob.id,
                    hostname: settings.hostname,
                    vmName: vmName,
                    forced: force,
                    reason: .virtualMachineExists,
                    message: "A virtual machine for this job already exists. Cancel the job first to replace it."
                ),
                statusCode: .conflict,
                encoder: apiEncoder
            )
        case .skippedPaused:
            return .json(
                ExecutorDispatchResponse(
                    started: false,
                    jobId: workflowJob.id,
                    hostname: settings.hostname,
                    forced: force,
                    reason: .paused,
                    message: "This executor is paused. Resume it or choose another executor."
                ),
                statusCode: .conflict,
                encoder: apiEncoder
            )
        case let .skippedAlreadyTracked(state):
            return .json(
                ExecutorDispatchResponse(
                    started: false,
                    jobId: workflowJob.id,
                    hostname: settings.hostname,
                    forced: force,
                    reason: .alreadyTracked,
                    message: state.map { "The job is already tracked as \($0.rawValue)." } ?? "The job already completed or was cancelled."
                ),
                statusCode: .conflict,
                encoder: apiEncoder
            )
        case let .skippedAtCapacity(active, limit):
            return .json(
                ExecutorDispatchResponse(
                    started: false,
                    jobId: workflowJob.id,
                    hostname: settings.hostname,
                    forced: force,
                    reason: .atCapacity,
                    message: "Already running \(active) of \(limit) machines. Pass force to over-commit the host."
                ),
                statusCode: .conflict,
                encoder: apiEncoder
            )
        case let .skippedInsufficientResources(cpuUsed, cpuLimit, memoryUsed, memoryLimit):
            return .json(
                ExecutorDispatchResponse(
                    started: false,
                    jobId: workflowJob.id,
                    hostname: settings.hostname,
                    cpu: plan.cpu,
                    memory: plan.memory,
                    forced: force,
                    reason: .atCapacity,
                    message: "Insufficient aggregate resources: CPU \(cpuUsed)/\(cpuLimit), memory \(memoryUsed)/\(memoryLimit) MB."
                ),
                statusCode: .conflict,
                encoder: apiEncoder
            )
        }
    }

    /// Maps a job's GitHub labels to what this executor would do with it, for the
    /// `GET /api/v1/github/queued-jobs` response.
    nonisolated func queuedJobDTO(for job: GitHubQueuedJob) -> GitHubQueuedJobDTO {
        let workflowJob = WorkflowJob(id: job.id, action: .queued, labels: job.labels)
        var plan: ExecutorJobPlan?
        var mismatchReason: String?
        do {
            plan = try planner.plan(for: workflowJob)
        } catch {
            mismatchReason = error.localizedDescription
        }
        return GitHubQueuedJobDTO(
            id: job.id,
            runId: job.runId,
            name: job.name,
            workflowName: job.workflowName,
            repository: job.repositoryFullName,
            htmlUrl: job.htmlURL,
            labels: job.labels.sorted(),
            createdAt: job.createdAt,
            matchesRunnerLabels: plan != nil,
            labelMismatchReason: mismatchReason,
            imageName: plan?.imageName,
            cpu: plan?.cpu,
            memory: plan?.memory,
            github: job.details?.context
        )
    }

    private func logPlanFailure(_ error: Error, workflowJob: WorkflowJob) {
        switch error {
        case ExecutorJobPlanError.missingRunnerLabels:
            logger.error("Executor Handle Workflow Job Skipped For Labels", parameters: [
                LogParameterKey.workflowJobId: "\(workflowJob.id)",
                LogParameterKey.jobLabels: workflowJob.labels.joined(separator: ","),
                LogParameterKey.tartLabels: gitHubRunnerLabels.joined(separator: ",")
            ])
        case let ExecutorJobPlanError.ambiguousImageLabel(extra):
            logger.error("Executor Handle Workflow Job Skipped For Extra Labels", parameters: [
                LogParameterKey.workflowJobId: "\(workflowJob.id)",
                LogParameterKey.extraLabels: extra.joined(separator: ","),
                LogParameterKey.expectedCount: "1",
                LogParameterKey.actualCount: "\(extra.count)"
            ])
        default:
            logger.error("Executor Handle Workflow Job Skipped", parameters: [
                LogParameterKey.workflowJobId: "\(workflowJob.id)",
                LogParameterKey.error: error.localizedDescription
            ])
        }
    }
}
