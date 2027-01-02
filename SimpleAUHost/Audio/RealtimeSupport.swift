import CoreAudio
import CryptoKit
import Darwin
import Foundation

func currentUptimeNanoseconds() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

struct PerfLevelDescriptor {
    let name: String?
    let physicalCPU: Int?
    let logicalCPU: Int?
}

func performanceCoreCount(
    from levels: [PerfLevelDescriptor],
    fallback: Int
) -> Int {
    guard !levels.isEmpty else {
        return max(1, fallback)
    }

    // If any performance level cannot report a name, we cannot safely distinguish
    // fast clusters from efficiency clusters; fall back to level 0 / active count.
    guard levels.allSatisfy({ level in
        guard let name = level.name else { return false }
        return !name.isEmpty
    }) else {
        return max(1, fallback)
    }

    var total = 0
    for level in levels {
        if let name = level.name,
           name.caseInsensitiveCompare("Efficiency") == .orderedSame {
            continue
        }
        if let physical = level.physicalCPU, physical > 0 {
            total += physical
        } else if let logical = level.logicalCPU, logical > 0 {
            total += logical
        }
    }
    if total > 0 {
        return total
    }
    return max(1, fallback)
}

func estimatedPerformanceCoreCount() -> Int {
    let fallbackCandidates = [
        sysctlInt(named: "hw.perflevel0.physicalcpu"),
        sysctlInt(named: "hw.perflevel0.logicalcpu"),
        ProcessInfo.processInfo.activeProcessorCount
    ]
    let fallback = fallbackCandidates.compactMap { value -> Int? in
        guard let value, value > 0 else { return nil }
        return value
    }.first ?? 1

    if let levelCount = sysctlInt(named: "hw.nperflevels"), levelCount > 0 {
        let levels = (0..<levelCount).map { level in
            PerfLevelDescriptor(
                name: sysctlString(named: "hw.perflevel\(level).name"),
                physicalCPU: sysctlInt(named: "hw.perflevel\(level).physicalcpu"),
                logicalCPU: sysctlInt(named: "hw.perflevel\(level).logicalcpu")
            )
        }
        return performanceCoreCount(from: levels, fallback: fallback)
    }

    return fallback
}

private func sysctlInt(named name: String) -> Int? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let result = name.withCString { pointer in
        sysctlbyname(pointer, &value, &size, nil, 0)
    }
    guard result == 0 else { return nil }
    return Int(value)
}

private func sysctlString(named name: String) -> String? {
    var size: Int = 0
    let probeResult = name.withCString { pointer in
        sysctlbyname(pointer, nil, &size, nil, 0)
    }
    guard probeResult == 0, size > 0 else { return nil }

    var buffer = [UInt8](repeating: 0, count: size)
    let readResult = name.withCString { pointer in
        sysctlbyname(pointer, &buffer, &size, nil, 0)
    }
    guard readResult == 0, size > 0 else { return nil }
    let validBytes = buffer.prefix(min(size, buffer.count)).prefix(while: { $0 != 0 })
    return String(bytes: validBytes, encoding: .utf8)
}

func machTicks(forSeconds seconds: Double) -> UInt64 {
    guard seconds > 0, seconds.isFinite else { return 0 }
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.numer > 0 else {
        return 0
    }
    let ticks = (seconds * 1_000_000_000.0) * (Double(timebase.denom) / Double(timebase.numer))
    guard ticks >= 1.0, ticks.isFinite else { return 0 }
    return UInt64(min(ticks.rounded(), Double(UInt64.max)))
}

@discardableResult
func promoteCurrentThreadToRealtime(
    periodSeconds: Double,
    computationFraction: Double = 0.65,
    constraintFraction: Double = 0.90
) -> Bool {
    promoteCurrentThreadToAudioWorkerQoS(QOS_CLASS_USER_INTERACTIVE)
    guard periodSeconds > 0, periodSeconds.isFinite else { return false }

    // XNU bounds `computation` to [min_rt_quantum (10 us), max_rt_quantum (50 ms)]
    // and requires `constraint >= computation` (clamping `constraint` to 49 ms
    // also keeps `computation >= constraint / 2` so the kernel won't rewrite it).
    // Keep the actual audio period so large broadcast blocks (4096-16384 frames)
    // still receive RT scheduling.
    let minQuantumSeconds = 0.000_050 // 50 us (safely above 10 us floor)
    let maxConstraintSeconds = 0.049  // 49 ms (safely below 50 ms ceiling)
    let maxComputationSeconds = 0.045 // 45 ms

    let effectiveConstraintSeconds = min(
        max(periodSeconds * min(max(constraintFraction, 0.1), 1.0), minQuantumSeconds),
        min(periodSeconds, maxConstraintSeconds)
    )
    let effectiveComputationSeconds = min(
        max(periodSeconds * min(max(computationFraction, 0.05), 1.0), minQuantumSeconds),
        min(effectiveConstraintSeconds, maxComputationSeconds)
    )

    let periodTicks = machTicks(forSeconds: periodSeconds)
    let constraintTicks = machTicks(forSeconds: effectiveConstraintSeconds)
    let computationTicks = machTicks(forSeconds: effectiveComputationSeconds)
    guard periodTicks > 0, constraintTicks > 0, computationTicks > 0 else {
        return false
    }

    let clampedPeriod = UInt32(min(periodTicks, UInt64(UInt32.max)))
    let clampedConstraint = min(clampedPeriod, UInt32(min(constraintTicks, UInt64(UInt32.max))))
    let clampedComputation = min(clampedConstraint, UInt32(min(computationTicks, UInt64(UInt32.max))))

    var policy = thread_time_constraint_policy_data_t(
        period: clampedPeriod,
        computation: clampedComputation,
        constraint: clampedConstraint,
        preemptible: 1
    )

    let thread = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, thread) }

    let policyCount = mach_msg_type_number_t(
        MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size
    )
    let result: kern_return_t = withUnsafeMutablePointer(to: &policy) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(policyCount)) { rebounded in
            thread_policy_set(
                thread,
                thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
                rebounded,
                policyCount
            )
        }
    }
    if result != KERN_SUCCESS {
        NSLog("SimpleAUHost: THREAD_TIME_CONSTRAINT_POLICY failed with status \(result) (period=\(periodSeconds)s); falling back to userInteractive QoS.")
        return false
    }
    return true
}

/// Immutable `@unchecked Sendable` wrapper around `os_workgroup_t` so worker
/// threads can safely carry their assigned workgroup across `Thread` boundaries
/// and keep it alive through same-thread `os_workgroup_leave`.
final class AudioWorkgroupHandle: @unchecked Sendable {
    let workgroup: os_workgroup_t

    init(workgroup: os_workgroup_t) {
        self.workgroup = workgroup
    }

    static func forOutputDevice(_ deviceID: AudioDeviceID) -> AudioWorkgroupHandle? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOThreadOSWorkgroup,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedWorkgroup: Unmanaged<os_workgroup_t>?
        var size = UInt32(MemoryLayout<Unmanaged<os_workgroup_t>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &unmanagedWorkgroup
        )
        guard status == noErr, let unmanagedWorkgroup else {
            return nil
        }
        return AudioWorkgroupHandle(workgroup: unmanagedWorkgroup.takeRetainedValue())
    }

    func withJoinedThread<T>(_ body: (Bool) -> T) -> T {
        let rawWorkgroup = Unmanaged.passUnretained(workgroup).toOpaque()
        var joinToken = SAHWorkgroupToken()
        let joined = SAHWorkgroupJoin(rawWorkgroup, &joinToken)
        defer {
            if joined {
                SAHWorkgroupLeave(rawWorkgroup, &joinToken)
            }
        }
        return body(joined)
    }
}

func resolveShardTrackWeights(
    measuredNanos: [UInt64?],
    heuristicWeights: [Int]
) -> [Int] {
    guard measuredNanos.count == heuristicWeights.count else {
        return heuristicWeights.map { max(1, $0) }
    }
    let maxWeight = UInt64(Int.max / 4)
    var totalMeasuredNanos: UInt64 = 0
    var totalMeasuredHeuristic: UInt64 = 0
    for (measured, heuristic) in zip(measuredNanos, heuristicWeights) {
        if let measured {
            let clamped = min(max(1, measured), maxWeight)
            totalMeasuredNanos = totalMeasuredNanos.addingReportingOverflow(clamped).partialValue
            totalMeasuredHeuristic += UInt64(max(1, heuristic))
        }
    }
    guard totalMeasuredHeuristic > 0 else {
        return heuristicWeights.map { max(1, $0) }
    }

    // Scale any unmeasured tracks onto the same nanosecond scale as the measured
    // tracks in this pass rather than discarding all measurements when a single
    // track is newly added or unmeasured.
    let nanosPerHeuristicUnit = max(1, totalMeasuredNanos / totalMeasuredHeuristic)
    return zip(measuredNanos, heuristicWeights).map { measured, heuristic in
        if let measured {
            return Int(min(max(1, measured), maxWeight))
        }
        let (scaled, overflow) = UInt64(max(1, heuristic)).multipliedReportingOverflow(by: nanosPerHeuristicUnit)
        let clamped = overflow ? maxWeight : min(max(1, scaled), maxWeight)
        return Int(clamped)
    }
}

/// Computes a deterministic SHA-256 digest of a property-list value by sorting
/// dictionary keys recursively so `CFEqual` AU `ClassInfo` dictionaries always
/// hash identically regardless of serialization key order. Returns `nil` for
/// cyclic containers or non-property-list objects.
func canonicalPropertyListDigest(for propertyList: Any) -> Data? {
    var hasher = SHA256()
    var activeContainers = Set<ObjectIdentifier>()
    guard hashCanonicalPropertyList(
        propertyList,
        depth: 0,
        activeContainers: &activeContainers,
        into: &hasher
    ) else {
        return nil
    }
    return Data(hasher.finalize())
}

private func hashCanonicalPropertyList(
    _ value: Any,
    depth: Int,
    activeContainers: inout Set<ObjectIdentifier>,
    into hasher: inout SHA256
) -> Bool {
    guard depth <= 128 else { return false }

    func feedUInt64(_ integer: UInt64) {
        var littleEndian = integer.littleEndian
        withUnsafeBytes(of: &littleEndian) { hasher.update(bufferPointer: $0) }
    }

    func feedTag(_ tag: UInt8) {
        var byte = tag
        withUnsafeBytes(of: &byte) { hasher.update(bufferPointer: $0) }
    }

    if let dict = value as? NSDictionary {
        let identifier = ObjectIdentifier(dict)
        guard activeContainers.insert(identifier).inserted else { return false }
        defer { activeContainers.remove(identifier) }

        feedTag(UInt8(ascii: "D"))
        var entries: [(String, Any)] = []
        entries.reserveCapacity(dict.count)
        for (rawKey, rawValue) in dict {
            guard let key = rawKey as? String else { return false }
            entries.append((key, rawValue))
        }
        entries.sort { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        feedUInt64(UInt64(entries.count))
        for (key, entryValue) in entries {
            let keyBytes = Array(key.utf8)
            feedUInt64(UInt64(keyBytes.count))
            hasher.update(data: keyBytes)
            guard hashCanonicalPropertyList(
                entryValue,
                depth: depth + 1,
                activeContainers: &activeContainers,
                into: &hasher
            ) else {
                return false
            }
        }
        return true
    }

    if let array = value as? NSArray {
        let identifier = ObjectIdentifier(array)
        guard activeContainers.insert(identifier).inserted else { return false }
        defer { activeContainers.remove(identifier) }

        feedTag(UInt8(ascii: "A"))
        feedUInt64(UInt64(array.count))
        for element in array {
            guard hashCanonicalPropertyList(
                element,
                depth: depth + 1,
                activeContainers: &activeContainers,
                into: &hasher
            ) else {
                return false
            }
        }
        return true
    }

    if let string = value as? String {
        feedTag(UInt8(ascii: "S"))
        let bytes = Array(string.utf8)
        feedUInt64(UInt64(bytes.count))
        hasher.update(data: bytes)
        return true
    }

    if let data = value as? Data {
        feedTag(UInt8(ascii: "B"))
        feedUInt64(UInt64(data.count))
        hasher.update(data: data)
        return true
    }

    if let date = value as? Date {
        feedTag(UInt8(ascii: "T"))
        feedUInt64(date.timeIntervalSinceReferenceDate.bitPattern)
        return true
    }

    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            feedTag(UInt8(ascii: "?"))
            feedTag(number.boolValue ? 1 : 0)
            return true
        }
        if CFNumberIsFloatType(number) {
            feedTag(UInt8(ascii: "F"))
            let doubleValue = number.doubleValue
            let normalized = doubleValue == 0 ? 0.0 : doubleValue
            feedUInt64(normalized.bitPattern)
            return true
        }
        feedTag(UInt8(ascii: "I"))
        if number.compare(NSNumber(value: 0)) == .orderedAscending {
            feedTag(1)
            feedUInt64(UInt64(bitPattern: number.int64Value))
        } else {
            feedTag(0)
            feedUInt64(number.uint64Value)
        }
        return true
    }

    return false
}

/// Some plugins split their work over threads of their own but leave these at the default priority.
/// The audio thread then waits for threads that compete with every other app, and audio comes late.
/// This lifts such threads above normal apps, still below all audio threads. Their priority is fixed,
/// because macOS lowers it again for busy threads otherwise, and then single blocks are still late.
///
/// Only threads at exactly the default priority change. The kernel ignores this for threads that
/// belong to GCD. Plugins may start threads at any time, so the engine monitor repeats it.
func raisePluginHelperThreads() {
    var list: thread_act_array_t?
    var count = mach_msg_type_number_t()
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return }
    defer {
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
    }
    for index in 0..<Int(count) {
        let thread = list[index]
        defer { mach_port_deallocate(mach_task_self_, thread) }
        guard threadPriority(thread) == defaultThreadPriority else { continue }
        var fixed = thread_extended_policy_data_t(timeshare: 0)
        withUnsafeMutablePointer(to: &fixed) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                _ = thread_policy_set(thread, thread_policy_flavor_t(THREAD_EXTENDED_POLICY), $0, 1)
            }
        }
        var raised = thread_precedence_policy_data_t(importance: pluginHelperPriority - defaultThreadPriority)
        withUnsafeMutablePointer(to: &raised) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                _ = thread_policy_set(thread, thread_policy_flavor_t(THREAD_PRECEDENCE_POLICY), $0, 1)
            }
        }
    }
}

private let defaultThreadPriority: Int32 = 31
/// The highest one that is not reserved for the system and audio.
let pluginHelperPriority: Int32 = 63

/// The assigned priority, nil if the thread has ended.
func threadPriority(_ thread: thread_t) -> Int32? { threadInfo(thread)?.pth_priority }

func threadInfo(_ thread: thread_t) -> thread_extended_info_data_t? {
    var info = thread_extended_info_data_t()
    let size = MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<integer_t>.size
    var count = mach_msg_type_number_t(size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: size) {
            thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info : nil
}
