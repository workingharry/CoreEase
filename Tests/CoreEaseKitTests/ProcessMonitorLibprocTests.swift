import XCTest
@testable import CoreEaseKit

final class ProcessMonitorLibprocTests: XCTestCase {

    func testGetTopProcessesReturnsNonEmptyList() {
        let monitor = ProcessMonitor()
        _ = monitor.getTopProcesses(limit: 50)
        Thread.sleep(forTimeInterval: 0.5)
        let second = monitor.getTopProcesses(limit: 50)
        XCTAssertFalse(second.isEmpty)
    }

    func testFirstSampleReturnsZeroCPUNotNaN() {
        let monitor = ProcessMonitor(excludedNames: [])
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let first = monitor.getTopProcesses(limit: 1000)

        guard let selfProc = first.first(where: { $0.pid == currentPID }) else {
            XCTFail("Expected current process (PID \(currentPID)) in first sample")
            return
        }

        XCTAssertEqual(selfProc.cpuUsage, 0.0)
        XCTAssertFalse(selfProc.cpuUsage.isNaN)
        XCTAssertFalse(selfProc.cpuUsage.isInfinite)
    }

    func testCPUPercentCalculationAgainstKnownDelta() {
        // 500ms of CPU time over 1.0s wall time = 50.0%
        let case1 = ProcessMonitor.calculateCPUPercent(
            previousTotalNs: 1_000_000_000,
            currentTotalNs: 1_500_000_000,
            wallDeltaSeconds: 1.0
        )
        XCTAssertEqual(case1, 50.0, accuracy: 0.001)

        // 2.5s of CPU time across multiple cores over 2.0s wall time = 125.0%
        let case2 = ProcessMonitor.calculateCPUPercent(
            previousTotalNs: 10_000_000_000,
            currentTotalNs: 12_500_000_000,
            wallDeltaSeconds: 2.0
        )
        XCTAssertEqual(case2, 125.0, accuracy: 0.001)

        // 0ns delta = 0.0%
        let case3 = ProcessMonitor.calculateCPUPercent(
            previousTotalNs: 5_000_000_000,
            currentTotalNs: 5_000_000_000,
            wallDeltaSeconds: 2.5
        )
        XCTAssertEqual(case3, 0.0, accuracy: 0.001)

        // Zero or negative wall delta must safely return 0.0 (never NaN/Inf)
        let zeroWall = ProcessMonitor.calculateCPUPercent(
            previousTotalNs: 0,
            currentTotalNs: 500_000_000,
            wallDeltaSeconds: 0.0
        )
        XCTAssertEqual(zeroWall, 0.0)
        XCTAssertFalse(zeroWall.isNaN)
        XCTAssertFalse(zeroWall.isInfinite)
    }

    func testTerminatedPIDIsRemovedFromTracking() throws {
        let monitor = ProcessMonitor(excludedNames: [])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.5"]
        try process.run()
        let childPID = process.processIdentifier

        let firstSample = monitor.getTopProcesses(limit: 1000)
        XCTAssertTrue(firstSample.contains(where: { $0.pid == childPID }), "Child PID should be tracked while running")
        let countWhileAlive = monitor.trackedPIDCount
        XCTAssertGreaterThan(countWhileAlive, 0)

        process.waitUntilExit()
        // Allow kernel to reap process entry before re-polling
        Thread.sleep(forTimeInterval: 0.1)

        let secondSample = monitor.getTopProcesses(limit: 1000)
        XCTAssertFalse(secondSample.contains(where: { $0.pid == childPID }), "Terminated child PID must not appear in results")
        XCTAssertLessThan(monitor.trackedPIDCount, countWhileAlive + 50)
    }

    func testExcludesCallerProcessWhenConfigured() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let currentName = ProcessInfo.processInfo.processName

        let monitorExcludingSelf = ProcessMonitor(excludedNames: ["coreease-cli", currentName])
        let list = monitorExcludingSelf.getTopProcesses(limit: 1000)
        XCTAssertFalse(list.contains(where: { $0.pid == currentPID }))

        let defaultMonitor = ProcessMonitor()
        let defaultList = defaultMonitor.getTopProcesses(limit: 1000)
        XCTAssertFalse(defaultList.contains(where: { $0.name == "coreease-cli" }))
    }

    func testResultIsSortedByCPUDescending() {
        let monitor = ProcessMonitor()
        _ = monitor.getTopProcesses(limit: 100)
        Thread.sleep(forTimeInterval: 0.5)
        let list = monitor.getTopProcesses(limit: 100)

        for i in 0..<max(0, list.count - 1) {
            XCTAssertGreaterThanOrEqual(list[i].cpuUsage, list[i + 1].cpuUsage)
        }
    }

    func testRespectsLimitParameter() {
        let monitor = ProcessMonitor()
        let list = monitor.getTopProcesses(limit: 3)
        XCTAssertGreaterThan(list.count, 0)
        XCTAssertLessThanOrEqual(list.count, 3)
    }
}
