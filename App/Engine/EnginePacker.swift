import Foundation

/// Finder's Quick Compress and the Services menu, through the same creation engine as the Pack
/// sentence: the supplied defaults snapshot, recipient-specific names and helper-file policy.
struct EnginePacker: ArchivePacking {
    @discardableResult
    func pack(_ items: [URL], options: PackOptions, to archive: URL,
              onProgress: @escaping @Sendable (Double) -> Void) async throws(EngineError) -> [URL] {
        // Nothing is on screen to say so first, so rules that can't be read stop this (#446).
        guard options.exclusions.isReadable else {
            throw EngineError(.failed, String(localized: "Stow can’t read your rules for what to leave out. Check them in Settings › Packing."))
        }
        let request: PackRequest
        do {
            request = try await PackRequest.gather(items, exclusions: options.exclusions)
        } catch { throw EngineError(.cancelled) }
        guard !request.files.isEmpty else { throw EngineError(.failed, String(localized: "There’s nothing here to compress.")) }
        let report = request.report(options: options)
        guard !report.isEmptiedByRules else {
            throw EngineError(.failed, String(localized: "Your rules leave out everything inside \(report.emptiedNames). Change them in Settings › Packing, or choose Compress with Stow… to pack without them."))
        }
        // Links that only Macs and Linux can follow are left out for others, and may be all there is.
        guard !report.included.isEmpty else { throw EngineError(.failed, String(localized: "There’s nothing here to compress.")) }
        let name = Self.archiveName(for: archive, format: options.format)
        let keepsMetadata = options.effectiveKeepsMacMetadata
        var create = CreateRequest(operationID: UUID().uuidString, archiveName: name, format: options.format,
                                   level: options.level, password: nil, volumeSize: nil,
                                   keepsMacMetadata: keepsMetadata, verify: options.verify,
                                   threads: options.effectiveThreads(global: PackPreferences.threads))
        create.encryptFilenames = options.format == .sevenZip && options.encryptFilenames
        return try await ArchiveCreation.run(report.items, totalBytes: report.totalBytes, attributes: keepsMetadata,
                                             request: create, named: name, in: archive.deletingLastPathComponent(),
                                             onProgress: onProgress).placed
    }

    /// Remove the complete format suffix, including compound extensions such as .tar.xz.
    static func archiveName(for archive: URL, format: PackFormat) -> String {
        let name = archive.lastPathComponent
        let suffix = "." + format.fileExtension
        return name.lowercased().hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
    }
}
