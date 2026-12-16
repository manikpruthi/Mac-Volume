import Darwin
import Foundation

/// Reads the counters Activity Monitor shows for another process, so the resource
/// numbers in the README can be reproduced instead of quoted.
enum ResourceProbe {
    struct Sample {
        let footprint: UInt64
        let resident: UInt64
        let userTime: Double
        let systemTime: Double
        let wakeups: UInt64
    }

    static func sample(pid: pid_t) -> Sample? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        return Sample(footprint: info.ri_phys_footprint,
                      resident: info.ri_resident_size,
                      userTime: Double(info.ri_user_time) / 1_000_000_000,
                      systemTime: Double(info.ri_system_time) / 1_000_000_000,
                      wakeups: info.ri_pkg_idle_wkups)
    }

    static func report(pid: pid_t, seconds: Double, label: String) {
        guard let first = sample(pid: pid) else { fail("cannot read resource usage for pid \(pid)") }
        var maxFootprint = first.footprint
        var maxResident = first.resident
        var samples = 1
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            guard let next = sample(pid: pid) else { break }
            maxFootprint = max(maxFootprint, next.footprint)
            maxResident = max(maxResident, next.resident)
            samples += 1
        }
        guard let last = sample(pid: pid) else { return }
        let cpu = (last.userTime + last.systemTime) - (first.userTime + first.systemTime)
        print("\(label) — pid \(pid), \(String(format: "%.1f", seconds)) s, \(samples) samples")
        print(String(format: "  phys_footprint  %.2f MB (peak %.2f MB)",
                     Double(last.footprint) / 1_048_576, Double(maxFootprint) / 1_048_576))
        print(String(format: "  resident        %.2f MB (peak %.2f MB)",
                     Double(last.resident) / 1_048_576, Double(maxResident) / 1_048_576))
        print(String(format: "  cpu             %.3f %% average (user %.3f s, system %.3f s)",
                     cpu / seconds * 100, last.userTime - first.userTime, last.systemTime - first.systemTime))
        print("  idle wakeups    \(last.wakeups - first.wakeups)")
        fflush(stdout)
    }
}
