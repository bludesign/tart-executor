import Foundation
import ShellDomain

public struct ProcessShell: Shell {
    public init() {}

    public func runExecutable(
        atPath executablePath: String,
        withArguments arguments: [String],
        environment: [String: String]
    ) async throws -> String {
        try Task.checkCancellation()
        let command = ProcessExecution()
        let (status, output) = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await command.run(path: executablePath, arguments: arguments, environment: environment)
        } onCancel: {
            command.cancel()
        }
        try Task.checkCancellation()
        let result = String(data: output, encoding: .utf8) ?? ""
        guard status == 0 else {
            throw ProcessShellError.unexpectedTerminationStatus(
                status,
                executablePath: executablePath,
                arguments: arguments,
                environment: environment,
                result: result
            )
        }
        return result
    }
}
