import Foundation
import ShellDomain
import VirtualMachineDomain

public final class Tart: Sendable {
    let homeDirectory: URL
    private let shell: Shell
    private let executablePath: String?

    public convenience init(homeProvider: TartHomeProvider, shell: Shell) {
        self.init(homeDirectory: Self.resolveHomeDirectory(
            configured: homeProvider.homeFolderUrl,
            environment: ProcessInfo.processInfo.environment
        ), shell: shell)
    }

    init(homeDirectory: URL, shell: Shell, executablePath: String? = nil) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.shell = shell
        self.executablePath = executablePath
    }

    static func resolveHomeDirectory(configured: URL?, environment: [String: String]) -> URL {
        if let configured { return configured }
        if let path = environment["TART_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart", isDirectory: true)
    }

    public func pull(sourceName: String, isInsecure: Bool) async throws {
        var arguments: [String] = ["pull", sourceName]
        if isInsecure {
            arguments.append("--insecure")
        }
        try await executeCommand(withArguments: arguments)
    }

    public func setCpu(name: String, cpu: Int) async throws {
        let arguments: [String] = ["set", name, "--cpu=\(cpu)"]
        try await executeCommand(withArguments: arguments)
    }

    public func setMemory(name: String, memory: Int) async throws {
        let arguments: [String] = ["set", name, "--memory=\(memory)"]
        try await executeCommand(withArguments: arguments)
    }

    public func clone(sourceName: String, newName: String, isInsecure: Bool) async throws {
        var arguments: [String] = ["clone", sourceName, newName]
        if isInsecure {
            arguments.append("--insecure")
        }
        try await executeCommand(withArguments: arguments)
    }

    public func run(name: String, netBridgedAdapter: String?, isHeadless: Bool) async throws {
        var arguments: [String] = ["run", name]
        if let netBridgedAdapter {
            arguments.append("--net-bridged=\(netBridgedAdapter)")
        }
        if isHeadless {
            arguments.append("--no-graphics")
        }
        try await executeCommand(withArguments: arguments)
    }

    public func delete(name: String) async throws {
        _ = try? await executeCommand(withArguments: ["stop", name])
        try await executeCommand(withArguments: ["delete", name])
    }

    public func list() async throws -> [String] {
        let result = try await executeCommand(withArguments: ["list", "-q", "--source", "local"])
        return result.split(separator: "\n").map(String.init)
    }

    /// Lists local VMs/images with state/size/source via `tart list --format json`. Falls back to
    /// the names-only listing when this Tart build doesn't support JSON output or returns something
    /// we can't decode, so the caller always gets at least the machine names.
    public func listDetailed() async throws -> [VirtualMachineListItem] {
        let json: String
        do {
            json = try await executeCommand(withArguments: ["list", "--format", "json", "--source", "local"])
        } catch {
            return try await list().map { VirtualMachineListItem(name: $0) }
        }
        guard let data = json.data(using: .utf8), !data.isEmpty,
              let rows = try? JSONDecoder().decode([TartListRow].self, from: data) else {
            return try await list().map { VirtualMachineListItem(name: $0) }
        }
        return rows.map(\.asListItem)
    }

    public func getDetails(name: String) async throws -> VirtualMachineListItem {
        let json = try await executeCommand(withArguments: ["get", name, "--format", "json"])
        return try Self.decodeDetails(json, name: name)
    }

    static func decodeDetails(_ json: String, name: String) throws -> VirtualMachineListItem {
        let row = try JSONDecoder().decode(TartDetailRow.self, from: Data(json.utf8))
        return VirtualMachineListItem(
            name: name, source: "local", state: row.state, running: row.running,
            sizeGB: row.size, diskGB: row.disk, cpu: row.cpu, memory: row.memory, os: row.os
        )
    }

    /// Capacity of the same store used for the lease and every Tart subprocess.
    public func hostDiskUsage() -> TartDiskUsage? {
        guard let values = try? homeDirectory.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ]), let total = values.volumeTotalCapacity else {
            return nil
        }
        let free = values.volumeAvailableCapacityForImportantUsage ?? 0
        return TartDiskUsage(totalBytes: Int64(total), freeBytes: free)
    }

    public func getIPAddress(ofVirtualMachineNamed name: String, shouldUseArpResolver: Bool) async throws -> String {
        let arguments: [String]
        if shouldUseArpResolver {
            arguments = ["ip", "--resolver=arp", name]
        } else {
            arguments = ["ip", name]
        }
        let result = try await executeCommand(withArguments: arguments)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct TartDetailRow: Decodable {
    let cpu: Int?
    let memory: Int?
    let os: String?
    let state: String?
    let running: Bool?
    let size: Double?
    let disk: Double?

    enum CodingKeys: String, CodingKey {
        case cpu = "CPU", memory = "Memory", os = "OS", state = "State"
        case running = "Running", size = "Size", disk = "Disk"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cpu = try values.decodeIfPresent(Int.self, forKey: .cpu)
        memory = try values.decodeIfPresent(Int.self, forKey: .memory)
        os = try values.decodeIfPresent(String.self, forKey: .os)
        state = try values.decodeIfPresent(String.self, forKey: .state)
        running = try values.decodeIfPresent(Bool.self, forKey: .running)
        func number(_ key: CodingKeys) -> Double? {
            if let value = try? values.decode(Double.self, forKey: key) { return value }
            return (try? values.decode(String.self, forKey: key)).flatMap(Double.init)
        }
        size = number(.size)
        disk = number(.disk)
    }
}

/// One row of `tart list --format json`. Keys are Tart's capitalised column names; numbers are
/// decoded leniently as `Double` since Tart reports whole-gigabyte integers.
private struct TartListRow: Decodable {
    let name: String
    let source: String?
    let state: String?
    let running: Bool?
    let size: Double?
    let disk: Double?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case source = "Source"
        case state = "State"
        case running = "Running"
        case size = "Size"
        case disk = "Disk"
    }

    var asListItem: VirtualMachineListItem {
        let isRunning: Bool?
        if let running {
            isRunning = running
        } else if let state {
            isRunning = state.lowercased() == "running"
        } else {
            isRunning = nil
        }
        return VirtualMachineListItem(
            name: name,
            source: source,
            state: state,
            running: isRunning,
            sizeGB: size,
            diskGB: disk
        )
    }
}

private extension Tart {
    @discardableResult
    private func executeCommand(withArguments arguments: [String]) async throws -> String {
        let filePath = try executablePath ?? TartLocator(shell: shell).locate()
        return try await shell.runExecutable(
            atPath: filePath,
            withArguments: arguments,
            environment: ["TART_HOME": homeDirectory.path]
        )
    }
}
