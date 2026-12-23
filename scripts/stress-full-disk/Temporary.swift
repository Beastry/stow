import Foundation

/// Takes the place of Foundation's, so that what Stow and its engine write privately goes to the disk
/// under test.
nonisolated let checkTemporary = URL(filePath: ProcessInfo.processInfo.environment["STOW_CHECK_TEMPORARY"]!, directoryHint: .isDirectory)
nonisolated extension FileManager { var temporaryDirectory: URL { checkTemporary } }
