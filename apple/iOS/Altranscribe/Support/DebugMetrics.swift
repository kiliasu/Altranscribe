#if DEBUG
import Foundation
import Darwin

/// Timings and memory for checks on a device, written to Library/Caches/metrics.txt in the app's container when it is
/// launched with `-AltranscribeMetrics YES`. Debug builds only.
@MainActor enum DebugMetrics {
    static let enabled = UserDefaults.standard.bool(forKey: "AltranscribeMetrics")
    /// Seconds since the process began, as the kernel counts it.
    private static var sinceLaunch: Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        return Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }
    private static var watching: Task<Void, Never>?

    static func note(_ what: String) {
        guard enabled else { return }
        let line = String(format: "%8.3f s  %7.1f MB  %@\n", sinceLaunch, footprint, what)
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("metrics.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Notes what `describe` says every half minute, for as long as it says something.
    static func watch(_ describe: @escaping @MainActor () -> String?) {
        guard enabled else { return }
        watching?.cancel()
        watching = Task { @MainActor in
            while !Task.isCancelled {
                guard let line = describe() else { return }
                note(line)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// The memory the system counts against the app, in megabytes.
    private static var footprint: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}
#endif
