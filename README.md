
# tart-executor

`tart-executor` is an app to launch ephemeral virtual machines on demand from Github action jobs using [Tart](https://github.com/cirruslabs/tart).

`tart-router` is an optional app to handle routing Github actions to multiple macOS computers running `tart-executor`.

## 🚀 Getting Started

### Tart

The standalone `tart-executor` and `tart-router` binaries require macOS 26 or later.

First install Tart if not already installed on all macOS computers running VMs:

```bash
brew install cirruslabs/cli/tart
```

### Tart Executor

Install `tart-executor` on all macOS computers that will run VMs:

```bash
brew tap bludesign/tart
brew install bludesign/tart/tart-executor
```

Create config file in home directory named `tart-executor.yaml`

```yaml
# Host name for metrics and logs (requried)
hostname: server
# Total CPU capacity used for aggregate VM scheduling (required)
cpuLimit: 10
# Total memory capacity used for aggregate VM scheduling, in binary MB (required)
totalMemory: 16384
# Optional logging endpoint URL to send NDJSON via HTTP POST (optional)
loggingEndpoint: http://10.0.1.50:8080/logs
# Optional bearer token protecting the management API at /api/v1/* (optional)
# When set, /api/v1/* (except /health, /openapi.yaml, /docs) requires the header
# Authorization: Bearer <token>. When omitted the management API is open.
apiToken: change-me-secret
tart:
  # Custom home folder to use for Tart if you use an external drive you will need to allow access when the dialog shows up (optional)
  homeFolder: /Volumes/Files/tart
  # Run VMs in headless mode (optional)
  isHeadless: true
  # Array of OCI registries that use insecure pulls (optional)
  insecureDomains:
    - 10.0.1.100
  # Max VMs to run at a time. This will not work higher then 2 because of Apple's EULA and Virtualization.Framework limit (required)
  numberOfVirtualMachines: 2
  # Optional positive timeouts in seconds. These are the defaults.
  provisioningTimeoutSeconds: 1800  # Pull, clone and configure
  startupTimeoutSeconds: 300        # Boot through runner registration
  idleTimeoutSeconds: 600           # Wait for work after registration
  # SSH username and password for Tart's images this is admin for username and password
  ssh:
    username: admin
    password: admin
  # Default CPU count to use per VM recommend setting this to machine CPU count/2. If not set will use jobs label if set or images default (optional)
  defaultCpu: 5
  # Default memory to use per VM. If not set will use jobs label if set or images default (optional)
  defaultMemory: 6144
github:
  # organization or repo (required)
  runnerScope: organization
  # Required for organization runner scope leave out for repo scope
  organizationName: bludesign
  # Required for repo runner scope leave out for organization scope
  ownerName: bludesign
  # Required for repo runner scope leave out for organization scope
  repositoryName: tart
  # Github app ID (required)
  appId: 1234567
  # Path to private key for github app (required)
  privateKey: /Users/server/private-key.pem
  # Scanning GitHub for jobs that are queued but have no runner (optional, on by default).
  # Powers GET /api/v1/github/queued-jobs. Requires the GitHub App to have Actions: read.
  scan:
    # Set to false to disable scanning entirely; the endpoint then answers 503 (optional)
    enabled: true
    # How long a scan result is served before refreshing in the background (optional)
    cacheSeconds: 30
    # How long the repository list is reused before being re-fetched (optional)
    repositoryCacheSeconds: 600
    # Most repositories to visit in one scan, most-recently-pushed first (optional)
    maxRepositories: 200
    # Requests in flight at once. Raising this risks GitHub's secondary rate limits (optional)
    maxConcurrentRequests: 4
    # Most recent workflow runs inspected per repository (optional, bounded to 100)
    runsPerRepository: 50
    # Wall-clock budget for one scan in seconds (optional)
    timeoutSeconds: 20
    # Abort the scan when fewer than this many GitHub API requests remain (optional)
    rateLimitFloor: 200
    # Only scan these owner/repo names. Leave out to scan every installed repository (optional)
    includeRepositories:
      - bludesign/tart
    # Never scan these owner/repo names (optional)
    excludeRepositories:
      - bludesign/archive
runner:
  # Runner label to look for in Github action job labels to create VM (required)
  labels: tartelet
webhook:
  # Port to listen for webhook calls (required)
  port: 3250
  # URL for tart-router no trailing slash only needed if using tart-router
  routerUrl: http://10.0.4.1:3251
```

Run by typing `tart-executor` into terminal.

### Tart Router

Optionally if running VMs on multiple macOS computers install `tart-router` on one computer. Make sure you are aware of the [licensing limits](https://tart.run/licensing/) for Tart. This can be run on a computer that is also running `tart-executor` as long as the webhook port is different or a seperate computer:

```bash
brew tap bludesign/tart
brew install bludesign/tart/tart-router
```

Create config file in home directory named `tart-router.yaml`

```yaml
# Host name for metrics and logs (requried)
hostname: macbook-router
# Runner label to look for in Github action job labels should match the tart-executors (required)
labels: tartelet
# Port to listen on for Github webhook calls (required)
port: 3251
# Optional logging endpoint URL to send NDJSON via HTTP POST (optional)
loggingEndpoint: http://10.0.1.50:8080/logs
# Optional bearer token protecting the management API at /api/v1/* (optional)
# When set, /api/v1/* (except /health, /openapi.yaml, /docs) requires the header
# Authorization: Bearer <token>. When omitted the management API is open.
apiToken: change-me-secret
# Repair missed queued/completed webhooks using the executors' GitHub access (optional)
reconciliation:
  # Enabled by default. Upgrade both tart-router and tart-executor for automatic recovery.
  enabled: true
  # Delay between reconciliation passes, in seconds (optional, default 60)
  intervalSeconds: 60
  # Shared executor management API token, if the executors configure apiToken (optional).
  # This authenticates calls to executors and is independent of the router's own apiToken.
  executorApiToken: change-me-secret
# Array of tart-executor hosts to forward Github action jobs to (required)
hosts:
    # Hostname set in config for tart-executor (required)
  - hostname: server-1
    # URL for tart-executor no trailing slash (required)
    url: http://127.0.0.1:3250
    # Priority to send jobs to host (required)
    priority: 0
    # Per-job CPU maximum. Aggregate capacity comes from the executor's cpuLimit (optional)
    cpuLimit: 5
    # Per-job memory maximum. Aggregate capacity comes from the executor's totalMemory (optional)
    memoryLimit: 8192
  - hostname: server-2
    url: http://10.0.4.2:3250
    priority: 1
  - hostname: server-3
    url: http://10.0.4.3:3250
    priority: 2
```

Run by typing `tart-router` into terminal.

The router treats each host's `cpuLimit` and `memoryLimit` as per-job maximums. Before
dispatching, it also checks the executor's live aggregate CPU and memory usage and its virtual
machine count. A job without an explicit `cpu:` or `memory:` label uses the executor's configured
default for scheduling when available. Unknown resource values retain the previous behavior and
do not block dispatch. For example, a 10-CPU / 28672-MB executor can use router per-job limits of
`cpuLimit: 10` and `memoryLimit: 28672`: a 7-CPU / 24576-MB job can share the host with a
2-CPU / 4096-MB job, while another 7-CPU / 24576-MB job waits for resources.

Each resource label (`cpu:`, `memory:`, `minCpu:`, `minMemory:`) accepts one positive
whole number. Conflicting or malformed overrides are rejected, including on forced dispatch.

### Github App

`tart-executor` will automatically register the virtual machine as a runner on a GitHub organization or on a specified repository. In order to do this it must be configured with the relevant credentials. Follow the steps below to add the credentials to `tart-executor`. You can reuse the credentials from the GitHub App on all host machines running `tart-executor`.

1. Create a GitHub App on your organization or account. This can be done by under "Developer settings" in your organization's or your personal settings or by following this link when creating the GitHub app on a personal account or the following link when creating the GitHub app on an organization: https://github.com/organizations/{YOUR_ORGANIZATION_NAME}/settings/apps. Remember to change the link to include the name of your organization if needed.
2. When creating the GitHub App, the required permissions depend on whether you are creating the app for an organization or a personal account. 3. 3. Organizations should enable the Organization: `Actions` and `Self-hosted` runners (Read and write) permission and personal accounts should enable the Repository: `Actions`, `Administration` and `Metadata` (Read and write) permissions.
4. Under subscribe to events check `Workflow job`.
5. Set the `Webhook URL` to the URL that is reachable by Github that goes to the webhook server on `tart-executor` or `tart-router` if using the router.
6. After creating the app install the GitHub app on your organization.
7. Select "Generate a private key". `tart-executor` will use this to send authorized requests to the API. The generated key should automatically be downloaded.
8. Transfer the generated private key to your `tart-executor` machines and set the path in the config.

#### Actions: read (required for scanning and automatic recovery)

Queued-job scans, exact job-status lookups, and automatic recovery need the repository permission **`Actions` (Read)**, on top of the permissions above. Metadata read is already implicit and covers the repository listing.

If you are adding this to an App that already exists, GitHub treats it as a permission update: request it in the App's settings, then an organization owner has to **approve it on the installation**. Until they do, every scan is denied with `Resource not accessible by integration`, and the endpoint reports that in `warnings` (it returns `200` with an empty `jobs` array, so read the warnings rather than concluding the queue is empty).

### Recovering a job that is stuck without a runner

The router automatically repairs missed webhooks, with reconciliation enabled by default. Upgrade both `tart-router` and the executors: the router uses an executor's GitHub App credentials through its management API, so GitHub credentials stay on the executors. Keep `github.scan.enabled: true` on a reachable executor and approve the App's `Actions: read` permission. If executor management APIs require a bearer token, set the shared token in the router's `reconciliation.executorApiToken`. Inventory, lifecycle updates and cancellation use this token even when automatic GitHub reconciliation is disabled.

Each pass requests a fresh queued-job scan, checks an unknown job's exact GitHub status, and queues it through the normal resource and duplicate guards. It also checks tracked jobs with known repositories and removes records GitHub explicitly reports as completed. A missing job in a scan, failed authentication, or a failed lookup never counts as completion. Confirmed completion retires the exact assigned runner after a grace period. A separate VM created for the same job is only retired if it is still unassigned and safe to stop. Recently completed IDs are remembered so delayed webhooks cannot recreate them.

Before provisioning a recovered job, the router checks every executor's job inventory. An executor keeps ownership of its pending jobs even when GitHub assigns their VMs to other jobs. If any executor is still cleaning up after startup or its inventory is unavailable, recovery waits for a complete inventory. Exact status checks for tracked jobs can still run.

The `github.scan` settings bound the number of repositories and runs, elapsed time, and API requests. If the recent-run page is full, the scanner also checks separate queued and in-progress run pages so newer completed runs cannot hide an older stuck job. Each extra page still uses `runsPerRepository`. The scanner inspects only the first 100 jobs of a run and may miss other run states outside the recent page.

When GitHub throttles requests, the scanner pauses discovery, display enrichment, and exact job lookups. It honors `Retry-After` in seconds or HTTP-date format and waits for the primary quota to reset when exhausted. Without a usable deadline, it waits at least one minute. Repeated secondary limits increase the delay. Setting `rateLimitFloor` to zero still respects GitHub's limits.

Check `warnings`, `truncated`, and `scannedAt` when diagnosing a scan. Even `refresh=true` can return an older snapshot after a failed refresh. Automatic recovery rejects stale results. Exact job lookups report unavailable during a pause because scheduling decisions require a fresh answer.

If a router delivery times out or an old allocation is still being deleted, the router holds the job. Manual dispatch reports `reason: uncertain`. Check `uncertainHost` on the router job for the last attempted executor. The router checks all executor inventories and waits at least 15 seconds before retrying a missing allocation. When GitHub reconciliation and repository details are available, it also verifies that GitHub still reports the job as queued. Avoid forcing a replacement while delivery is unresolved.

The router checks up to four missing placements concurrently without delaying unrelated jobs. If GitHub assigns a runner to another job, the router can reserve that job's unassigned VM for the displaced job when the labels and host pin match.

If a VM shows a different running job but the executor's `assignedJobId` is empty, the router may have missed the other job's webhook. During reconciliation it uses the scan's `runnerJobs` to identify that job, then checks both jobs directly with GitHub. The original job must still be queued and the other job must be running on that exact VM. The router then informs the executor of the assignment and checks the fleet for an existing replacement before starting another VM. This also works after a router restart.

For jobs queued directly on an executor, a VM that fails or exits before the job starts is retried after 30 seconds. With GitHub scanning configured and the repository known, a fresh job lookup must confirm the job is still queued. A failed or mismatched lookup defers the retry. Without that configuration, retries rely on webhooks and local tracking. Completion or cancellation stops retries. A pause delays them until capacity becomes available after resume. Standalone executors also rotate through up to four running jobs per pass to recover missed lifecycle events using exact GitHub lookups.

The management API also supports manual recovery without GitHub credentials of your own:

```bash
# What is GitHub waiting on? `matching=all` includes jobs this executor cannot run, each
# annotated with matchesRunnerLabels and why.
curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:3250/api/v1/github/queued-jobs?matching=all' | jq
```

```bash
# Check the exact job, including completed jobs outside the scanner's recent-run window.
curl -s -H "Authorization: Bearer $TOKEN" \
  'http://127.0.0.1:3250/api/v1/github/jobs/123456?repository=bludesign/tart' | jq
```

```bash
# Start a VM for one. Pass the job's labels exactly as the scan reported them.
curl -s -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"id":123456,"labels":["tartelet","ghcr.io/cirruslabs/macos-sequoia-xcode:latest"]}' \
  http://127.0.0.1:3250/api/v1/jobs/dispatch | jq
```

Send it to the router instead (`http://127.0.0.1:3251/api/v1/jobs/dispatch`) to have it placed on whichever executor has capacity, optionally pinning one with `"host": "server-1"`. Include `"repository": "bludesign/tart"` so the router can check its exact status later. Webhooks and automatic discovery supply this repository metadata automatically; older manual dispatches without it can only acquire it if a later scan finds the job.

Pass the complete label set, including `cpu:`/`memory:` labels, unchanged. These become the runner's registered labels. Removing or changing required labels can leave the VM idle while GitHub continues waiting. On the executor, `force` bypasses tracking and capacity guards. A pause or an existing VM for that job ID still blocks dispatch.

On the router, `force` can queue a previously cancelled job again, including on the same executor after cleanup. The router checks every executor for ownership on the scheduling pass that sends the request, even after waiting for a host to resume or capacity to open up. When the executor requires authentication, configure `reconciliation.executorApiToken` for this override. Pause, capacity limits, unresolved delivery, cleanup and pending cancellation still block replacement.

### Checking webhook ingress

A successful HTTP status alone does not prove the service received a webhook. An interactive Cloudflare Access sign-in page can return `200` with `Content-Type: text/html`, causing GitHub to record success while the router receives nothing. In the GitHub App's recent deliveries, inspect the response headers and body, then correlate the delivery's job ID with service logs. After correcting ingress, redeliver affected events or let reconciliation recover queued jobs.

Use a dedicated authenticated webhook path that GitHub deliveries can reach without interactive sign-in, while keeping management APIs protected. For example, an ingress proxy can [validate GitHub's signed webhook requests](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries) before forwarding them. Signature verification is not implemented by `tart-router` or `tart-executor` itself; configuring a GitHub webhook secret alone does not add verification here. Reconciliation does not change ingress or Cloudflare Access settings.

### Brew Service

You can use a brew service to run the executor and router in the background and on startup:

`brew services start tart-executor`

`brew services start tart-router`

### MacOS Local Network Access

The first time you run `tart-executor` on a host machine, macOS shows a popup asking you to allow local network access (and, when a job attaches a disk, removable-volume access). Grant access once. If the current job stalls, cancel it, check GitHub settings for leftover runners, restart `tart-executor` and rerun the job.

### VM ownership, startup and cleanup

Drain and stop the old executor before upgrading. Upgrade the router and executors together.
Only one executor can own a Tart store, even across different ports. The executor uses
`tart.homeFolder` first, then the service's `TART_HOME`, then `~/.tart`. It uses the same
directory for the store lock, Tart commands and disk metrics.

Reserve names of the form `tart-executor-<positive job ID>-<UUID>` for temporary VMs.
After locking the store and binding the HTTP listener, the executor removes leftovers matching
that complete pattern. A name such as `tart-executor-base` is left alone. Startup inventory or
deletion failures keep admission paused and trigger another attempt every 30 seconds.
The management API stays available. Check `startupComplete` on `GET /api/v1/status` or `GET /api/v1/jobs`.

The executor limits provisioning and startup separately. Registration must succeed before the
guest starts listening. A job-start hook marks the runner busy before invoking the image's
`~/.tartelet/pre-run.sh` hook or, if absent, the runner's existing `ACTIONS_RUNNER_HOOK_JOB_STARTED`
hook from `.env`. Before idle retirement, the executor uses a fresh SSH connection to check the
VM identity and worker activity. It temporarily suspends the listener and checks for work again.
If retirement fails, the guest resumes the listener. The idle timeout does not cap the duration
of a running job.

A failed deletion keeps the VM slot and its CPU and memory reservation until deletion succeeds
or Tart confirms the VM is gone. Check `cleanupFailedVMs` and the job's `vmState` during
retries. The `/metrics` endpoint exposes `tart_executor_cleanup_failed` and
`tart_executor_ready_for_maintenance`.

Release binaries are signed with a stable Developer ID (`com.BluDesign.TartExecutor` / `com.BluDesign.TartRouter`, team `B88BRQ88KH`) and notarized by Apple, so this grant is tied to a code-signing identity that stays constant across releases. You only need to allow local network / removable storage access **once** — the permission now persists through `brew upgrade` instead of being requested again on every update.

## 🔌 Management & Debugging API

Both `tart-executor` and `tart-router` expose a JSON management/debugging API under `/api/v1` on the same port they already listen on (the executor's `webhook.port`, e.g. `3250`, and the router's `port`, e.g. `3251`). Use it to inspect and control a running instance: list and stop jobs, manage Tart VMs and images, and view effective settings, status, and health.

### Authentication

Set `apiToken` in the config to require a bearer token. When set, every `/api/v1/*` endpoint except `/health`, `/openapi.yaml`, and `/docs` requires the header `Authorization: Bearer <token>`. When `apiToken` is omitted the API is open, matching the existing endpoints which rely on private-network placement.

### Interactive docs

Each service serves its own OpenAPI 3.1 spec and a browsable Redoc page:

- Spec: `GET /api/v1/openapi.yaml`
- Docs: open `http://<host>:<port>/api/v1/docs` in a browser

### tart-executor endpoints

| Method | Path | Description |
|---|---|---|
| GET | `/api/v1/health` | Liveness and version |
| GET | `/api/v1/status` | Job counts, capacity, and pause state |
| POST | `/api/v1/pause` | Pause or resume new VM starts (body `{"paused":true}` or `{"paused":false}`) |
| GET | `/api/v1/settings` | Effective settings (secrets redacted) |
| GET | `/api/v1/jobs` | List jobs (optional `state` query: `pending`, `in_progress`, `active`) |
| GET | `/api/v1/jobs/{id}` | Job detail |
| POST | `/api/v1/jobs/{id}/cancel` | Cancel one job by id |
| POST | `/api/v1/jobs/cancel` | Cancel by labels (body `{"labels":["..."]}`) |
| POST | `/api/v1/jobs/cancel-all` | Clear pending demand and stop all managed runner tasks |
| POST | `/api/v1/jobs/{id}/retire` | Router request to check a specific allocation for idle retirement (body `{"vmName":"..."}`) |
| POST | `/api/v1/github/runner-events` | Router updates for confirmed assignments and completions |
| POST | `/api/v1/jobs/dispatch` | Start a VM for a job (body `{"id":123,"labels":["..."],"force":false}`) |
| POST | `/api/v1/github/job-observations` | Observe runner assignments without changing lifecycle |
| GET | `/api/v1/github/queued-jobs` | GitHub Actions jobs waiting for a runner (`?matching=all`, `?refresh=true`) |
| GET | `/api/v1/github/jobs/{id}` | Exact GitHub job status; requires `?repository=owner/repo`, including for completed jobs |
| GET | `/api/v1/vms` | List local Tart VMs / images |
| GET | `/api/v1/vms/{name}` | VM detail including IP |
| DELETE | `/api/v1/vms/{name}` | Delete an unmanaged VM (204) or start standalone cancellation and cleanup (202). Routed VMs and startup cleanup return 409. |
| POST | `/api/v1/images/pull` | Pull an image (body `{"name":"...","isInsecure":false}`) |

### Cancelling jobs

Send cancellation to the service that received the job. Use `POST /api/v1/jobs/{id}/cancel`
to stop a specific job. The executor uses the actual runner assignment, even if a different
job triggered VM creation. An unidentified busy runner is protected. An executor can return
409 if it cannot verify the assignment or idle state. A router 502 means cancellation could
not be confirmed. The job shows `cancellationRequested: true` and dispatch for that ID stays suspended.
Restore connectivity or check the assignment, then retry the request. If the executor's reply was
lost, the router can use a complete fleet inventory to confirm that the targeted runner is gone.

Only use `POST /api/v1/jobs/cancel` when you intend to cancel **every** job matching the
exact label set. For assigned VMs, cancellation matches the labels of the job GitHub assigned,
even if the runner was registered with additional labels. The router removes matching queued
jobs and asks all executors to cancel matching runners. Executors report the assigned jobs
they stopped in `cancelledAssignmentIds`, including on a partial HTTP 409 response with `confirmed: false`.
If the router returns 502, only unconfirmed running jobs stay suspended for a cancellation retry.
These APIs control local runner demand. Cancel the workflow in GitHub as well if it should no longer run.

### Pausing an executor

Send this request to the executor you want to pause. Set `paused` to `false` to resume it.

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"paused":true}' http://127.0.0.1:3250/api/v1/pause
```

The response reports the effective state, which stays paused throughout startup cleanup.
Repeating the same request is safe. A manual pause lasts until you resume the executor
or restart its process. VMs already starting or running can
finish, so an existing runner can still receive a matching GitHub job. Wait for
`readyForMaintenance: true` from `GET /api/v1/status` before taking a host offline.
This requires a manual pause, a successful startup sweep and zero remaining managed allocations.
During a pause, you can still inspect or cancel jobs. Direct webhooks queue work for resume, and direct dispatch
returns HTTP 409 with reason `paused` even when forced.

Upgrade both the executors and router so the router can read `paused` from `/status` and report
it in `/api/v1/hosts` under `lastStatus`. Paused executors remain reachable and contribute
no available hosts or VM slots. The router tries other eligible hosts and keeps a job queued
when all eligible hosts are paused, including a job pinned to one paused host. Older executors
omit `paused` and remain eligible for work.

### Fleet inventory and GitHub attribution

`GET /api/v1/vms` lists **all local Tart VMs** visible to the executor, including manually created
machines. It uses the executor service user's configured Tart store.
VMs started under another user or a different Tart home require an executor configured for that
store. The list includes running, stopped, suspended, and unknown-state entries. Older Tart builds
can return names without state; unknown is not evidence that a machine is stopped. Executor status
CPU, memory, VM limits, and `activeVirtualMachines` describe executor allocations, not all Tart VMs.

`GET /api/v1/vms/{name}` additionally reads optional configured CPU, memory (MiB), and OS with
`tart get --format json`, plus IP when available. These on-demand reads do not run during fleet
inventory polling. Unsupported configuration fields remain absent.

In `GET /api/v1/jobs`, the VM stays under its creator job ID. The optional `assignedJobId`
records the job that GitHub actually assigned. The `vmState` field reports provisioning,
boot, registration, activity and cleanup progress.

Jobs expose optional `github` display metadata, including names, repository, workflow, branch,
commit, timestamps, and GitHub job/run links. VM responses expose `createdForJob` separately from
`assignedJob`: GitHub may give a compatible runner another queued job. Only an exact registered
runner-name match confirms assignment; the job ID in a VM name identifies its creation trigger.
An assigned completed job remains visible as the last job until its VM is removed. External VMs
without a known registered runner binding have unknown GitHub attribution.

The router distributes positive observations through authenticated
`POST /api/v1/github/job-observations` using `reconciliation.executorApiToken`. This endpoint only
updates display metadata. It never dispatches or cancels jobs. `runnerJobs` in the GitHub queue
response carries observations independently of the queued-only `jobs` array. The router shares
one bounded scan every reconciliation interval (60 seconds by default); standalone executors
scan every 30 seconds while managed VMs exist. Executors behind a router do not run their own
organization-wide observation scans. Cached job/run enrichment uses the existing GitHub App's
Actions read permission; dashboards and iOS do not need GitHub credentials.

Metadata is held in memory, with no durable job history or log store. Failed/partial scans never
clear confirmed assignment or imply that a runner is idle. A short job whose notifications were
entirely missed can remain unknown after bounded unfinished-run discovery. Upgrade executors and
router before Universal Search, then update iOS; older payloads remain valid with missing metadata.

### tart-router endpoints

| Method | Path | Description |
|---|---|---|
| GET | `/api/v1/health` | Liveness and version |
| GET | `/api/v1/status` | Router queue and capacity |
| GET | `/api/v1/settings` | Effective settings |
| GET | `/api/v1/jobs` | List tracked jobs |
| GET | `/api/v1/jobs/{id}` | Job detail |
| POST | `/api/v1/jobs/{id}/cancel` | Cancel one job (and on its host) |
| POST | `/api/v1/jobs/cancel` | Cancel by labels across all hosts |
| POST | `/api/v1/jobs/dispatch` | Queue and place a job (body `{"id":123,"labels":["..."],"repository":"owner/repo","host":null,"force":false}`) |
| GET | `/api/v1/hosts` | List executors and their last-polled status |
| GET | `/api/v1/hosts/{hostname}` | Executor detail |
| POST | `/api/v1/hosts/refresh` | Force an immediate status re-poll |

Example:

```bash
curl -H "Authorization: Bearer <token>" http://127.0.0.1:3250/api/v1/jobs
curl -X POST -H "Authorization: Bearer <token>" http://127.0.0.1:3250/api/v1/jobs/42/cancel
```

## 👨‍🔧 How does it work?

For jobs that you want `tart-executor` to handle set the labels on a job as the label you have set in the config for example `tartelet` and then the image that you would like to use for example `ghcr.io/cirruslabs/macos-sequoia-xcode:latest` so in the action config you would have: `runs-on: [tartelet, "ghcr.io/cirruslabs/macos-sequoia-xcode:latest"]` when a new job runs `tart-executor` will get a callback and check if the labels in the job. If the labels contains the label set in config it handles creating a VM for that job. The lifecycle of a GitHub Actions runner managed by `tart-executor` is as follows:

1. `tart-executor` uses Tart to pull a virtual machine which will update the image if needed.
1. `tart-executor` clones the image to a temporary VM and applies its resource settings.
2. The virtual machine is booted.
3. The guest setup script uses a preinstalled runner, extracts a cached archive or downloads [GitHub's runner application](https://docs.github.com/en/actions/hosting-your-own-runners/adding-self-hosted-runners). It registers an ephemeral runner with the configured organization or repository.
4. The runner listens for a job and executes it.
5. After executing the job, the runner automatically removes itself from the GitHub organization.
6. The virtual machine is shutdown.
7. `tart-executor` uses Tart to delete the temporary virtual machine.

You can also set memory and CPU labels on jobs to override the number of CPUs or memory the VM will have that is created for that job. If you don't set these `tart-executor` will use the default set in the config or if no default is set the amount set on the VM image when it was created. For example:

`runs-on: [tartelet, "ghcr.io/cirruslabs/macos-sequoia-xcode:latest", "memory:24576", "cpu:6"]`

## 🏎 How is the performance?

From the time a job is started to a VM being booted and ready to start that job is around 25 seconds. The performace of the Tart VM depends on the CPUs and memory set for that VM.

## Signing and Homebrew releases

Merging a pull request into `main` starts two runs of the
[Release workflow](.github/workflows/release.yml).

1. **Tag merged PR** creates the next patch tag or reuses the tag already on
   the merged commit. Open the `dispatch` job log for the link to the second run.
2. **Release** runs on `main` so both deployment environments can stay restricted
   to that branch. It verifies the tag against the merge commit, signs and
   notarizes `tart-executor` and `tart-router`, publishes both ZIP files to
   GitHub Releases, then updates both Homebrew formulas.

### Retrying a release

Check the second run before retrying. If it stays queued with **zero jobs**,
Tart has no job to assign to a VM. If cancellation also fails, follow
[GitHub's guidance for stuck runs](https://docs.github.com/en/actions/how-tos/troubleshoot-workflows#canceling-workflows).
Avoid starting a second release while the first can still publish to the same tap.

To publish an existing tag, select **Actions → Release → Run workflow**, choose
`main`, enter a `vMAJOR.MINOR.PATCH` tag from that branch's history, and leave
`merge_sha` blank. Pushing a tag alone does not trigger a release.

### Signing credentials

The `match` environment uses `MATCH_APP_CLIENT_ID` for read-only access to
`bludesign/certificates`. Vault supplies the Match password, Apple credentials
and signing keychain. The `update-homebrew` job uses `HOMEBREW_APP_CLIENT_ID`
in the `homebrew` environment to update `bludesign/homebrew-tart`. Configure both
client IDs as repository variables with matching GitHub App federation policies.

For local signing, keep 1Password references for `CONNECT_API_KEY`,
`CONNECT_API_KEY_ID`, `CONNECT_API_ISSUER_ID`, `MATCH_GIT_URL` and
`MATCH_PASSWORD` in the ignored `.env`. Use the Fastlane Server item and an
SSH identity with access to `git@github.com:bludesign/certificates.git`.

```sh
op run --env-file=.env -- bundle exec fastlane certificates readonly:true
```

## 👩‍💻 How can I contribute?

Pull requests with bugfixes and new features are much appreciated. We are happy to review PRs and merge them once they are ready.

### Building with Swift

Use [Swift 6.4.4](https://www.swift.org/install/macos/) with Xcode 27.2. Swiftly reads the version from `.swift-version`. If you installed the Swift.org toolchain alongside Xcode, select it for the current shell before building.

```bash
toolchain="$HOME/Library/Developer/Toolchains/swift-$(cat .swift-version)-RELEASE.xctoolchain"
export TOOLCHAINS="$(plutil -extract CFBundleIdentifier raw "$toolchain/Info.plist")"
swift --version
swift build
```

All packages use Swift tools 6.4 and Swift 6 language mode. The release workflow uses Ruby 4.0.10 from `.tool-versions` and Bundler 4.1.2 from `Gemfile.lock`.

### Resolving SSH dependencies

Citadel 0.12.1 and the SSH package use [Wellz26's swift-nio-ssh 0.3.8](https://github.com/Wellz26/swift-nio-ssh/releases/tag/0.3.8) for the CVE-2026-43798 fix. The client calls `connect(on:settings:)` on the channel's event loop so handler installation runs on the correct thread and the connection waits for authentication.

Citadel sets a 10-second login deadline per connection. During VM startup the executor makes up to three attempts, waiting two seconds between attempts. Run `TART_EXECUTOR_INTEGRATION_TESTS=1 swift test --package-path Packages/SSH` to include the loopback test for Citadel's login deadline.

### Linting the Codebase with SwiftLint

We use [SwiftLint](https://github.com/realm/SwiftLint) to ensure uniformity in the code. Install SwiftLint using [Homebrew](https://brew.sh) by running the following command in your terminal.

```bash
brew install swiftlint
```

## 🙏 Acknowledgements

- Forked from [Tartelet](https://github.com/shapehq/tartelet) which has a GUI instead of running from CLI.
- [Tart](https://github.com/cirruslabs/tart) does all the heavy-lifting of creating, cloning, and running virtual machines.
- Tartelet is heavily inspired by [Cilicon](https://github.com/traderepublic/Cilicon).
