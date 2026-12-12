import Foundation

enum ExecutorConstants {
    /// Prefix for the names of the temporary virtual machines this executor creates. Used on
    /// startup to find and remove machines left behind by a previous run that crashed.
    static let virtualMachineNamePrefix = "tart-executor-"
    /// Allow an ephemeral runner to shut itself down or an unassigned VM to pick up work
    /// before the executor rechecks this specific VM generation.
    static let idleMachineCancellationDelay: TimeInterval = 30
}
