import Foundation

/// Everything the Pack window has decided by the time Pack is clicked, as values. The jobs made from
/// it hold their own copies, so a preset that's edited or deleted afterwards, a changed default or
/// the next Pack window can't reach one that's waiting, running or tried again (#448).
struct PackPlan {
    /// What goes in: the items chosen, with or without the person's rules applied.
    var request: PackRequest
    var options: PackOptions
    var password = ""
    var comment = ""
    var overrides: [String: String] = [:]
    /// Settings › Packing's CPU limit, for a job without its own.
    var threads: Int?
    /// One archive's name, without its extension.
    var name: String
    /// What names each of several archives.
    var naming = PackNaming.plain
    var destination: URL
    /// Keeps a preset's folder writable until the job is done with it.
    var access: PackDestinationAccess?
    var conflict = ArchiveCreation.Conflict.keepBoth

    /// Everything in one archive. `report` is what the window showed for it, if there was one.
    func job(_ report: PackReport? = nil) -> PackController.Job {
        var job = job(named: name, report ?? request.report(options: options, password: password, overrides: overrides))
        job.conflict = conflict
        job.cleanupDirectory = request.cleanupDirectory
        job.cleanupOnlyOnSuccess = request.cleanupOnlyOnSuccess
        return job
    }

    /// One archive per item. The queue looks after the temporary source itself.
    func separateJobs() -> [PackController.Job] {
        request.separateReports(options: options, password: password, overrides: overrides, naming: naming)
            .map { job(named: $0, $1) }
    }

    private func job(named name: String, _ report: PackReport) -> PackController.Job {
        PackController.Job(items: report.items, totalBytes: report.totalBytes, attributes: options.effectiveKeepsMacMetadata,
                           request: createRequest(named: name), name: name, destination: destination, access: access)
    }

    private func createRequest(named name: String) -> CreateRequest {
        let format = options.format
        var request = CreateRequest(
            operationID: UUID().uuidString,
            archiveName: name,
            format: format,
            level: options.level,
            password: options.usesPassword ? password : nil,
            volumeSize: options.split.isNone || options.partCount != nil ? nil : options.split.rawValue,
            keepsMacMetadata: options.effectiveKeepsMacMetadata,
            verify: options.verify,
            threads: options.effectiveThreads(global: threads),
            diskImageFilesystem: format == .dmg ? options.diskImageFilesystem : .hfsPlus,
            diskImageApplicationsLink: format == .dmg && options.diskImageApplicationsLink,
            diskImageFinderChrome: format == .dmg && options.diskImageFinderChrome
        )
        request.encryptFilenames = format == .sevenZip && options.encryptFilenames
        request.partCount = format.supportsPartCount ? options.partCount : nil
        request.archiveComment = options.storedZipComment(comment)
        return request
    }
}
