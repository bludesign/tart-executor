import Foundation
import LoggingDomain
import SSHDomain

enum RunnerStartupError: LocalizedError {
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case let .timedOut(name):
            return "Timed out waiting for VM \(name) to boot and register its runner"
        }
    }
}

private actor BootState {
    private var useARP = false
    private(set) var ready = false
    private var busy = false
    private var probing = false

    func begin(useARP: Bool) {
        self.useARP = useARP
        ready = false
        busy = false
    }

    func markReady() { ready = true }
    func markBusy() { busy = true }

    func beginIdleCheck() -> Bool? {
        guard ready, !busy, !probing else { return nil }
        probing = true
        return useARP
    }

    func finishIdleCheck(_ result: Bool) -> Bool {
        probing = false
        return result && !busy
    }
}

public final class SSHConnectingVirtualMachine<SSHClientType: SSHClient>: VirtualMachine {
    public var name: String { virtualMachine.name }
    public var canStart: Bool { virtualMachine.canStart }
    public var runnerLabels: String? { virtualMachine.runnerLabels }

    private let logger: Logger
    private let virtualMachine: VirtualMachine
    private let sshClient: VirtualMachineSSHClient<SSHClientType>
    private let boot = BootState()

    public init(
        logger: Logger,
        virtualMachine: VirtualMachine,
        sshClient: VirtualMachineSSHClient<SSHClientType>
    ) {
        self.logger = logger
        self.virtualMachine = virtualMachine
        self.sshClient = sshClient
    }

    public func start(netBridgedAdapter: String?, isHeadless: Bool) async throws {
        try await start(netBridgedAdapter: netBridgedAdapter, isHeadless: isHeadless) { _ in }
    }

    public func start(
        netBridgedAdapter: String?,
        isHeadless: Bool,
        onProgress: @escaping @Sendable (VirtualMachineProgress) async -> Void
    ) async throws {
        try Task.checkCancellation()
        let useARP = netBridgedAdapter != nil
        let deadline = ContinuousClock.now.advanced(by: sshClient.startupTimeout)
        await boot.begin(useARP: useARP)
        // A deadline or setup failure must cancel Tart immediately, even if a pending
        // SSH handshake only wakes up when its underlying VM shuts down.
        try await withThrowingTaskGroup(of: Bool.self) { group in
            defer { group.cancelAll() }
            group.addTask { [virtualMachine] in
                try Task.checkCancellation()
                try await virtualMachine.start(netBridgedAdapter: netBridgedAdapter, isHeadless: isHeadless)
                return true
            }
            group.addTask { [sshClient, virtualMachine, boot] in
                try await sshClient.prepareRunner(on: virtualMachine, shouldUseArpResolver: useARP, deadline: deadline) { progress in
                    if progress == .ready { await boot.markReady() }
                    if progress == .busy { await boot.markBusy() }
                    await onProgress(progress)
                }
                return false
            }
            group.addTask { [boot, name] in
                try await Task.sleep(until: deadline, clock: .continuous)
                guard await boot.ready else { throw RunnerStartupError.timedOut(name) }
                return false
            }
            // Finishing setup or the job-start monitor does not finish the VM.
            for try await terminated in group where terminated { return }
        }
        try Task.checkCancellation()
    }

    public func confirmIdle() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: VirtualMachineIdleCheck.timeout)
        guard !Task.isCancelled, let useARP = await boot.beginIdleCheck() else { return false }
        // A pending NIO handshake might ignore cancellation. Return an inconclusive
        // answer at the deadline, but never pile up probes while the first one closes.
        let (answers, continuation) = AsyncStream<Bool>.makeStream()
        let check = Task { [boot, virtualMachine, sshClient] in
            let idle = await sshClient.confirmIdle(on: virtualMachine, shouldUseArpResolver: useARP)
            continuation.yield(await boot.finishIdleCheck(idle))
        }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            continuation.finish()
        }
        defer {
            check.cancel()
            timer.cancel()
            continuation.finish()
        }
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() == true && !Task.isCancelled && ContinuousClock.now < deadline
    }

    public func clone(named newName: String, isInsecure: Bool) async throws -> VirtualMachine {
        let virtualMachine = try await virtualMachine.clone(named: newName, isInsecure: isInsecure)
        return SSHConnectingVirtualMachine(
            logger: logger,
            virtualMachine: virtualMachine,
            sshClient: sshClient
        )
    }

    public func setCpu(_ cpu: Int) async throws {
        try await virtualMachine.setCpu(cpu)
    }

    public func setMemory(_ memory: Int) async throws {
        try await virtualMachine.setMemory(memory)
    }

    public func delete() async throws {
        try await virtualMachine.delete()
    }

    public func getIPAddress(shouldUseArpResolver: Bool) async throws -> String {
        try await virtualMachine.getIPAddress(shouldUseArpResolver: shouldUseArpResolver)
    }
}
