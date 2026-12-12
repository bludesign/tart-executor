import Darwin
import Foundation
import ShellData
import ShellDomain
@testable import VirtualMachineData
import VirtualMachineDomain
import XCTest

final class TartStoreTests: XCTestCase {
    private let prefix = "tart-executor-"
    private let vmName = "tart-executor-42-\(UUID().uuidString)"

    func testExclusiveLeaseUsesTheActualStoreAndReleasesOnDeinit() throws {
        let home = try emptyStore()
        let alias = try emptyStore().appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
        var first: VirtualMachineProvider? = makeProvider(home)
        let second = makeProvider(alias)
        try first?.acquireStoreOwnership()
        try first?.acquireStoreOwnership()
        XCTAssertThrowsError(try second.acquireStoreOwnership()) { error in
            XCTAssertEqual((error as NSError).code, Int(EWOULDBLOCK))
        }
        try makeProvider(emptyStore()).acquireStoreOwnership()
        first = nil
        try second.acquireStoreOwnership()
    }

    func testConcurrentAcquisitionsShareOneStoreDescriptor() async throws {
        let home = try emptyStore()
        let lock = TartStoreLock(home: home)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<32 {
                group.addTask { try lock.acquire() }
            }
            try await group.waitForAll()
        }
        try withExtendedLifetime(lock) {
            let descriptors = try lockDescriptors(in: home)
            XCTAssertEqual(descriptors.count, 1)
        }
    }

    func testRepeatedProviderLifecyclesReleaseLockDescriptorsAndClones() async throws {
        let home = try emptyStore()
        let shell = StoreShell()
        for _ in 0..<100 {
            let provider = makeProvider(home, shell)
            let machine = try await Self.create(provider, named: vmName)
            try await machine.delete()
            let remaining = try await provider.listVirtualMachines()
            XCTAssertTrue(remaining.isEmpty)
        }

        let leaked = try lockDescriptors(in: home)
        XCTAssertTrue(leaked.isEmpty, "Leaked store lock descriptors \(leaked)")
        let deletions = await shell.deletions
        XCTAssertEqual(deletions.count, 100)
    }

    func testOnlyFullyFormedManagedNamesAreDeleted() async throws {
        let uuid = UUID().uuidString
        let manual = [
            "work", "\(prefix)custom-base", "\(prefix)42", "\(prefix)42-partial",
            "\(prefix)0-\(uuid)", "\(prefix)0042-\(uuid)", "\(prefix)-1-\(uuid)",
            "\(prefix)abc-\(uuid)", "\(vmName)-backup", "other-42-\(uuid)"
        ]
        let shell = StoreShell(names: manual + [vmName])
        let provider = try makeProvider(emptyStore(), shell)
        let removed = try await provider.removeVirtualMachines(namePrefix: prefix)
        XCTAssertEqual(removed, [vmName])
        XCTAssertEqual(VirtualMachineIdentity.jobID(name: vmName, prefix: prefix), 42)
        let names = try await provider.listVirtualMachines()
        XCTAssertEqual(names, manual)
        let deletions = await shell.deletions
        XCTAssertEqual(deletions, [vmName])
    }

    func testStoreResolutionAndBridgedIP() async throws {
        let home = try emptyStore()
        let configured = try emptyStore()
        let environment = ["TART_HOME": home.path, "OTHER": "private"]
        XCTAssertEqual(Tart.resolveHomeDirectory(configured: configured, environment: environment), configured)
        XCTAssertEqual(Tart.resolveHomeDirectory(configured: nil, environment: environment).path, home.path)
        XCTAssertEqual(
            Tart.resolveHomeDirectory(configured: nil, environment: [:]).path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart").path
        )
        let shell = StoreShell()
        let provider = makeProvider(home, shell)
        let ip = try await provider.ipAddress(ofVirtualMachineNamed: vmName, shouldUseArpResolver: true)
        let arp = await shell.calls.last
        XCTAssertEqual(ip, "192.0.2.4")
        XCTAssertEqual(arp, ["ip", "--resolver=arp", vmName])
        _ = try await provider.ipAddress(ofVirtualMachineNamed: vmName)
        let dhcp = await shell.calls.last
        XCTAssertEqual(dhcp, ["ip", vmName])
        let childEnvironment = await shell.environment
        XCTAssertEqual(childEnvironment, ["TART_HOME": home.standardizedFileURL.path])
    }

    func testPostMoveCloneFailureDeletesOnlyTheNewDestination() async throws {
        let shell = StoreShell(names: ["base"], failure: .clone)
        let provider = try makeProvider(emptyStore(), shell)
        do {
            _ = try await Self.create(provider, named: vmName)
            XCTFail("Expected a clone failure")
        } catch {
            XCTAssertEqual(error as? StoreFailure, .clone)
        }
        let names = try await provider.listVirtualMachines()
        XCTAssertEqual(names, ["base"])
        let deletions = await shell.deletions
        XCTAssertEqual(deletions, [vmName])
    }

    func testExistingDestinationIsNeverDeletedDuringCloneRecovery() async throws {
        let shell = StoreShell(names: [vmName], failure: .clone)
        let provider = try makeProvider(emptyStore(), shell)
        do {
            _ = try await Self.create(provider, named: vmName)
            XCTFail("Expected a destination conflict")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        let calls = await shell.calls.map { $0[0] }
        XCTAssertEqual(calls, ["pull", "list"])
    }

    func testUnresolvedCloneCleanupExposesTheNameAndBothErrors() async throws {
        for failure in [StoreFailure.delete, .inventory] {
            let shell = StoreShell(failure: failure)
            let provider = try makeProvider(emptyStore(), shell)
            do {
                _ = try await Self.create(provider, named: vmName)
                XCTFail("Expected a cleanup failure")
            } catch let error as VirtualMachineCleanupError {
                XCTAssertEqual(error.name, vmName)
                XCTAssertEqual(error.cause as? StoreFailure, .clone)
                XCTAssertEqual(error.cleanupError as? StoreFailure, failure)
            }
        }
    }

    func testCancellationStopsProvisioningButAllowsCleanup() async throws {
        for stage in [StoreFailure.cancelPull, .cancelClone, .cancelCPU] {
            let shell = StoreShell(failure: stage)
            let provider = try makeProvider(emptyStore(), shell)
            let task = Task { [vmName] in try await Self.create(provider, named: vmName) }
            do {
                _ = try await task.value
                XCTFail("Expected cancellation during \(stage)")
            } catch is CancellationError {}
            let calls = await shell.calls
            let deletions = await shell.deletions
            XCTAssertEqual(deletions, stage == .cancelPull ? [] : [vmName])
            XCTAssertFalse(calls.contains { $0.contains("--memory=4096") })
            if stage == .cancelPull { XCTAssertEqual(calls.count, 1) }
        }
    }

    /// Opt in only. A fresh empty home and closed-over command environment isolate this test
    /// from any installed VM. No runner, network download, guest OS, or boot is needed.
    func testIsolatedTartCloneAndCleanup() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TART_EXECUTOR_INTEGRATION_TESTS"] == "1")
        let home = try emptyStore().standardizedFileURL
        let shell = IsolatedTartShell(home: home.path)
        let tart = Tart(homeDirectory: home, shell: shell)
        let provider = makeStoreTestProvider(tart: tart)
        try provider.acquireStoreOwnership()
        guard try await tart.list().isEmpty else { return XCTFail("Expected an empty Tart test store") }
        let source = "\(prefix)base-\(UUID().uuidString)"
        _ = try await shell.runExecutable(
            atPath: TartLocator(shell: shell).locate(),
            withArguments: ["create", source, "--linux", "--disk-size", "1"],
            environment: ["TART_HOME": home.path]
        )
        try await tart.clone(sourceName: source, newName: vmName, isInsecure: false)
        let before = try await tart.list()
        XCTAssertEqual(Set(before), [source, vmName])
        let removed = try await provider.removeVirtualMachines(namePrefix: prefix)
        XCTAssertEqual(removed, [vmName])
        let after = try await tart.list()
        XCTAssertEqual(after, [source])
    }

    // Other tests and XCTest can open files and sockets concurrently. Count only this store's lock.
    private func lockDescriptors(in home: URL) throws -> [Int32] {
        var lockFile = stat()
        let path = home.appendingPathComponent(".tart-executor.lock").path
        XCTAssertEqual(stat(path, &lockFile), 0)
        let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init)
        return descriptors.filter { descriptor in
            var file = stat()
            return fstat(descriptor, &file) == 0 && file.st_dev == lockFile.st_dev && file.st_ino == lockFile.st_ino
        }
    }

    private func emptyStore() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        return home
    }

    private func makeProvider(_ home: URL, _ shell: StoreShell = StoreShell()) -> any VirtualMachineProvider {
        makeStoreTestProvider(tart: Tart(homeDirectory: home, shell: shell, executablePath: "/mock/tart"))
    }

    private static func create(
        _ provider: any VirtualMachineProvider, named vmName: String
    ) async throws -> VirtualMachine {
        try await provider.createVirtualMachine(
            imageName: "image", name: vmName, runnerLabels: nil, isInsecure: false, cpu: 2, memory: 4_096
        )
    }
}

private struct IsolatedTartShell: Shell {
    let home: String

    func runExecutable(
        atPath path: String, withArguments arguments: [String], environment: [String: String]
    ) async throws -> String {
        guard environment["TART_HOME"] == home else { throw CocoaError(.fileWriteNoPermission) }
        return try await ProcessShell().runExecutable(
            atPath: path, withArguments: arguments,
            environment: ["TART_HOME": home, "HOME": home, "TART_NO_AUTO_PRUNE": "1"]
        )
    }
}

private enum StoreFailure: Error {
    case clone, inventory, delete, cancelPull, cancelClone, cancelCPU
}

private actor StoreShell: Shell {
    private var names: [String]
    private let failure: StoreFailure?
    private(set) var calls = [[String]]()
    private(set) var environment = [String: String]()
    var deletions: [String] { calls.filter { $0.first == "delete" }.map { $0[1] } }

    init(names: [String] = [], failure: StoreFailure? = nil) {
        self.names = names
        self.failure = failure
    }

    func runExecutable(
        atPath _: String, withArguments arguments: [String], environment: [String: String]
    ) async throws -> String {
        try Task.checkCancellation()
        calls.append(arguments)
        self.environment = environment
        switch arguments[0] {
        case "pull":
            if failure == .cancelPull { withUnsafeCurrentTask { $0?.cancel() } }
        case "list":
            if failure == .inventory, !names.isEmpty { throw StoreFailure.inventory }
            return names.joined(separator: "\n")
        case "clone":
            names.append(arguments[2])
            if failure == .cancelClone { withUnsafeCurrentTask { $0?.cancel() } }
            if failure == .clone || failure == .delete || failure == .inventory { throw StoreFailure.clone }
        case "set":
            if failure == .cancelCPU { withUnsafeCurrentTask { $0?.cancel() } }
        case "delete":
            if failure == .delete { throw StoreFailure.delete }
            names.removeAll { $0 == arguments[1] }
        case "ip":
            return "192.0.2.4\n"
        case "stop":
            break
        default:
            XCTFail("Unexpected command \(arguments)")
        }
        return ""
    }
}
