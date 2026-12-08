import Darwin
import Foundation
import OSLog

/// How long the first archive took to show its files after the process started (#329). Logged
/// once per launch, with counts only:
/// `log stream --predicate 'subsystem == "app.stow.Stow" && category == "launch"'`.
enum LaunchTiming {
    private static let log = Logger(subsystem: "app.stow.Stow", category: "launch")
    private static var reported = false

    /// Called when a Browser first has entries to show; measured after the current frame is
    /// committed, so it includes the first drawing of the rows.
    static func firstListingShown(entries: Int) {
        guard !reported, let started = processStart() else { return }
        reported = true
        DispatchQueue.main.async {
            let elapsed = Int((Date().timeIntervalSince(started) * 1000).rounded())
            log.notice("First listing shown \(elapsed, privacy: .public) ms after launch, \(entries, privacy: .public) entries")
        }
    }

    /// The kernel's start time for this process, before any of the app's own code ran.
    static func processStart() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
