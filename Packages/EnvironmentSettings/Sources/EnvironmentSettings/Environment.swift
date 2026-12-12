import Foundation
import GitHubDomain
import VirtualMachineData
import VirtualMachineDomain
import Yams

public final class Environment: TartHomeProvider,
                         GitHubActionsRunnerConfiguration,
                         VirtualMachineSSHCredentialsStore,
                         GitHubCredentialsStore {
    public let hostname: String
    public let cpuLimit: Int
    public let totalMemory: Int
    public let organizationName: String?
    public let repositoryName: String?
    public let ownerName: String?
    public let appId: String?
    public let privateKey: Data?
    public let username: String?
    public let password: String?
    public let runnerDisableUpdates: Bool
    public let runnerScope: GitHubRunnerScope
    public let runnerLabels: String
    public let runnerGroup: String
    public let homeFolderUrl: URL?
    public let numberOfMachines: Int
    public let provisioningTimeoutSeconds: Int
    public let startupTimeoutSeconds: Int
    public let idleTimeoutSeconds: Int
    public let netBridgedAdapter: String?
    public let isHeadless: Bool
    public let isInsecure: Bool
    public let insecureDomains: [String]
    public let webhookPort: Int
    public let routerUrl: String?
    public let localUrl: String?
    public let defaultCpu: Int?
    public let defaultMemory: Int?
    public let loggingEndpoint: String?
    public let apiToken: String?
    public let gitHubScan: GitHubScanConfiguration

    public init() throws {
        let configUrl = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("tart-executor.yaml")
        let contents = try Data(contentsOf: configUrl)
        let environmentYaml = try YAMLDecoder().decode(EnvironmentYaml.self, from: contents)

        hostname = environmentYaml.hostname
        cpuLimit = environmentYaml.cpuLimit
        totalMemory = environmentYaml.totalMemory
        organizationName = environmentYaml.github.organizationName
        repositoryName = environmentYaml.github.repositoryName
        ownerName = environmentYaml.github.ownerName
        appId = environmentYaml.github.appId
        privateKey = try Data(contentsOf: URL(fileURLWithPath: environmentYaml.github.privateKey))
        username = environmentYaml.tart.ssh?.username
        password = environmentYaml.tart.ssh?.password
        runnerDisableUpdates = environmentYaml.runner.disableUpdates ?? false
        runnerScope = environmentYaml.github.runnerScope
        runnerLabels = environmentYaml.runner.labels
        runnerGroup = environmentYaml.runner.group ?? ""
        homeFolderUrl = environmentYaml.tart.homeFolder.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        numberOfMachines = environmentYaml.tart.numberOfVirtualMachines ?? 1
        provisioningTimeoutSeconds = environmentYaml.tart.provisioningTimeoutSeconds ?? 1_800
        startupTimeoutSeconds = environmentYaml.tart.startupTimeoutSeconds ?? 300
        idleTimeoutSeconds = environmentYaml.tart.idleTimeoutSeconds ?? 600
        guard [provisioningTimeoutSeconds, startupTimeoutSeconds, idleTimeoutSeconds, numberOfMachines,
               environmentYaml.tart.defaultCpu ?? 1, environmentYaml.tart.defaultMemory ?? 1].allSatisfy({ $0 > 0 }),
              cpuLimit >= 0, totalMemory >= 0 else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [], debugDescription: "Invalid executor capacity, VM configuration or timeout"
            ))
        }
        netBridgedAdapter = environmentYaml.tart.netBridgedAdapter
        isHeadless = environmentYaml.tart.isHeadless ?? false
        isInsecure = environmentYaml.tart.isInsecure ?? false
        insecureDomains = environmentYaml.tart.insecureDomains ?? []
        webhookPort = environmentYaml.webhook.port
        routerUrl = environmentYaml.webhook.routerUrl
        localUrl = environmentYaml.webhook.localUrl
        defaultCpu = environmentYaml.tart.defaultCpu
        defaultMemory = environmentYaml.tart.defaultMemory
        loggingEndpoint = environmentYaml.loggingEndpoint
        apiToken = environmentYaml.apiToken
        gitHubScan = environmentYaml.github.scan?.configuration ?? .default
    }
}
