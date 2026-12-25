import Foundation

/// What a failure can tell a problem report without telling whose files they are (#455). Everything
/// here comes from a closed list or is a number, picked out of the error when the failure is made:
/// no text is copied from it, so names, folders, passwords and contents have no way in.
nonisolated struct ProblemFacts: Codable, Equatable, Sendable {
    var format: ProblemFormat?
    /// The error and those under it, outermost first.
    var causes: [ProblemCause] = []
    var messages: [EngineMessage] = []
    /// 7-Zip's "errno=28".
    var systemError: Int?
    var damagedFiles: Int?

    init() {}

    init(_ error: any Error, message: String = "", damage: DamagedFiles? = nil, fileName: String? = nil) {
        format = fileName.flatMap(ProblemFormat.init(fileName:))
        causes = ErrorReport.chain(of: error).map { ProblemCause(domain: $0.domain, code: $0.code) }
        messages = EngineMessage.allCases.filter { message.contains($0.rawValue) }
        systemError = message.firstMatch(of: /errno=([0-9]{1,3})(?![0-9])/).flatMap { Int($0.1) }
            .flatMap { (1...Int(ELAST)).contains($0) ? $0 : nil }
        damagedFiles = damage?.count
    }

    /// Whether both describe the same error; the format may have been filled in since.
    func hasSameError(as other: ProblemFacts) -> Bool {
        var other = other
        other.format = format
        return self == other
    }
}

/// An error's domain and code. The domain is one Stow knows, or "other": a domain is text too.
nonisolated struct ProblemCause: Codable, Equatable, Sendable, CustomStringConvertible {
    static let otherDomain = "other"
    static let domains: Set<String> = [
        EngineError.domain, NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSURLErrorDomain, NSMachErrorDomain,
        "NSFileProviderErrorDomain", "NSFileProviderInternalErrorDomain", "NSItemProviderErrorDomain", "NSXPCConnectionErrorDomain",
        "BRCloudDocsErrorDomain", "CKErrorDomain", "DiskImages2.DiskImages2Error", "Swift.CancellationError",
    ]

    let domain: String
    let code: Int

    init(domain: String, code: Int) {
        self.domain = Self.domains.contains(domain) ? domain : Self.otherDomain
        self.code = code
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(domain: try values.decode(String.self, forKey: .domain), code: try values.decode(Int.self, forKey: .code))
    }

    private enum CodingKeys: CodingKey { case domain, code }

    var description: String { "\(domain) \(code)" }
}

/// 7-Zip's own words and the system's, matched whole. A message also names the file it's about;
/// that part is never kept.
nonisolated enum EngineMessage: String, Codable, CaseIterable, Sendable {
    case dataError = "Data Error"
    case crcFailed = "CRC Failed"
    case headersError = "Headers Error"
    case unexpectedEndOfData = "Unexpected end of data"
    case unexpectedEndOfArchive = "Unexpected end of archive"
    case unconfirmedStart = "Unconfirmed start of archive"
    case dataAfterEnd = "There are data after the end of archive"
    case dataAfterPayload = "There are some data after the end of the payload data"
    case unavailableData = "Unavailable data"
    case unsupportedMethod = "Unsupported Method"
    case missingVolume = "Missing volume"
    case wrongPassword = "Wrong password"
    case encryptedArchive = "Can not open encrypted archive"
    case notAnArchive = "Is not archive"
    case cannotOpenAsArchive = "Cannot open the file as"
    case cannotCreateFile = "Cannot open output file"
    case dangerousLink = "Dangerous link path was ignored"
    case linkOverLink = "Dangerous link via another link was ignored"
    case outOfMemory = "Can't allocate required memory"
    case noSpace = "No space left on device"
    case permissionDenied = "Permission denied"
    case notPermitted = "Operation not permitted"
    case readOnly = "Read-only file system"
    case nameTooLong = "File name too long"
    case inputOutput = "Input/output error"
    case noSuchFile = "No such file or directory"
}

/// An archive's kind, read from the end of its name and written from Stow's own list of types.
nonisolated struct ProblemFormat: Codable, Equatable, Sendable, CustomStringConvertible {
    private static let combined = ["tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lzma", "tar.lz", "tar.lz4", "tar.z"]
    static let known = Set(combined + ArchiveTypes.all.flatMap(\.extensions)).subtracting(["001", "z01", "r00"])

    let name: String
    let isSplit: Bool

    /// Nil when the name doesn't end in a type Stow knows.
    init?(fileName: String) {
        let part = LinkedPart(fileName).flatMap { $0.number > 0 ? $0 : nil }
        let whole = SplitArchive.baseName(fileName) ?? part.map { $0.kind == .zip ? "\($0.stem).zip" : "\($0.stem).rar" }
        let lower = (whole ?? fileName).lowercased()
        let dotted = lower.split(separator: ".").suffix(2).joined(separator: ".")
        guard lower.contains("."), let name = [dotted, (lower as NSString).pathExtension].first(where: Self.known.contains) else { return nil }
        self.name = name
        isSplit = whole != nil
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        isSplit = try values.decode(Bool.self, forKey: .isSplit)
        guard Self.known.contains(name) else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: values, debugDescription: "Unknown format")
        }
    }

    private enum CodingKeys: CodingKey { case name, isSplit }

    var description: String { isSplit ? "\(name), split into parts" : name }
}
