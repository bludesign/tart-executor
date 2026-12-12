import Foundation
@testable import TartCommon
import XCTest

final class ResourceCapacityTests: XCTestCase {
    func testResourceLabelsRequireOnePositiveIntegerPerOverride() {
        func valid(_ labels: Set<String>) -> Bool {
            WorkflowJob(id: 1, action: .queued, labels: labels).hasValidResourceLabels
        }
        XCTAssertTrue(valid(["image"]))
        XCTAssertTrue(valid(["image", "cpu:2", "memory:4096", "minCpu:4", "minMemory:8192"]))
        for key in ["cpu", "memory", "minCpu", "minMemory"] {
            for value in ["", "0", "-1", "2.5", "four", "+4", "2 ", String(Int.max) + "0"] {
                XCTAssertFalse(valid([key + ":" + value]))
            }
            XCTAssertFalse(valid([key + ":1", key + ":2"]))
        }
    }

    func testMixedSizeJobsFitWithinAggregateCapacity() {
        var status = makeStatus()
        let large = ResourceRequirements(cpu: 7, memory: 24_576)
        let small = ResourceRequirements(cpu: 2, memory: 4_096)

        XCTAssertTrue(status.resourceCapacity.canFit(large))
        status.reserve(large)
        XCTAssertTrue(status.resourceCapacity.canFit(small))
        status.reserve(small)

        XCTAssertEqual(status.cpuUsed, 9)
        XCTAssertEqual(status.memoryUsed, 28_672)
    }

    func testSecondLargeJobDoesNotFit() {
        var status = makeStatus()
        let large = ResourceRequirements(cpu: 7, memory: 24_576)

        status.reserve(large)

        XCTAssertFalse(status.resourceCapacity.canFit(large))
    }

    func testExactCapacityBoundaryFits() {
        let capacity = ResourceCapacity(
            cpuLimit: 10,
            cpuUsed: 3,
            memoryLimit: 28_672,
            memoryUsed: 4_096
        )

        XCTAssertTrue(capacity.canFit(.init(cpu: 7, memory: 24_576)))
        XCTAssertFalse(capacity.canFit(.init(cpu: 8, memory: 24_576)))
        XCTAssertFalse(capacity.canFit(.init(cpu: 7, memory: 24_577)))
    }

    func testUnknownRequirementsPreservePreviousBehavior() {
        let exhausted = ResourceCapacity(
            cpuLimit: 10,
            cpuUsed: 10,
            memoryLimit: 28_672,
            memoryUsed: 28_672
        )

        XCTAssertTrue(exhausted.canFit(.init(cpu: nil, memory: nil)))
    }

    func testOlderStatusPayloadDecodesWithoutDefaults() throws {
        let data = Data(#"{"inProgressJobs":0,"pendingJobs":0,"startedPendingJobs":0,"activeVirtualMachines":0,"virtualMachineLimit":2,"cpuLimit":10,"cpuUsed":0,"totalMemory":28672,"memoryUsed":0}"#.utf8)

        let status = try JSONDecoder().decode(TartHostStatus.self, from: data)

        XCTAssertNil(status.defaultCpu)
        XCTAssertNil(status.defaultMemory)
        XCTAssertNil(status.paused)
    }

    func testOldAndNewExecutorStatusesDecodeForTheRouterAndDashboard() throws {
        for paused in [nil, false, true] as [Bool?] {
            let status = ExecutorStatusResponse(
                hostname: "executor", inProgressJobs: 1, pendingJobs: 0, startedPendingJobs: 0,
                activeVirtualMachines: 1, virtualMachineLimit: 2, cpuLimit: 10, cpuUsed: 2,
                totalMemory: 28_672, memoryUsed: 4_096, paused: paused
            )
            let data = try JSONEncoder.api.encode(status)
            XCTAssertEqual(try JSONDecoder.api.decode(ExecutorStatusResponse.self, from: data).paused, paused)
            XCTAssertEqual(try JSONDecoder().decode(TartHostStatus.self, from: data).paused, paused)
        }
    }

    private func makeStatus() -> TartHostStatus {
        TartHostStatus(
            inProgressJobs: 0,
            pendingJobs: 0,
            startedPendingJobs: 0,
            activeVirtualMachines: 0,
            virtualMachineLimit: 2,
            cpuLimit: 10,
            cpuUsed: 0,
            totalMemory: 28_672,
            memoryUsed: 0,
            defaultCpu: 5,
            defaultMemory: 14_336
        )
    }
}
