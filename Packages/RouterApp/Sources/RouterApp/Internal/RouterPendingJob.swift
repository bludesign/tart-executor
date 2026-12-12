import FlyingFox
import Foundation
import TartCommon

extension ExecutorJobDTO {
    /// The executor can still own the creator's queued or running job after GitHub
    /// assigns its VM to a different job. An active-only entry tracks just the VM.
    var tracksCreator: Bool { state == .pending || state == .inProgress }
}

final class RouterPendingJob: Identifiable {
    /// An unassigned VM offered to the job whose runner GitHub took. It remains
    /// listed under its creator's ID on the executor.
    struct BorrowedRunner {
        let host: TartHost
        let name: String
        let creatorID: Int

        func matches(_ vm: ExecutorJobDTO, on host: TartHost) -> Bool {
            self.host === host && vm.id == creatorID && vm.vmName == name
        }
    }

    let id: Int
    var workflowJob: WorkflowJob
    var repository: String?
    let headers: [HTTPHeader: String]
    let bodyData: Data
    /// When set, only this executor is eligible. Set by a manual dispatch that names a host;
    /// webhooks never set it. Pinning through `hostCanRun` reuses the normal placement loop
    /// rather than adding a second, unauthenticated path to an executor.
    let pinnedHostname: String?
    /// A replacement request for the same job must pass its own inventory check.
    /// Only set by a management dispatch, never copied from webhook input.
    let forceRequestID: UUID?
    var force: Bool { forceRequestID != nil }
    let receivedAt = Date()
    private(set) var sentAt: Date?
    /// A transport failure can happen after admission. Block further sends until inventory
    /// confirms whether this host created the runner.
    var uncertainHost: TartHost?
    var missingSince: Date? {
        didSet { verifiedQueued = nil }
    }
    var lastPlacementCheck = Date.distantPast
    var verifiedQueued: (repository: String, at: Date)?
    var delivery: Task<Bool, Never>?
    var cancellationRequested = false
    /// Exact assignment targeted by a cancellation whose reply may have been lost.
    var cancellationRunnerName: String?
    var lastFailedHost: String?
    /// Only raw workflow events and exact GitHub job lookups may set this binding.
    var confirmedRunnerName: String?
    /// This creator's VM is busy with another job. Don't mistake it for a new placement.
    var displacedRunner: (host: String, name: String)?
    var borrowedRunner: BorrowedRunner?
    var sentToHost: TartHost? {
        didSet {
            uncertainHost = nil
            missingSince = nil
            sentAt = sentToHost != nil ? Date() : nil
        }
    }

    init(workflowJob: WorkflowJob, headers: [HTTPHeader: String], bodyData: Data, pinnedHostname: String?, repository: String? = nil, force: Bool = false) {
        self.id = workflowJob.id
        self.workflowJob = workflowJob
        self.repository = repository
        self.headers = headers
        self.bodyData = bodyData
        self.pinnedHostname = pinnedHostname
        forceRequestID = force ? UUID() : nil
    }

    func resourceRequirements(for status: TartHostStatus) -> ResourceRequirements {
        ResourceRequirements(
            cpu: workflowJob.cpu ?? status.defaultCpu,
            memory: workflowJob.memory ?? status.defaultMemory
        )
    }

    func reserved(_ vm: ExecutorJobDTO, on host: TartHost) -> Bool {
        if let borrowedRunner { return borrowedRunner.matches(vm, on: host) }
        if let displacedRunner, displacedRunner.host == host.hostname, displacedRunner.name == vm.vmName { return false }
        return vm.id == id
    }

    func hostCanRun(_ host: TartHost, requirements: ResourceRequirements) -> Bool {
        if !workflowJob.hasValidResourceLabels || displacedRunner?.host == host.hostname {
            return false
        } else if let pinnedHostname, host.hostname != pinnedHostname {
            return false
        } else if let jobMemory = requirements.memory, let hostMemory = host.memoryLimit, jobMemory > hostMemory {
            return false
        } else if let jobCpu = requirements.cpu, let hostCpu = host.cpuLimit, jobCpu > hostCpu {
            return false
        } else {
            return true
        }
    }
}
