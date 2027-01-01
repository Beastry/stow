import Foundation

/// What Stow says of an archive that may have held more than it can read.
nonisolated extension ArchiveEnd {
    var title: String {
        switch self {
        case .unmarked: String(localized: "This TAR has no end mark")
        case .damaged: String(localized: "This TAR is damaged")
        case .moreFiles: String(localized: "More files after the archive’s end")
        case .moreData: String(localized: "More data after the archive’s end")
        }
    }

    /// In Archive Info, of the files in the window.
    var listed: String {
        switch self {
        case .unmarked: String(localized: "All the files listed here are whole. Some tools leave the mark out, but if the archive was cut off, there were more files after these.")
        case .damaged: String(localized: "Stow can’t read past the damage. Files that came after it aren’t listed here.")
        case .moreFiles: String(localized: "This archive ends after the files listed here, but more follow. That happens when one archive is added to another, or when it’s damaged.")
        case .moreData: String(localized: "Something follows that Stow can’t read: a signature, for example, or a damaged part of the file.")
        }
    }

    /// Of an extraction, whose files are there.
    var extracted: String {
        switch self {
        case .unmarked: String(localized: "All the files in it were extracted. Some tools leave the mark out, but if the archive was cut off, there were more files after these. The original archive was kept.")
        case .damaged: String(localized: "The files before the damage were extracted. Files that came after it weren’t. The original archive was kept.")
        case .moreFiles: String(localized: "The files before its end were extracted, but more follow. That happens when one archive is added to another, or when it’s damaged. The original archive was kept.")
        case .moreData: String(localized: "What came before it was extracted. Something follows that Stow can’t read: a signature, for example, or a damaged part of the file. The original archive was kept.")
        }
    }

    /// Of a check that found nothing wrong up to the end.
    var checked: String {
        switch self {
        case .unmarked, .damaged, .moreFiles: String(localized: "Stow read this archive to its end without errors. The files after that weren’t checked.")
        case .moreData: String(localized: "Stow read the file to its end without errors. What follows is something it can’t read: a signature, for example, or a damaged part of the file.")
        }
    }
}
