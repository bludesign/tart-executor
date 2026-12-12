// Generated from Packages/RouterApp/Sources/RouterApp/Resources/openapi.yaml by scripts/generate-openapi-spec.sh. Do not edit by hand.
// swiftlint:disable file_length
// swiftlint:disable:next type_body_length
enum OpenAPISpec {
    static let yaml = #"""
openapi: 3.1.0
info:
  title: tart-router management API
  description: >-
    Management & debugging API for a tart-router instance. Exposes job introspection and control,
    the executor (host) fleet and their last-polled status, effective settings, and health.


    When an `apiToken` is configured in `~/tart-router.yaml`, every `/api/v1/*` endpoint except
    `/health`, `/openapi.yaml`, and `/docs` requires an `Authorization: Bearer <token>` header.


    Automatic reconciliation is enabled by default. Configure `reconciliation.enabled`,
    `reconciliation.intervalSeconds` (default 60), and optional shared
    `reconciliation.executorApiToken` in the router YAML. Upgrade the router and executors
    together and grant their GitHub App `Actions: read`. The router uses executor APIs for fresh
    queued-job discovery and exact status checks; missing scan results or failed lookups never
    imply completion. Confirmed completion removes tracking and requests retirement of the exact runner. The
    executor API token is configuration-only and is never returned by this API.
  version: 0.25.0
servers:
  - url: /api/v1
    description: Served on the router's listen port (see `port`, e.g. 3251).
security:
  - bearerAuth: []
tags:
  - name: Health
  - name: Jobs
  - name: Hosts
  - name: Settings
paths:
  /health:
    get:
      tags: [Health]
      summary: Liveness and version
      security: []
      responses:
        "200":
          description: Service is up.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/HealthResponse" }
  /status:
    get:
      tags: [Health]
      summary: Router queue and capacity status
      responses:
        "200":
          description: Status snapshot.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterStatusResponse" }
        "401": { $ref: "#/components/responses/Unauthorized" }
  /settings:
    get:
      tags: [Settings]
      summary: Effective settings
      responses:
        "200":
          description: The router's effective configuration (no secrets).
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterSettingsResponse" }
        "401": { $ref: "#/components/responses/Unauthorized" }
  /jobs:
    get:
      tags: [Jobs]
      summary: List tracked jobs
      responses:
        "200":
          description: The jobs currently tracked by the router.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterJobsResponse" }
        "401": { $ref: "#/components/responses/Unauthorized" }
  /jobs/{id}:
    get:
      tags: [Jobs]
      summary: Get a single job
      parameters:
        - $ref: "#/components/parameters/JobId"
      responses:
        "200":
          description: The job.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterJobDTO" }
        "400": { $ref: "#/components/responses/BadRequest" }
        "401": { $ref: "#/components/responses/Unauthorized" }
        "404": { $ref: "#/components/responses/NotFound" }
  /jobs/{id}/cancel:
    post:
      tags: [Jobs]
      summary: Cancel a single job by id
      description: >-
        Suspends dispatch, checks executor inventory and cancels the specific job on its
        executor when necessary. Jobs sharing the same labels are unaffected.
        After a lost reply, a retry can confirm removal of the previously targeted runner
        using a complete fleet inventory.
      parameters:
        - $ref: "#/components/parameters/JobId"
      responses:
        "200":
          description: The job was cancelled.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/CancelResponse" }
        "401": { $ref: "#/components/responses/Unauthorized" }
        "404":
          description: No job with that id was tracked.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/CancelResponse" }
        "502":
          description: Cancellation could not be confirmed. Dispatch is suspended. Retry the cancellation.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/ErrorResponse" }
  /jobs/cancel:
    post:
      tags: [Jobs]
      summary: Cancel jobs by label set (fanned out to all hosts)
      requestBody:
        required: true
        content:
          application/json:
            schema: { $ref: "#/components/schemas/CancelJobsRequest" }
      responses:
        "200":
          description: The cancel request was fanned out to all hosts.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/CancelResponse" }
        "400": { $ref: "#/components/responses/BadRequest" }
        "401": { $ref: "#/components/responses/Unauthorized" }
        "502":
          description: Matching queued jobs and confirmed cancellations were removed. Unconfirmed running jobs remain suspended for a retry.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/ErrorResponse" }
  /jobs/dispatch:
    post:
      tags: [Jobs]
      summary: Queue and place a job the router does not have
      description: >-
        Queues a GitHub Actions job the router never received a webhook for, or received and
        lost, and places it exactly like a webhook-delivered job: by executor priority, honouring
        each host's capacity and CPU/memory limits. Paused hosts are excluded even
        when using `force`. Jobs pinned to a paused host stay queued until it resumes.


        Unlike the webhook path, this reports when nothing could take the job
        (`no_host_available`) instead of only logging it.
      requestBody:
        required: true
        content:
          application/json:
            schema: { $ref: "#/components/schemas/RouterDispatchRequest" }
      responses:
        "200":
          description: >-
            The job was placed (`started: true`), queued for capacity (`reason: no_host_available`)
            or held pending an ownership check (`reason: uncertain`). Force cannot override an uncertain delivery.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterDispatchResponse" }
        "400": { $ref: "#/components/responses/BadRequest" }
        "401": { $ref: "#/components/responses/Unauthorized" }
        "404":
          description: The named host is not configured on this router.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/ErrorResponse" }
        "409":
          description: The router already tracks this job. Force cannot override active delivery or cancellation.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterDispatchResponse" }
        "422":
          description: Configured labels are missing or resource overrides are invalid.
          content:
            application/json:
              schema:
                oneOf:
                  - { $ref: "#/components/schemas/RouterDispatchResponse" }
                  - { $ref: "#/components/schemas/ErrorResponse" }
  /hosts:
    get:
      tags: [Hosts]
      summary: List executors and their last-polled status
      responses:
        "200":
          description: The configured executors.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterHostsResponse" }
        "401": { $ref: "#/components/responses/Unauthorized" }
  /hosts/{hostname}:
    get:
      tags: [Hosts]
      summary: Get a single executor
      parameters:
        - name: hostname
          in: path
          required: true
          schema: { type: string }
      responses:
        "200":
          description: The executor.
          content:
            application/json:
              schema: { $ref: "#/components/schemas/RouterHostDTO" }
        "401": { $ref: "#/components/responses/Unauthorized" }
        "404": { $ref: "#/components/responses/NotFound" }
  /hosts/refresh:
    post:
      tags: [Hosts]
      summary: Force an immediate status re-poll of all executors
      responses:
        "202":
          description: A status refresh was triggered.
        "401": { $ref: "#/components/responses/Unauthorized" }
components:
  securitySchemes:
    bearerAuth:
      type: http
      scheme: bearer
  parameters:
    JobId:
      name: id
      in: path
      required: true
      description: GitHub workflow job id.
      schema: { type: integer }
  responses:
    Unauthorized:
      description: A bearer token is configured and was missing or invalid.
      content:
        application/json:
          schema: { $ref: "#/components/schemas/ErrorResponse" }
    BadRequest:
      description: The request was malformed.
      content:
        application/json:
          schema: { $ref: "#/components/schemas/ErrorResponse" }
    NotFound:
      description: The resource was not found.
      content:
        application/json:
          schema: { $ref: "#/components/schemas/ErrorResponse" }
  schemas:
    ErrorResponse:
      type: object
      required: [error]
      properties:
        error: { type: string }
    HealthResponse:
      type: object
      required: [status, service, version, startedAt, uptimeSeconds]
      properties:
        status: { type: string }
        service: { type: string }
        version: { type: string }
        startedAt: { type: string, format: date-time }
        uptimeSeconds: { type: number }
    WorkflowAction:
      type: string
      enum: [router_start, waiting, queued, in_progress, completed, unknown]
    TartHostStatus:
      type: object
      required:
        [inProgressJobs, pendingJobs, startedPendingJobs, activeVirtualMachines,
         virtualMachineLimit, cpuLimit, cpuUsed, totalMemory, memoryUsed]
      properties:
        paused:
          type: boolean
          description: True when the executor blocks new VM starts. Older executors omit this field.
        inProgressJobs: { type: integer }
        pendingJobs: { type: integer }
        startedPendingJobs: { type: integer }
        activeVirtualMachines: { type: integer }
        virtualMachineLimit: { type: integer }
        cpuLimit:
          type: integer
          description: Aggregate CPU capacity configured by the executor.
        cpuUsed: { type: integer }
        totalMemory:
          type: integer
          description: Aggregate VM memory capacity configured by the executor, in binary MB.
        memoryUsed: { type: integer }
        defaultCpu:
          type: [integer, "null"]
          description: Per-VM CPU used when a job omits the cpu label.
        defaultMemory:
          type: [integer, "null"]
          description: Per-VM memory used when a job omits the memory label, in binary MB.
    RouterStatusResponse:
      type: object
      required:
        [hostname, pendingJobs, pendingJobsUnsent, pendingJobsQueued,
         availableVirtualMachines, availableHosts]
      properties:
        hostname: { type: string }
        pendingJobs: { type: integer }
        pendingJobsUnsent: { type: integer }
        pendingJobsQueued: { type: integer }
        availableVirtualMachines:
          type: integer
          description: Remaining VM capacity on reachable, unpaused executors.
        availableHosts:
          type: integer
          description: Number of reachable, unpaused executors.
    RouterHostConfigDTO:
      type: object
      required: [hostname, url, priority]
      properties:
        hostname: { type: string }
        url: { type: string }
        priority: { type: integer }
        cpuLimit:
          type: [integer, "null"]
          description: Optional per-job CPU maximum; separate from aggregate executor capacity.
        memoryLimit:
          type: [integer, "null"]
          description: Optional per-job memory maximum in binary MB; separate from aggregate executor capacity.
    RouterSettingsResponse:
      type: object
      required: [hostname, labels, port, authEnabled, hosts]
      properties:
        hostname: { type: string }
        labels:
          type: array
          items: { type: string }
        port: { type: integer }
        loggingEndpoint: { type: [string, "null"] }
        authEnabled:
          type: boolean
          description: Whether a bearer token is configured for this API.
        hosts:
          type: array
          items: { $ref: "#/components/schemas/RouterHostConfigDTO" }
    RouterJobDTO:
      type: object
      required: [id, action, labels, receivedAt]
      properties:
        github:
          $ref: "#/components/schemas/GitHubJobContext"
        id: { type: integer }
        action: { $ref: "#/components/schemas/WorkflowAction" }
        labels:
          type: array
          items: { type: string }
        sentToHost:
          type: [string, "null"]
          description: Hostname of the executor this job was dispatched to, if any.
        uncertainHost:
          type: string
          description: Host awaiting inventory confirmation after an ambiguous delivery.
        cancellationRequested:
          type: boolean
          description: Dispatch is suspended while cancellation awaits confirmation.
        receivedAt: { type: string, format: date-time }
        sentAt: { type: [string, "null"], format: date-time }
        repository:
          type: [string, "null"]
          description: Repository in owner/repo form, used for exact GitHub status reconciliation.
    RouterJobsResponse:
      type: object
      required: [jobs]
      properties:
        jobs:
          type: array
          items: { $ref: "#/components/schemas/RouterJobDTO" }
    RouterHostDTO:
      type: object
      required: [hostname, url, priority, reachable]
      properties:
        hostname: { type: string }
        url: { type: string }
        priority: { type: integer }
        cpuLimit: { type: [integer, "null"] }
        memoryLimit: { type: [integer, "null"] }
        reachable:
          type: boolean
          description: Whether the last status poll of this executor succeeded.
        lastStatus:
          oneOf:
            - { $ref: "#/components/schemas/TartHostStatus" }
            - { type: "null" }
    RouterHostsResponse:
      type: object
      required: [hosts]
      properties:
        hosts:
          type: array
          items: { $ref: "#/components/schemas/RouterHostDTO" }
    CancelJobsRequest:
      type: object
      required: [labels]
      properties:
        labels:
          type: array
          items: { type: string }
          uniqueItems: true
    CancelResponse:
      type: object
      required: [cancelled]
      properties:
        cancelled: { type: boolean }
        cancelledCount: { type: [integer, "null"] }
    DispatchSkipReason:
      type: string
      enum: [virtual_machine_exists, already_tracked, at_capacity, label_mismatch, no_host_available, uncertain]
      description: Why nothing was started.
    RouterDispatchRequest:
      type: object
      required: [id, labels]
      properties:
        github:
          $ref: "#/components/schemas/GitHubJobContext"
        id:
          type: integer
          description: GitHub workflow job id.
        labels:
          type: array
          minItems: 1
          items: { type: string }
          description: >-
            The job's complete GitHub label set, with values unchanged. These become the runner's
            `--labels`; removing or changing required labels can leave the machine idle while
            GitHub continues waiting. Copy the array straight from the job.
        repository:
          type: [string, "null"]
          description: >-
            Repository in owner/repo form. Include this so reconciliation can check the job's
            exact GitHub status even after its run leaves the scanner's recent-run window.
        host:
          type: [string, "null"]
          description: >-
            Restricts placement to this executor. Omit to let the router choose by priority.
        force:
          type: [boolean, "null"]
          description: >-
            Re-places a tracked job and permits a previously cancelled job to run again.
            Requires the executor API token when configured. Pause, capacity, cleanup and
            pending cancellation or delivery checks still apply. The router checks the complete
            fleet inventory on the pass that sends the request, including after a pause.
    RouterDispatchResponse:
      type: object
      required: [started, jobId, forced]
      properties:
        started: { type: boolean }
        jobId: { type: integer }
        sentToHost:
          type: [string, "null"]
          description: Executor the job was handed to, or where it already was on a conflict.
        forced: { type: boolean }
        reason:
          oneOf:
            - $ref: "#/components/schemas/DispatchSkipReason"
            - type: "null"
        message: { type: [string, "null"] }

    GitHubJobContext:
      type: object
      description: Display metadata and positive runner observations, independent of scheduling.
      required: [workflowJobId]
      properties:
        workflowJobId: { type: string, description: Canonical decimal GitHub job identifier. }
        workflowRunId: { type: [string, "null"] }
        repository: { type: [string, "null"] }
        name: { type: [string, "null"] }
        workflowName: { type: [string, "null"] }
        htmlUrl: { type: [string, "null"] }
        runUrl: { type: [string, "null"] }
        runTitle: { type: [string, "null"] }
        event: { type: [string, "null"] }
        actor: { type: [string, "null"] }
        headBranch: { type: [string, "null"] }
        headSha: { type: [string, "null"] }
        status: { type: [string, "null"] }
        conclusion: { type: [string, "null"] }
        runnerName: { type: [string, "null"] }
        source: { type: [string, "null"] }
        runNumber: { type: [integer, "null"] }
        runAttempt: { type: [integer, "null"] }
        createdAt: { type: [string, "null"], format: date-time }
        startedAt: { type: [string, "null"], format: date-time }
        completedAt: { type: [string, "null"], format: date-time }
        observedAt: { type: [string, "null"], format: date-time }
        warnings:
          type: [array, "null"]
          items: { type: string }
"""#
}
