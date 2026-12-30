import Foundation
import Testing
@testable import Stow

/// A ZIP whose files have passwords of their own.
///
/// This old encryption checks a password by one byte, so a wrong one gets through about once in 256 times. The
/// file then looks damaged, and when others open with that password Stow says so (`SevenZip.reason`): in nearly
/// every ZIP it's right. A test that expects a question instead failed that often, so such an archive is made again.
enum LockedZIP {
    static func make(_ files: [(name: String, data: Data, password: String)], at url: URL) throws {
        let sevenZip = try #require(SevenZip.bundled()), folder = url.deletingLastPathComponent()
        for file in files { try file.data.write(to: folder.appending(path: file.name)) }
        for _ in 0..<20 {
            try? FileManager.default.removeItem(at: url)
            for file in files {
                let zipped = try run(URL(filePath: "/usr/bin/zip"), ["-q", "-P", file.password, url.lastPathComponent, file.name], in: folder)
                try #require(zipped.status == 0)
            }
            let isClear = try Set(files.map(\.password)).allSatisfy { password in
                let said = try run(sevenZip.executable, ["t", "-p" + password, url.lastPathComponent], in: folder).errors
                return files.allSatisfy { $0.password == password || said.contains("ERROR: Wrong password : \($0.name)\n") }
            }
            if isClear { return }
        }
        Issue.record("No ZIP came out whose files refuse each other's passwords")
    }

    private static func run(_ tool: URL, _ arguments: [String], in folder: URL) throws -> (status: Int32, errors: String) {
        let process = Process(), errors = Pipe()
        process.executableURL = tool
        process.currentDirectoryURL = folder
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let said = try errors.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: said, as: UTF8.self))
    }
}
