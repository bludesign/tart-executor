import Darwin
import Foundation
import ShellData
import XCTest

final class ProcessShellTests: XCTestCase {
    func testCancelledTaskNeverAttemptsToLaunch() async throws {
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessShell().runExecutable(atPath: "/no/executable/here", withArguments: [])
        }
        do {
            _ = try await operation.value
            XCTFail("A pre-cancelled command must not execute")
        } catch is CancellationError {}
    }

    func testLaunchErrorsAreReported() async {
        do {
            _ = try await ProcessShell().runExecutable(atPath: "/no/executable/here", withArguments: [])
            XCTFail("Unexpected success")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testOutputLargerThanPipeIsDrained() async throws {
        let output = try await ProcessShell().runExecutable(
            atPath: "/usr/bin/head", withArguments: ["-c", "1048576", "/dev/zero"]
        )
        XCTAssertEqual(output.utf8.count, 1_048_576)
    }

    func testDelayedOutputFromDescendantIsCapturedAfterShellExits() async throws {
        let output = try await ProcessShell().runExecutable(
            atPath: "/bin/sh", withArguments: ["-c", "echo first; (/bin/sleep 0.2; echo second) &"]
        )
        XCTAssertEqual(output, "first\nsecond\n")
    }

    func testCancellationWhileDescendantKeepsOutputOpen() async throws {
        let operation = Task {
            try await ProcessShell().runExecutable(
                atPath: "/bin/sh", withArguments: ["-c", "/bin/sleep 3 2>/dev/null &"]
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        let began = ContinuousClock.now
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Unexpected success")
        } catch is CancellationError {}
        XCTAssertLessThan(began.duration(to: .now), .seconds(1))
    }

    func testNonzeroExitIncludesOutput() async {
        do {
            _ = try await ProcessShell().runExecutable(atPath: "/bin/sh", withArguments: ["-c", "echo failed; exit 12"])
            XCTFail("Unexpected success")
        } catch let ProcessShellError.unexpectedTerminationStatus(status, _, _, _, result) {
            XCTAssertEqual(status, 12)
            XCTAssertEqual(result, "failed\n")
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testCancellationReapsRunningCommandPromptly() async throws {
        let began = ContinuousClock.now
        let operation = Task {
            try await ProcessShell().runExecutable(atPath: "/bin/sleep", withArguments: ["20"])
        }
        try await Task.sleep(for: .milliseconds(150))
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Unexpected success")
        } catch is CancellationError {}
        XCTAssertLessThan(began.duration(to: .now), .seconds(7))
    }

    func testRepeatedLaunchesReleaseDescriptors() async throws {
        func descriptorCount() -> Int {
            (0..<1_024).filter { fcntl(Int32($0), F_GETFD) >= 0 }.count
        }
        let shell = ProcessShell()
        _ = try await shell.runExecutable(atPath: "/bin/echo", withArguments: ["warmup"])
        let before = descriptorCount()
        for index in 0..<100 {
            let output = try await shell.runExecutable(atPath: "/bin/echo", withArguments: [String(index)])
            XCTAssertEqual(output, "\(index)\n")
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThanOrEqual(descriptorCount(), before + 3)
    }
}
