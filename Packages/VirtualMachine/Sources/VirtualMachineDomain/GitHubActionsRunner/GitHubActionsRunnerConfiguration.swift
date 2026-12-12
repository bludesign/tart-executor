import GitHubDomain

public protocol GitHubActionsRunnerConfiguration: Sendable {
    var runnerDisableUpdates: Bool { get }
    var runnerScope: GitHubRunnerScope { get }
    var runnerLabels: String { get }
    var runnerGroup: String { get }
}
