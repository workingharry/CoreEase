import Foundation
import Darwin

/// Safety classification for macOS processes to prevent accidental system instability
public enum ProcessSafetyTier: String, Sendable, CaseIterable {
    case protectedSystem = "System Protected"
    case cautionDaemon = "System Daemon"
    case safeApp = "User App"

    public var badgeIcon: String {
        switch self {
        case .protectedSystem: return "shield.fill"
        case .cautionDaemon: return "exclamationmark.triangle.fill"
        case .safeApp: return "checkmark.seal.fill"
        }
    }

    public var recommendation: String {
        switch self {
        case .protectedSystem:
            return "Do not throttle or suspend: essential for macOS UI, window compositor, or core stability."
        case .cautionDaemon:
            return "System background daemon: E-Core Eco mode is safe, but avoid aggressive throttling."
        case .safeApp:
            return "Safe to throttle and clamp to E-Cores (browsers, editors, user tasks)."
        }
    }
}

public struct ProcessSafetyEvaluator: Sendable {
    private static let protectedServices: Set<String> = [
        "WindowServer",
        "launchd",
        "loginwindow",
        "diskarbitrationd",
        "opendirectoryd",
        "kernel_task",
        "distnoted",
        "notifyd",
        "fseventsd",
        "securityd",
        "coreaudiod"
    ]

    private static let cautionServices: Set<String> = [
        "bird",
        "cloudd",
        "fileproviderd",
        "sharingd",
        "rapportd",
        "nsurlsessiond",
        "nearbyd",
        "intelligenceflowd",
        "ospredictiond",
        "mds",
        "mds_stores",
        "mdworker",
        "syspolicyd",
        "analyticsd"
    ]

    public static func evaluate(name: String) -> ProcessSafetyTier {
        if protectedServices.contains(name) {
            return .protectedSystem
        } else if cautionServices.contains(name) || (name.hasSuffix("d") && !name.contains(" ")) {
            return .cautionDaemon
        }
        return .safeApp
    }
}

/// CoreEaseKit Model representing a running macOS Process
public struct TrackedProcess: Identifiable, Sendable {
    public let id: Int32
    public let name: String
    public let pid: Int32
    public var cpuUsage: Double
    public var isEfficiencyClamped: Bool
    public var throttleLimitPercent: Int?
    public var safetyTier: ProcessSafetyTier

    public init(pid: Int32, name: String, cpuUsage: Double = 0.0, isEfficiencyClamped: Bool = false, throttleLimitPercent: Int? = nil, safetyTier: ProcessSafetyTier = .safeApp) {
        self.id = pid
        self.pid = pid
        self.name = name
        self.cpuUsage = cpuUsage
        self.isEfficiencyClamped = isEfficiencyClamped
        self.throttleLimitPercent = throttleLimitPercent
        self.safetyTier = safetyTier
    }
}

/// Core scheduling manager for routing processes between Apple Silicon Efficiency (E-Cores) and Performance Cores (P-Cores)
public final class CoreScheduler: Sendable {
    public static let shared = CoreScheduler()

    public init() {}

    /// Restricts a process to run on Apple Silicon Efficiency Cores using Darwin Background QoS
    @discardableResult
    public func clampToEfficiencyCores(pid: Int32) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
        process.arguments = ["-b", "-p", "\(pid)"]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Resets a process from Efficiency-only back to default system scheduling (allows P-Cores)
    @discardableResult
    public func resetToDefaultCores(pid: Int32) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
        process.arguments = ["-B", "-p", "\(pid)"]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

/// Dynamic CPU throttler that caps target process CPU usage to a user-defined percentage using micro-sliced POSIX signals
public final class CPUThrottler: @unchecked Sendable {
    public static let shared = CPUThrottler()

    private let queue = DispatchQueue(label: "com.coreease.throttler", attributes: .concurrent)
    private var activeThrottles: [Int32: DispatchWorkItem] = [:]
    private let lock = NSLock()

    public init() {}

    /// Starts throttling a process to a target maximum CPU percentage (10% - 95%)
    public func setLimit(pid: Int32, percent: Int) {
        stopThrottling(pid: pid)

        let clampedPercent = max(10, min(95, percent))
        // ENERGY: CoreEase only ever throttles background/non-frontmost processes
        // (manual "Eco" policies and auto-suppression both explicitly exclude the
        // frontmost app), so there is no ProMotion/visual-smoothness requirement
        // to justify a 20ms SIGCONT/SIGSTOP duty cycle. At 20ms, each throttled
        // process wakes the CPU 50 times/sec purely to flip a signal, which
        // fights the OS's ability to reach deep idle power states. 120ms still
        // feels instantaneous for a background process while cutting wakeups
        // by ~6x (50/sec -> ~8.3/sec) per throttled PID, directly lowering
        // battery draw when several apps are throttled at once.
        let cycleDurationMs: Double = 120.0
        let workDurationMs = cycleDurationMs * (Double(clampedPercent) / 100.0)
        let sleepDurationMs = cycleDurationMs - workDurationMs

        var workItem: DispatchWorkItem!
        workItem = DispatchWorkItem { [weak self] in
            while !(workItem?.isCancelled ?? true) {
                // Let the process run for workDurationMs
                kill(pid, SIGCONT)
                usleep(useconds_t(workDurationMs * 1000.0))

                if workItem?.isCancelled ?? true { break }

                // Suspend the process for sleepDurationMs
                kill(pid, SIGSTOP)
                usleep(useconds_t(sleepDurationMs * 1000.0))

                // Verify process still exists
                if kill(pid, 0) != 0 {
                    self?.stopThrottling(pid: pid)
                    break
                }
            }
            // Ensure process is running when throttling stops
            kill(pid, SIGCONT)
        }

        lock.lock()
        activeThrottles[pid] = workItem
        lock.unlock()

        queue.async(execute: workItem)
    }

    /// Stops throttling and restores process to run continuously
    public func stopThrottling(pid: Int32) {
        lock.lock()
        if let workItem = activeThrottles.removeValue(forKey: pid) {
            workItem.cancel()
        }
        lock.unlock()

        // Un-pause if suspended
        kill(pid, SIGCONT)
    }

    public func isThrottling(pid: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeThrottles[pid] != nil
    }

    /// Stops throttling on all processes and ensures no processes are left paused
    public func stopAll() {
        lock.lock()
        let pids = Array(activeThrottles.keys)
        for (_, workItem) in activeThrottles {
            workItem.cancel()
        }
        activeThrottles.removeAll()
        lock.unlock()

        for pid in pids {
            kill(pid, SIGCONT)
        }
    }
}

/// Process Monitor to retrieve active CPU consumers via Darwin libproc
public final class ProcessMonitor: @unchecked Sendable {
    public static let shared = ProcessMonitor()

    private struct Sample {
        let totalNs: UInt64
        let timestamp: Date
    }

    private let lock = NSLock()
    private var previousSamples: [Int32: Sample] = [:]
    private let excludedNames: Set<String>
    private let timebaseNumer: Double
    private let timebaseDenom: Double

    internal var trackedPIDCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return previousSamples.count
    }

    public init(excludedNames: Set<String> = ["coreease-cli"]) {
        self.excludedNames = excludedNames
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = Double(info.numer)
        self.timebaseDenom = info.denom == 0 ? 1.0 : Double(info.denom)
    }

    internal static func calculateCPUPercent(
        previousTotalNs: UInt64,
        currentTotalNs: UInt64,
        wallDeltaSeconds: Double
    ) -> Double {
        guard wallDeltaSeconds > 0, currentTotalNs >= previousTotalNs else {
            return 0.0
        }
        let cpuDeltaNs = Double(currentTotalNs - previousTotalNs)
        let percent = (cpuDeltaNs / 1_000_000_000.0) / wallDeltaSeconds * 100.0
        return percent.isFinite ? percent : 0.0
    }

    private func resolveProcessName(pid: Int32) -> String? {
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if pathLen > 0 {
            let fullPath = String(cString: pathBuffer)
            let name = (fullPath as NSString).lastPathComponent
            if !name.isEmpty {
                return name
            }
        }

        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bsdRet = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        guard bsdRet == bsdSize else {
            return nil
        }

        let name = withUnsafeBytes(of: bsdInfo.pbi_name) { rawBuffer -> String in
            let bytes = rawBuffer.bindMemory(to: CChar.self)
            guard let base = bytes.baseAddress else { return "" }
            let maxLen = bytes.count
            let len = strnlen(base, maxLen)
            return String(decoding: UnsafeRawBufferPointer(start: base, count: len), as: UTF8.self)
        }
        return name.isEmpty ? nil : name
    }

    /// Fetches top active processes with their current CPU usage
    public func getTopProcesses(limit: Int = 40) -> [TrackedProcess] {
        guard limit > 0 else { return [] }

        let estimatedBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimatedBytes > 0 else { return [] }

        let pidStride = MemoryLayout<pid_t>.size
        let capacity = Int(estimatedBytes) / pidStride + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * pidStride))
        guard actualBytes > 0 else { return [] }

        let pidCount = Int(actualBytes) / pidStride
        let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)

        var seenPIDs = Set<Int32>()
        seenPIDs.reserveCapacity(pidCount)
        var results: [TrackedProcess] = []
        results.reserveCapacity(pidCount)

        lock.lock()
        defer { lock.unlock() }

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0, !seenPIDs.contains(pid) else { continue }
            seenPIDs.insert(pid)

            var taskInfo = proc_taskinfo()
            let taskRet = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskInfoSize)
            guard taskRet == taskInfoSize else { continue }

            guard let name = resolveProcessName(pid: pid), !excludedNames.contains(name) else {
                continue
            }

            let now = Date()
            let rawTicks = taskInfo.pti_total_user &+ taskInfo.pti_total_system
            let currentTotalNs = UInt64(Double(rawTicks) * timebaseNumer / timebaseDenom)

            let cpuPercent: Double
            if let prev = previousSamples[pid] {
                let wallDelta = now.timeIntervalSince(prev.timestamp)
                cpuPercent = Self.calculateCPUPercent(
                    previousTotalNs: prev.totalNs,
                    currentTotalNs: currentTotalNs,
                    wallDeltaSeconds: wallDelta
                )
            } else {
                cpuPercent = 0.0
            }

            previousSamples[pid] = Sample(totalNs: currentTotalNs, timestamp: now)

            let tier = ProcessSafetyEvaluator.evaluate(name: name)
            results.append(TrackedProcess(pid: pid, name: name, cpuUsage: cpuPercent, safetyTier: tier))
        }

        previousSamples = previousSamples.filter { seenPIDs.contains($0.key) }

        results.sort { $0.cpuUsage > $1.cpuUsage }
        if results.count > limit {
            return Array(results.prefix(limit))
        }
        return results
    }
}
