import CoreAudio
import Darwin
import Foundation

func currentUptimeNanoseconds() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

func estimatedPerformanceCoreCount() -> Int {
    for key in ["hw.perflevel0.physicalcpu", "hw.perflevel0.logicalcpu"] {
        if let value = sysctlInt(named: key), value > 0 {
            return value
        }
    }
    return ProcessInfo.processInfo.activeProcessorCount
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

func fetchAudioDeviceWorkgroup(deviceID: AudioDeviceID) -> os_workgroup_t? {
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
    return unmanagedWorkgroup.takeRetainedValue()
}

func withAudioWorkgroup<T>(_ workgroup: os_workgroup_t?, body: () -> T) -> T {
    guard let workgroup else {
        return body()
    }
    let rawWorkgroup = Unmanaged.passUnretained(workgroup).toOpaque()
    var joinToken = SAHWorkgroupToken()
    let joined = SAHWorkgroupJoin(rawWorkgroup, &joinToken)
    defer {
        if joined {
            SAHWorkgroupLeave(rawWorkgroup, &joinToken)
        }
    }
    return body()
}
