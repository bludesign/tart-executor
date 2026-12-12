import Foundation

public struct JobStatus: Sendable {
    public let inProgressJobs: Int
    public let pendingJobs: Int
    public let startedPendingJobs: Int
    public let virtualMachines: Int
    public let cpuUsed: Int
    public let memoryUsed: Int
    public let paused: Bool
    public let startupComplete: Bool
    public let cleanupFailedVMs: [String]
    public let readyForMaintenance: Bool

    public init(inProgressJobs: Int, pendingJobs: Int, startedPendingJobs: Int, virtualMachines: Int, cpuUsed: Int, memoryUsed: Int, paused: Bool = false,
                startupComplete: Bool = true, cleanupFailedVMs: [String] = [], readyForMaintenance: Bool = false) {
        self.inProgressJobs = inProgressJobs
        self.pendingJobs = pendingJobs
        self.startedPendingJobs = startedPendingJobs
        self.virtualMachines = virtualMachines
        self.cpuUsed = cpuUsed
        self.memoryUsed = memoryUsed
        self.paused = paused
        self.startupComplete = startupComplete
        self.cleanupFailedVMs = cleanupFailedVMs
        self.readyForMaintenance = readyForMaintenance
    }
}
