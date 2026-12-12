import Darwin
import Foundation

/// Launch, cancellation, output and termination are serialized on the same queue.
/// Neither a long-running subprocess nor a full pipe blocks a cooperative worker.
final class ProcessExecution: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tart-executor.process")
    private let process = Process()
    private let pipe = Pipe()
    private var reader: DispatchSourceRead?
    private var continuation: CheckedContinuation<(Int32, Data), Error>?
    private var output = Data()
    private var cancelled = false
    private var readError: Error?

    func run(path: String, arguments: [String], environment: [String: String]) async throws -> (Int32, Data) {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.cancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                self.process.executableURL = URL(fileURLWithPath: path)
                self.process.arguments = arguments
                self.process.environment = environment
                self.process.standardInput = nil
                self.process.standardOutput = self.pipe
                self.process.terminationHandler = { process in
                    self.queue.async {
                        self.drainOutput(finishing: true)
                        self.finish(status: process.terminationStatus)
                    }
                }
                do {
                    try self.startReader()
                    try self.process.run()
                } catch {
                    self.finish(error: error)
                }
            }
        }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            self.terminate()
        }
    }

    private func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func startReader() throws {
        let handle = pipe.fileHandleForReading
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader = source
        source.setEventHandler { [weak self] in self?.drainOutput() }
        source.setCancelHandler { try? handle.close() }
        source.resume()
    }

    private func drainOutput(finishing: Bool = false) {
        guard reader != nil else { return }
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 32_768)
        // Yield to cancellation for a continuously writing subprocess. Once the
        // process exits, consume any final buffered output before resuming its caller.
        var reads = 0
        while finishing || reads < 8 {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                reads += 1
                output.append(buffer, count: count)
            } else if count == 0 {
                reader?.cancel()
                reader = nil
                return
            } else if errno != EINTR {
                if errno != EAGAIN {
                    readError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    reader?.cancel()
                    reader = nil
                    terminate()
                }
                return
            }
        }
    }

    private func finish(status: Int32 = 0, error: Error? = nil) {
        guard let continuation else { return }
        self.continuation = nil
        process.terminationHandler = nil
        reader?.cancel()
        reader = nil
        if cancelled {
            continuation.resume(throwing: CancellationError())
        } else if let error = error ?? readError {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: (status, output))
        }
    }
}
