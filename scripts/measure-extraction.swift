import AppKit
import Darwin

// One extraction, watched from outside. `measure-extraction.py` builds this and starts it for each one:
//
//     measure-extraction <copy of Stow.app> <first part of the archive> files|window <seconds to wait> [arguments for Stow]
//
// It hands the archive over just as Stow's Finder extension hands over Extract Here, so it needs nothing from the
// app, and a released version can be measured like a new one. Prints one line of JSON, in ms since the click:
//   process   Stow's process started (left out when it was open already)
//   window    a window of Stow's was there that hadn't been before: its progress, or a question
//   files     the result had its place in the folder. Stow puts it there whole, with one rename.
//   done      Stow's hidden folder beside it was gone too: all files have a downloaded archive's mark by then
//   peak      the most memory Stow, its engine and 7-Zip had together, in MB
//   clock     the click, on the clock that signposts use, in ns
// It ends with the files, or for an archive with a password with the window that asks for it. Without either, that
// wasn't there in time.

let arguments = CommandLine.arguments
guard arguments.count >= 5, ["files", "window"].contains(arguments[3]), let patience = Double(arguments[4]) else { exit(64) }
let app = URL(filePath: arguments[1], directoryHint: .isDirectory), archive = URL(filePath: arguments[2])
let folder = archive.deletingLastPathComponent().path

func nanoseconds() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

/// The processes of this copy: Stow, its engine and 7-Zip.
func processes() -> [(pid: pid_t, path: String)] {
    var pids = [pid_t](repeating: 0, count: 4096)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
    var buffer = [CChar](repeating: 0, count: 4096)
    return pids.prefix(max(0, count)).compactMap { pid in
        guard proc_pidpath(pid, &buffer, 4096) > 0 else { return nil }
        let path = String(cString: buffer)
        return path.hasPrefix(app.path + "/") ? (pid, path) : nil
    }
}

func memory(of pid: pid_t) -> UInt64 {
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? usage.ri_phys_footprint : 0
}

func windows(of pid: pid_t) -> Set<Int> {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return Set(all.compactMap { window in
        guard window[kCGWindowOwnerPID as String] as? pid_t == pid, (window[kCGWindowAlpha as String] as? Double ?? 0) > 0,
              let bounds = window[kCGWindowBounds as String] as? [String: Double], (bounds["Height"] ?? 0) > 40 else { return nil }
        return window[kCGWindowNumber as String] as? Int
    })
}

func startOfProcess(_ pid: pid_t) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
}

func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] }
func visible() -> Set<String> { Set(names().filter { !$0.hasPrefix(".") }) }

let main = app.appending(path: "Contents/MacOS/Stow").path
let before = visible()
var stow = processes().first { $0.path == main }?.pid
let wasOpen = stow != nil
let windowsBefore = stow.map(windows(of:)) ?? []

// The request, as `Handoff.send` writes it.
let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
let request: [String: Any] = ["action": "extractHere", "paths": [archive.path], "created": Date.now.timeIntervalSince1970]
let mailbox = NSPasteboard(name: .init("app.stow.handoff.\(token)"))
mailbox.clearContents()
mailbox.setData(try JSONSerialization.data(withJSONObject: request), forType: .init("app.stow.handoff-request"))
let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = false
configuration.addsToRecentItems = false
configuration.arguments = Array(arguments.dropFirst(5))

let clicked = Date.now, clock = nanoseconds()
func sinceClick() -> Double { Double(nanoseconds() - clock) / 1e6 }
NSWorkspace.shared.open([URL(string: "stow://handoff/\(token)")!], withApplicationAt: app, configuration: configuration) { _, error in
    if let error { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
}

var result: [String: Double] = ["clock": Double(clock)]
var peak: UInt64 = 0
var looks = 0
while sinceClick() < patience * 1000 {
    if result["files"] == nil, !visible().subtracting(before).isEmpty { result["files"] = sinceClick() }
    if result["files"] != nil, !names().contains(where: { $0.hasPrefix(".stow-staging-") }) { result["done"] = sinceClick(); break }
    // Looking at processes and windows takes longer than looking into the folder.
    if looks % 8 == 0 {
        let running = processes()
        stow = running.first { $0.path == main }?.pid
        peak = max(peak, running.reduce(0) { $0 + memory(of: $1.pid) })
        if result["window"] == nil, let stow, !windows(of: stow).subtracting(windowsBefore).isEmpty { result["window"] = sinceClick() }
        if result["window"] != nil, arguments[3] == "window" { break }
    }
    looks += 1
    usleep(1_000)
}
if !wasOpen, let stow, let started = startOfProcess(stow) { result["process"] = started.timeIntervalSince(clicked) * 1000 }
result["peak"] = Double(peak) / 1_048_576
print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
