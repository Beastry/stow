import AppKit

/// A stable code for every failure Stow explains, for bug reports: "EXT-120" is "extracting, the
/// archive's data is damaged" in any language and in every version. Never renumber: add new reasons
/// with new numbers. The table lives in ERROR-CODES.md, and `ErrorCodeTests` pins it.
nonisolated struct ErrorCode: Hashable, Sendable, CustomStringConvertible {
    /// What Stow was doing.
    enum Area: String, CaseIterable, Sendable {
        case open = "OPN", extract = "EXT", install = "INS", pack = "PCK", copy = "CPY", verify = "VER", general = "GEN"
    }

    /// Why it failed. Hundreds group causes: 10x the file, 11x passwords, 12x damage, 13x–14x the
    /// destination, 15x the engine, 16x–18x Stow's own rules, 199 anything else.
    enum Reason: Int, CaseIterable, Sendable {
        case notAnArchive = 100
        case noReadAccess = 101
        case missingVolume = 102
        case sourceMissing = 103
        case unsupportedMethod = 104
        case fileGone = 105
        case fileEmpty = 106
        case passwordRequired = 110
        case wrongPassword = 111
        case damagedData = 120
        case damagedStructure = 121
        case diskFull = 130
        case noWriteAccess = 140
        case folderGone = 141
        case engineMissing = 150
        case engineOutdated = 151
        case engineStopped = 152
        case changedOnDisk = 160
        case inputChanged = 161
        case cancelled = 170
        case limit = 180
        case appRunning = 181
        case unknown = 199
    }

    var area: Area
    var reason: Reason

    init(_ area: Area, _ reason: Reason) {
        self.area = area
        self.reason = reason
    }

    var description: String { "\(area.rawValue)-\(reason.rawValue)" }

    /// The code written as "EXT-120"; nil for one this Stow doesn't have.
    init?(_ description: String) {
        let parts = description.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let area = Area(rawValue: String(parts[0])),
              let reason = Int(parts[1]).flatMap(Reason.init(rawValue:)) else { return nil }
        self.init(area, reason)
    }

    /// The engine's own failure, before Stow reads a cause from its words.
    static func reason(for failure: EngineFailure) -> Reason {
        switch failure {
        case .incompatibleVersion: .engineOutdated
        case .engineMissing: .engineMissing
        case .connectionLost: .engineStopped
        case .missingVolume: .missingVolume
        case .notAnArchive: .notAnArchive
        case .passwordRequired, .severalPasswords: .passwordRequired
        case .wrongPassword: .wrongPassword
        case .cancelled: .cancelled
        case .failed: .unknown
        case .changedOnDisk: .changedOnDisk
        case .inputChanged: .inputChanged
        case .diskFull, .workingDiskFull: .diskFull
        case .fileGone: .fileGone
        case .fileEmpty: .fileEmpty
        }
    }
}

extension ErrorCode: Codable {
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let code = ErrorCode(try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown error code")
        }
        self = code
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(description)
    }
}

extension Failure.Operation {
    var area: ErrorCode.Area {
        switch self {
        case .open: .open
        case .extract: .extract
        case .install, .installFonts: .install
        case .pack: .pack
        case .copy: .copy
        case .verify: .verify
        }
    }
}

/// Everything a bug report needs about one failure, as plain text people can paste into an email
/// or an issue. Labels stay in English so whoever reads the report can; the title and advice are
/// what people saw, in their language.
enum ErrorReport {
    /// The 7-Zip that `scripts/fetch-7zip.sh` pins; a test compares it with the one in the app.
    nonisolated static let engineVersion = "26.06"

    /// `text` holds what people saw and the error's own words, so it can name archives, the files
    /// in them, disks and folders. A problem report (`ProblemReport`) never does.
    static func text(for failure: Failure, date: Date = .now, environment: Environment = .current) -> String {
        var lines = ["Stow error \(failure.code)", failure.title]
        if !failure.advice.isEmpty { lines.append(failure.advice) }
        lines.append("")
        if !failure.diagnostic.isEmpty {
            lines.append("Details: " + failure.diagnostic)
        }
        lines.append("Stow \(environment.appVersion) · macOS \(environment.systemVersion) · \(environment.architecture)")
        lines.append("Time: " + Date.ISO8601FormatStyle(timeZone: .current).format(date))
        return lines.joined(separator: "\n")
    }

    nonisolated struct Environment: Codable, Equatable, Sendable {
        var appVersion: String
        var systemVersion: String
        var architecture: String
        var engineVersion = ErrorReport.engineVersion

        static var current: Environment {
            let info = Bundle.main.infoDictionary ?? [:]
            let version = info["CFBundleShortVersionString"] as? String ?? "?"
            let build = info["CFBundleVersion"] as? String ?? "?"
            let system = ProcessInfo.processInfo.operatingSystemVersion
            #if arch(arm64)
            let architecture = architectureName(arm64: true, translated: false)
            #else
            let architecture = architectureName(arm64: false, translated: isTranslated)
            #endif
            return Environment(appVersion: "\(version) (\(build))",
                               systemVersion: "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
                               architecture: architecture)
        }

        /// Stow ships as a universal binary: the x86_64 slice also runs on Apple silicon under
        /// Rosetta (an "Open using Rosetta" Finder setting), which a report should tell apart.
        static func architectureName(arm64: Bool, translated: Bool) -> String {
            if arm64 { return "Apple silicon" }
            return translated ? "Apple silicon (Rosetta)" : "Intel"
        }

        /// `sysctl.proc_translated` is 1 for a process translated by Rosetta, 0 for a native one,
        /// and missing (ENOENT) on Intel Macs.
        static var isTranslated: Bool {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
        }
    }

    /// The error and those under it, outermost first; six at most.
    nonisolated static func chain(of error: any Error) -> [NSError] {
        var chain: [NSError] = []
        var current: NSError? = (error as? EngineError)?.nsError ?? error as NSError
        while let error = current, chain.count < 6 {
            chain.append(error)
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }

    /// The error's own words and every domain and code under it, outermost first:
    /// "No space left on device [NSCocoaErrorDomain 640 → NSPOSIXErrorDomain 28]".
    static func diagnostic(for error: any Error, message: String) -> String {
        let codes = chain(of: error).map { "\($0.domain) \($0.code)" }
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let chain = codes.isEmpty ? "" : "[" + codes.joined(separator: " → ") + "]"
        return [words, chain].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension ErrorReport {
    /// What a failure's "Copy Details" needs: the code to show and the text to copy.
    struct Copyable: Equatable {
        var code: String
        var text: String
        let failure: Failure

        init(_ failure: Failure) {
            self.failure = failure
            code = failure.code.description
            text = failure.report
        }

        func copy(to pasteboard: NSPasteboard = .general) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }
}
