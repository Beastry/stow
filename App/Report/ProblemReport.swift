import AppKit

/// The text of a problem report: what people see in the window, copy, save and paste into an issue,
/// to the letter (#455). In English, so whoever reads the issue can. It's written from a record's
/// closed lists and numbers only; see `ProblemFacts`.
nonisolated enum ProblemReport {
    /// `record` is nil for a problem Stow has no failure for; then it tells the versions.
    static func text(for record: ProblemRecord?, environment: ErrorReport.Environment = .current) -> String {
        var lines = ["Stow problem report"]
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { lines.append("\(label): \(value)") }
        }
        if let record {
            let facts = record.facts
            lines.append("")
            add("Error", "\(record.code) (\(record.code.area.english): \(record.code.reason.english))")
            add("Where", record.place.description)
            add("Format", facts.format?.description)
            add("Progress", record.percent.map { "\($0)%" })
            add("Inside", record.depth > 0 ? "\(record.depth) other archive\(record.depth == 1 ? "" : "s")" : nil)
            add("Stop requested", record.stopRequested ? "yes" : "no")
            add("Engine messages", facts.messages.map(\.rawValue).joined(separator: "; "))
            add("Error codes", facts.causes.map(\.description).joined(separator: " → "))
            add("System error", facts.systemError.map { "errno \($0)" })
            add("Damaged files", facts.damagedFiles.map(String.init))
            add("Time", record.date.formatted(Date.ISO8601FormatStyle(dateTimeSeparator: .space, timeZone: .gmt)
                .year().month().day().time(includingFractionalSeconds: false)) + " UTC")
        }
        let then = record?.environment ?? environment
        lines.append("")
        add("Stow", then.appVersion)
        if then.appVersion != environment.appVersion { add("Stow now", environment.appVersion) }
        add("7-Zip", then.engineVersion)
        add("macOS", then.systemVersion)
        if then.systemVersion != environment.systemVersion { add("macOS now", environment.systemVersion) }
        add("Mac", then.architecture)
        return lines.joined(separator: "\n")
    }

    static let fileName = "Stow Problem Report.txt"

    /// A new issue with the questions to answer, the same for everyone. The report itself isn't in
    /// the address: opening the page would already send it.
    static let newIssue: URL = {
        let body = """
        **What did you do?**


        **What happened, and what did you expect?**


        **Report** (paste it between the lines)
        ```

        ```
        """
        return URL(string: "https://github.com/Beastry/stow/issues/new")!
            .appending(queryItems: [URLQueryItem(name: "body", value: body)])
    }()

    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

extension ErrorCode.Area {
    /// For a report, whatever language Stow is in.
    nonisolated var english: String {
        switch self {
        case .open: "opening"
        case .extract: "extracting"
        case .install: "installing"
        case .pack: "packing"
        case .copy: "copying"
        case .verify: "checking"
        case .general: "general"
        }
    }

    /// What Stow was doing, in the list of problems.
    var title: String {
        switch self {
        case .open: String(localized: "Opening an archive")
        case .extract: String(localized: "Extracting files")
        case .install: String(localized: "Installing from an archive")
        case .pack: String(localized: "Creating an archive")
        case .copy: String(localized: "Copying files")
        case .verify: String(localized: "Checking an archive")
        case .general: String(localized: "Another task")
        }
    }
}

extension ErrorCode.Reason {
    /// The table in ERROR-CODES.md in a few words.
    nonisolated var english: String {
        switch self {
        case .notAnArchive: "not an archive Stow can read"
        case .noReadAccess: "no permission to read the file"
        case .missingVolume: "archive parts are missing"
        case .sourceMissing: "a file to pack is gone"
        case .unsupportedMethod: "unsupported compression method"
        case .fileGone: "the archive is gone"
        case .fileEmpty: "the archive is an empty file"
        case .passwordRequired: "needs a password"
        case .wrongPassword: "wrong password"
        case .damagedData: "damaged data"
        case .damagedStructure: "damaged structure"
        case .diskFull: "not enough space"
        case .noWriteAccess: "can’t write to the destination"
        case .folderGone: "the destination is gone"
        case .engineMissing: "archive engine missing"
        case .engineOutdated: "archive engine out of date"
        case .engineStopped: "archive engine stopped"
        case .changedOnDisk: "the archive changed on disk"
        case .inputChanged: "a file to pack changed"
        case .cancelled: "cancelled"
        case .limit: "one of Stow’s own limits"
        case .appRunning: "the installed app is open"
        case .unknown: "anything else"
        }
    }
}
