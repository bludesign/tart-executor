import Foundation
import GitHubDomain
import LoggingDomain
import ShellData
import SSHDomain
import VirtualMachineData
@testable import VirtualMachineDomain
import XCTest

final class RunnerLifecycleTests: XCTestCase {
    func testPostBootFailureClosesConnection() async throws {
        let connection = RunnerConnection(mode: .setupFailure)
        let machine = makeMachine(connection)
        do {
            try await machine.start(netBridgedAdapter: nil, isHeadless: true)
            XCTFail("Expected setup failure")
        } catch RunnerTestError.failed {}
        let closes = await connection.closes
        XCTAssertEqual(closes, 1)
    }

    func testDeadlineCoversIPDiscoveryAndRegistrationAndClosesSSH() async throws {
        for noIP in [true, false] {
            let connection = RunnerConnection(mode: .registrationStalled)
            let machine = makeMachine(connection, noIP: noIP)
            do {
                try await machine.start(netBridgedAdapter: nil, isHeadless: true)
                XCTFail("Expected a boot deadline")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Timed out"))
            }
            let closes = await connection.closes
            XCTAssertEqual(closes, noIP ? 0 : 1)
        }
    }

    func testReadinessRequiresMatchingPositiveMarker() async throws {
        let connection = RunnerConnection(mode: .wrongOwner)
        let machine = makeMachine(connection)
        let events = RunnerEvents()
        do {
            try await machine.start(netBridgedAdapter: nil, isHeadless: true) { event in await events.record(event) }
            XCTFail("Mismatched registration")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("registration"))
        }
        let recorded = await events.values
        let idle = await machine.confirmIdle()
        XCTAssertEqual(recorded, [.registering])
        XCTAssertFalse(idle)
    }

    func testRunningJobAndLostMonitorSurviveStartupDeadline() async throws {
        for mode in [RunnerConnection.Mode.busy, .disconnected] {
            let connection = RunnerConnection(mode: mode)
            let machine = makeMachine(connection)
            let events = RunnerEvents()
            let start = Task {
                try await machine.start(netBridgedAdapter: nil, isHeadless: true) { event in await events.record(event) }
            }
            try await Task.sleep(for: .milliseconds(200))
            let recorded = await events.values
            XCTAssertEqual(recorded, [.registering, .ready, mode == .busy ? .busy : .activityUnknown])
            let closes = await connection.closes
            XCTAssertEqual(closes, 1)
            start.cancel()
            do {
                try await start.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
    }

    func testFreshIdleProbeRequiresMatchingOwnerAndNoBusyMarker() async throws {
        let connection = RunnerConnection(mode: .waiting)
        let underlying = RunnerTestVM()
        let machine = makeMachine(connection, machine: underlying)
        let events = RunnerEvents()
        let start = Task {
            try await machine.start(netBridgedAdapter: "en0", isHeadless: true) { event in await events.record(event) }
        }
        defer { start.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        for owner in ["other", "", "vm"] {
            await connection.setOwner(owner)
            let idle = await machine.confirmIdle()
            XCTAssertEqual(idle, owner == "vm")
        }
        start.cancel()
        _ = try? await start.value
        let queries = await underlying.addressQueries
        let closes = await connection.closes
        let setups = await connection.setups
        XCTAssertEqual(queries, [true, true, true, true])
        XCTAssertEqual(closes, 4)
        XCTAssertEqual(setups, 1)
    }

    func testCachedArchiveExtractsAndRunsCustomHooksWithLiteralArguments() async throws {
        try await exerciseRunnerSetup(preinstalled: false)
    }

    func testPreinstalledRunnerKeepsItsImageHookAndOtherEnvironmentSettings() async throws {
        try await exerciseRunnerSetup(preinstalled: true)
    }

    private func exerciseRunnerSetup(preinstalled: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = directory.appendingPathComponent(".tartelet")
        let runner = directory.appendingPathComponent("actions-runner")
        let fixtures = preinstalled ? runner : directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
        func script(_ body: String, _ url: URL) throws {
            try ("#!/bin/zsh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try script(#"printf '%s\n' "$@" > "$HOME/args""#, fixtures.appendingPathComponent("config.sh"))
        try script(#""$ACTIONS_RUNNER_HOOK_JOB_STARTED""#, fixtures.appendingPathComponent("run.sh"))
        let imageHook = directory.appendingPathComponent("image hook=$example.sh")
        try script(#"test -f "$HOME/.tartelet/busy" && touch "$HOME/ran-image-hook""#, imageHook)
        try """
        OTHER=retained
        ACTIONS_RUNNER_HOOK_JOB_STARTED=\(imageHook.path)
        """.write(to: fixtures.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try Data().write(to: state.appendingPathComponent("activate"))
        let shell = ProcessShell()
        if !preinstalled {
            try script(#"touch "$HOME/ran-hook""#, state.appendingPathComponent("pre-run.sh"))
            _ = try await shell.runExecutable(atPath: "/usr/bin/tar", withArguments: [
                "czf", directory.appendingPathComponent("actions-runner.tar.gz").path, "-C", fixtures.path, "."
            ])
        }
        let handler = makeHandler()
        let labels = "title's label $HOME"
        let url = try XCTUnwrap(URL(string: "https://example.invalid"))
        let setup = handler.setupScript(name: "vm", labels: labels, url: url, downloadURL: url, token: "test")
        let simulated = setup
            .replacingOccurrences(of: "sudo -n shutdown -h now", with: ":")
            .replacingOccurrences(of: "curl -fsSI", with: "true -fsSI")
            .replacingOccurrences(of: "curl -fsSL", with: "false -fsSL")
        _ = try await shell.runExecutable(
            atPath: "/bin/zsh", withArguments: ["-f", "-c", simulated],
            environment: ["HOME": directory.path, "PATH": "/usr/bin:/bin"]
        )
        let args = try String(contentsOf: directory.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.components(separatedBy: "\n").contains(labels))
        let environment = try String(contentsOf: runner.appendingPathComponent(".env"), encoding: .utf8)
        XCTAssertTrue(environment.contains("OTHER=retained"))
        XCTAssertEqual(environment.split(separator: "\n").filter { $0.hasPrefix("ACTIONS_RUNNER_HOOK_JOB_STARTED=") }.count, 1)
        XCTAssertEqual(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran-hook").path), !preinstalled)
        XCTAssertEqual(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran-image-hook").path), preinstalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.appendingPathComponent("busy").path))
        XCTAssertEqual(try String(contentsOf: state.appendingPathComponent("registered"), encoding: .utf8), "vm")
    }

    func testIdleRetirementQuiescesListenerAndResumesItOnFailureOrAbandonment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = directory.appendingPathComponent(".tartelet")
        let bin = directory.appendingPathComponent("actions-runner/bin")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("vm".utf8).write(to: state.appendingPathComponent("registered"))
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/bin/sleep")
        listener.arguments = ["20"]
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("Runner.Listener"), withDestinationURL: try XCTUnwrap(listener.executableURL)
        )
        try listener.run()
        let pid = listener.processIdentifier
        defer {
            kill(pid, SIGCONT)
            listener.terminate()
        }
        // Limit discovery to the test child. Deliver a worker or a lookup error
        // only after the actual SIGSTOP, between the two activity checks.
        let probe = directory.appendingPathComponent("pgrep")
        try #"""
        #!/bin/sh
        case "$*" in
          *Listener*) echo "$TEST_PID"; exit 0 ;;
          *Worker*)
            case "$(ps -p "$TEST_PID" -o stat=)" in
              T*) touch "$HOME/rechecked"; exit "$TEST_WORKER_STATUS" ;;
            esac ;;
        esac
        exit 1
        """#.write(to: probe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        let shell = ProcessShell()
        func stopped() async throws -> Bool {
            try await shell.runExecutable(atPath: "/bin/ps", withArguments: ["-p", String(pid), "-o", "stat="]).hasPrefix("T")
        }
        func check(_ name: String, workerStatus: Int) async throws -> String {
            let command = makeHandler().idleCheckScript(name: name).replacingOccurrences(of: "sleep 30", with: "sleep 1")
            return try await shell.runExecutable(
                atPath: "/bin/zsh", withArguments: ["-f", "-c", command],
                environment: ["HOME": directory.path, "PATH": "\(directory.path):/usr/bin:/bin",
                              "TEST_PID": String(pid), "TEST_WORKER_STATUS": String(workerStatus)]
            )
        }

        let wrongOwner = try await check("other", workerStatus: 1)
        XCTAssertEqual(wrongOwner, "")
        let rechecked = directory.appendingPathComponent("rechecked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rechecked.path))
        for status in [0, 2] {
            let result = try await check("vm", workerStatus: status)
            XCTAssertEqual(result, "")
            XCTAssertTrue(FileManager.default.fileExists(atPath: rechecked.path))
            try FileManager.default.removeItem(at: rechecked)
            let suspended = try await stopped()
            XCTAssertFalse(suspended)
        }
        let idle = try await check("vm", workerStatus: 1)
        XCTAssertEqual(idle, "vm")
        let suspended = try await stopped()
        XCTAssertTrue(suspended)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await stopped() {
            guard ContinuousClock.now < deadline else { return XCTFail("Listener stayed suspended after the guest deadline") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func makeHandler() -> GitHubActionsRunnerSSHConnectionHandler {
        let environment = RunnerConfig()
        return GitHubActionsRunnerSSHConnectionHandler(
            logger: environment, client: environment, credentialsStore: environment, configuration: environment
        )
    }

    private func makeMachine(
        _ connection: RunnerConnection, noIP: Bool = false, machine: RunnerTestVM? = nil
    ) -> SSHConnectingVirtualMachine<RunnerClient> {
        let environment = RunnerConfig()
        let ssh = VirtualMachineSSHClient(
            logger: environment, client: RunnerClient(connection: connection),
            ipAddressReader: RetryingVirtualMachineIPAddressReader(), credentialsStore: environment,
            connectionHandler: CompositeVirtualMachineSSHConnectionHandler([
                PostBootScriptSSHConnectionHandler(), makeHandler()
            ]),
            startupTimeout: .milliseconds(80)
        )
        return SSHConnectingVirtualMachine(
            logger: environment, virtualMachine: machine ?? RunnerTestVM(noIP: noIP), sshClient: ssh
        )
    }
}

private enum RunnerTestError: Error { case failed }

private actor RunnerEvents {
    var values: [VirtualMachineProgress] = []
    func record(_ value: VirtualMachineProgress) { values.append(value) }
}

private actor RunnerTestVM: VirtualMachine {
    let name = "vm"
    let canStart = true
    let runnerLabels: String? = nil
    var addressQueries = [Bool]()
    let noIP: Bool
    init(noIP: Bool = false) { self.noIP = noIP }
    func start(netBridgedAdapter _: String?, isHeadless _: Bool) async throws {
        try await Task.sleep(for: .seconds(3))
    }
    func getIPAddress(shouldUseArpResolver: Bool) async throws -> String {
        addressQueries.append(shouldUseArpResolver)
        if noIP { throw RunnerTestError.failed }
        return "127.0.0.1"
    }
    func setCpu(_: Int) async throws {}
    func setMemory(_: Int) async throws {}
    func clone(named _: String, isInsecure _: Bool) async throws -> VirtualMachine { self }
    func delete() async throws {}
}

private struct RunnerClient: SSHClient {
    let connection: RunnerConnection
    func connect(host _: String, username _: String, password _: String) async throws -> RunnerConnection { connection }
}

private actor RunnerConnection: SSHConnection {
    enum Mode { case setupFailure, registrationStalled, wrongOwner, busy, disconnected, waiting }
    let mode: Mode
    var closes = 0
    var setups = 0
    var owner = ""
    init(mode: Mode) { self.mode = mode }
    func setOwner(_ value: String) { owner = value }
    func close() async throws {
        // A cancelled startup or idle probe must still give teardown a fresh task.
        try Task.checkCancellation()
        closes += 1
    }
    func executeCommand(_ command: String) async throws {
        if mode == .setupFailure { throw RunnerTestError.failed }
        if command.contains("open -a Terminal") { setups += 1 }
    }
    func readCommandOutput(_ command: String) async throws -> String {
        if command.contains("pgrep") { return owner }
        if command.contains("printf busy") {
            if mode == .waiting { try await Task.sleep(for: .seconds(3)) }
            return mode == .busy ? "busy" : ""
        }
        if mode == .registrationStalled { try await Task.sleep(for: .seconds(3)) }
        return mode == .wrongOwner ? "other" : "vm"
    }
}

private final class RunnerConfig: VirtualMachineSSHCredentialsStore, GitHubCredentialsStore,
                                  GitHubActionsRunnerConfiguration, GitHubClient, Logger {
    let username: String? = "test"
    let password: String? = "test"
    let organizationName: String? = "org"
    let ownerName: String? = nil
    let repositoryName: String? = nil
    let appId: String? = nil
    let privateKey: Data? = nil
    let runnerDisableUpdates = false
    let runnerScope = GitHubRunnerScope.organization
    let runnerLabels = "runner"
    let runnerGroup = ""
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
    func getAppAccessToken(runnerScope _: GitHubRunnerScope) async throws -> GitHubAppAccessToken { .init("test") }
    func getRunnerRegistrationToken(
        with _: GitHubAppAccessToken, runnerScope _: GitHubRunnerScope
    ) async throws -> GitHubRunnerRegistrationToken { .init("test") }
    func getRunnerDownloadURL(with _: GitHubAppAccessToken, runnerScope _: GitHubRunnerScope) async throws -> URL {
        try XCTUnwrap(URL(string: "https://example.invalid"))
    }
}
