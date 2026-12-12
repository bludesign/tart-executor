import FlyingFox
import Foundation
import TartCommon

final class RouterPendingJob: Identifiable {
    let id: Int
    var workflowJob: WorkflowJob
    var repository: String?
    let headers: [HTTPHeader: String]
    let bodyData: Data
    /// When set, only this executor is eligible. Set by a manual dispatch that names a host;
    /// webhooks never set it. Pinning through `hostCanRun` reuses the normal placement loop
    /// rather than adding a second, unauthenticated path to an executor.
    let pinnedHostname: String?
    let receivedAt = Date()
    private(set) var sentAt: Date?
    /// A transport failure can happen after admission. Block further sends until inventory
    /// confirms whether this host created the runner.
    var uncertainHost: TartHost?
    var missingSince: Date?
    var delivery: Task<Bool, Never>?
    var cancellationRequested = false
    var lastFailedHost: String?
    /// Only raw workflow events and exact GitHub job lookups may set this binding.
    var confirmedRunnerName: String?
    /// This creator's VM is busy with another job. Don't mistake it for a new placement.
    var displacedRunner: (host: String, name: String)?
    var sentToHost: TartHost? {
        didSet {
            uncertainHost = nil
            missingSince = nil
            sentAt = sentToHost != nil ? Date() : nil
        }
    }

    init(workflowJob: WorkflowJob, headers: [HTTPHeader: String], bodyData: Data, pinnedHostname: String?, repository: String? = nil) {
        self.id = workflowJob.id
        self.workflowJob = workflowJob
        self.repository = repository
        self.headers = headers
        self.bodyData = bodyData
        self.pinnedHostname = pinnedHostname
    }

    func resourceRequirements(for status: TartHostStatus) -> ResourceRequirements {
        ResourceRequirements(
            cpu: workflowJob.cpu ?? status.defaultCpu,
            memory: workflowJob.memory ?? status.defaultMemory
        )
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
