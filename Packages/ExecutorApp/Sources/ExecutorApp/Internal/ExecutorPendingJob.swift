import Foundation
import TartCommon

final class ExecutorPendingJob: Identifiable {
    let workflowJob: WorkflowJob
    let plan: ExecutorJobPlan
    let netBridgedAdapter: String?
    let isHeadless: Bool

    var imageName: String { plan.imageName }
    var isInsecure: Bool { plan.isInsecure }
    var cpu: Int? { plan.cpu }
    var memory: Int? { plan.memory }

    // A handoff transfers this exact allocation. A failed VM cannot leave a boolean set forever.
    var reservation: UUID?
    var needsStatusCheck = false
    var didStart: Bool { reservation != nil }
    let queuedAt = Date()

    var id: Int {
        workflowJob.id
    }

    var action: WorkflowAction {
        workflowJob.action
    }

    init(
        workflowJob: WorkflowJob,
        plan: ExecutorJobPlan,
        netBridgedAdapter: String?,
        isHeadless: Bool
    ) {
        self.workflowJob = workflowJob
        self.plan = plan
        self.netBridgedAdapter = netBridgedAdapter
        self.isHeadless = isHeadless
    }
}
