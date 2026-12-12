import Citadel
import LoggingDomain
import SSHDomain

struct CitadelSSHConnection: SSHConnection {
    let client: Citadel.SSHClient
    let logger: Logger

    func executeCommand(_ command: String) async throws {
        try Task.checkCancellation()
        let outputs = try await client.executeCommandStream(command, inShell: false)
        for try await output in outputs {
            switch output {
            case let .stdout(buffer):
                let string = String(buffer: buffer)
                logger.info(string)
            case let .stderr(buffer):
                let string = String(buffer: buffer)
                logger.error(string)
            }
        }
        // Cancellation can finish an AsyncThrowingStream without throwing.
        try Task.checkCancellation()
    }

    func readCommandOutput(_ command: String) async throws -> String {
        try Task.checkCancellation()
        // Select the streaming overload so stderr alone doesn't fail a successful command.
        let output = try await client.executeCommand(command, maxResponseSize: 4_096, mergeStreams: false)
        try Task.checkCancellation()
        return String(buffer: output)
    }

    func close() async throws {
        try await client.close()
    }
}
