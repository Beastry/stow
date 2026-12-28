import Foundation
import Darwin
import Testing
@testable import Stow

@Suite("Exclusive publication")
struct ExclusivePublicationTests {
    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("source"), root.appendingPathComponent("target"))
    }

    @Test func nativeDirectoryRollbackRestoresUnchangedTree() throws {
        try fixture { source, target in
            let nested = source.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("unchanged".utf8).write(to: nested.appendingPathComponent("file"))
            try FileManager.default.createSymbolicLink(atPath: nested.appendingPathComponent("link").path, withDestinationPath: "file")
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target)
            #expect(!receipt.usedCopyFallback)
            try receipt.rollbackSynchronously()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try String(contentsOf: nested.appendingPathComponent("file"), encoding: .utf8) == "unchanged")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: nested.appendingPathComponent("link").path) == "file")
        }
    }

    @Test func nativeDirectoryRollbackRetainsModifiedNestedFile() throws {
        try fixture { source, target in
            let nested = source.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("original".utf8).write(to: nested.appendingPathComponent("file"))
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target)
            let published = target.appendingPathComponent("nested/file")
            let handle = try FileHandle(forWritingTo: published)
            try handle.write(contentsOf: Data("modified".utf8)); try handle.close()
            do { try receipt.rollbackSynchronously(); Issue.record("Expected retained modified tree") }
            catch ExclusivePublication.Failure.rollbackIncomplete(let paths) { #expect(paths.contains(target)) }
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(try String(contentsOf: published, encoding: .utf8) == "modified")
        }
    }

    @Test func nativeDirectoryRollbackRetainsAddedNestedChild() throws {
        try fixture { source, target in
            try FileManager.default.createDirectory(at: source.appendingPathComponent("nested"), withIntermediateDirectories: true)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target)
            let added = target.appendingPathComponent("nested/foreign")
            try Data("foreign".utf8).write(to: added)
            do { try receipt.rollbackSynchronously(); Issue.record("Expected retained added child") }
            catch ExclusivePublication.Failure.rollbackIncomplete(let paths) { #expect(paths.contains(target)) }
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(try String(contentsOf: added, encoding: .utf8) == "foreign")
        }
    }

    @Test func nativeDirectoryRollbackRetainsTreeWithRemovedNestedChild() throws {
        try fixture { source, target in
            try FileManager.default.createDirectory(at: source.appendingPathComponent("nested"), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: source.appendingPathComponent("nested/file"))
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target)
            try FileManager.default.removeItem(at: target.appendingPathComponent("nested/file"))
            #expect(throws: ExclusivePublication.Failure.self) { try receipt.rollbackSynchronously() }
            #expect(FileManager.default.fileExists(atPath: target.path))
            #expect(!FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func fallbackCopiesBytesAndPreservesSourceThenRollsBack() throws {
        try fixture { source, target in
            let bytes = Data(repeating: 73, count: 2_500_000)
            try bytes.write(to: source)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            #expect(receipt.usedCopyFallback)
            #expect(try Data(contentsOf: source) == bytes)
            #expect(try Data(contentsOf: target) == bytes)
            try receipt.rollbackSynchronously()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try Data(contentsOf: source) == bytes)
        }
    }

    private nonisolated static func consumeCompanion(of output: URL) throws {
        let companion = output.deletingLastPathComponent().appendingPathComponent("._" + output.lastPathComponent)
        try FileManager.default.removeItem(at: companion)
    }

    @Test(arguments: [false, true])
    func consumedEmptyCompanionsPermitCopyMetadataAndRollback(directory: Bool) throws {
        try fixture { source, target in
            let original = directory ? source.appendingPathComponent("nested/file") : source
            let copied = directory ? target.appendingPathComponent("nested/file") : target
            if directory {
                try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let bytes = Data("payload with metadata".utf8)
            try bytes.write(to: original)
            let attribute = Array("preserved attribute".utf8)
            #expect(attribute.withUnsafeBytes {
                setxattr(original.path, "com.stow.consumed-companion", $0.baseAddress, attribute.count, 0, 0)
            } == 0)
            let options = ExclusivePublication.Options(forceCopy: true, forceMetadataCompanions: true,
                                                       didCreateOutput: { try Self.consumeCompanion(of: $0) })
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            #expect(try Data(contentsOf: copied) == bytes)
            #expect(try Data(contentsOf: original) == bytes)
            var restored = [UInt8](repeating: 0, count: attribute.count)
            #expect(getxattr(copied.path, "com.stow.consumed-companion", &restored, restored.count, 0, 0) == attribute.count)
            #expect(restored == attribute)
            try receipt.rollbackSynchronously()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try Data(contentsOf: original) == bytes)
        }
    }

    @Test func foreignCompanionAppearingAfterConsumptionIsRetainedWithoutMetadataCopy() throws {
        try fixture { source, target in
            let bytes = Data(repeating: 3, count: 1_000)
            let foreign = Data("foreign companion".utf8)
            let companion = target.deletingLastPathComponent().appendingPathComponent("._" + target.lastPathComponent)
            try bytes.write(to: source)
            let options = ExclusivePublication.Options(forceCopy: true, forceMetadataCompanions: true,
                                                       didCopyChunk: { _ in try foreign.write(to: companion, options: .withoutOverwriting) },
                                                       didCreateOutput: { try Self.consumeCompanion(of: $0) })
            do {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
                Issue.record("Expected refusal of a newly appearing companion")
            } catch ExclusivePublication.Failure.rollbackIncomplete(let paths) {
                #expect(paths.contains(companion))
                #expect(paths.contains(target))
            }
            #expect(try Data(contentsOf: companion) == foreign)
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try Data(contentsOf: source) == bytes)
        }
    }

    @Test func disappearanceAfterAnObservedCompanionRemainsARefusal() throws {
        try fixture { source, target in
            let bytes = Data("unchanged source".utf8)
            try bytes.write(to: source)
            let options = ExclusivePublication.Options(forceCopy: true, forceMetadataCompanions: true,
                                                       didCopyChunk: { _ in try Self.consumeCompanion(of: target) })
            #expect(throws: ExclusivePublication.Failure.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try Data(contentsOf: source) == bytes)
        }
    }

    @Test func preexistingMetadataCompanionIsNeverOverwritten() throws {
        try fixture { source, target in
            let companion = target.deletingLastPathComponent().appendingPathComponent("._" + target.lastPathComponent)
            let foreign = Data("existing metadata payload".utf8)
            try Data("incoming".utf8).write(to: source)
            try foreign.write(to: companion)
            #expect(throws: ExclusivePublication.Failure.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target,
                    options: .init(forceCopy: true, forceMetadataCompanions: true))
            }
            #expect(try Data(contentsOf: companion) == foreign)
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func cancellationAfterCompanionConsumptionRemovesOwnedOutput() throws {
        try fixture { source, target in
            let bytes = Data(repeating: 5, count: 1_000)
            try bytes.write(to: source)
            let options = ExclusivePublication.Options(forceCopy: true, forceMetadataCompanions: true,
                                                       didCopyChunk: { _ in throw CancellationError() },
                                                       didCreateOutput: { try Self.consumeCompanion(of: $0) })
            #expect(throws: CancellationError.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try Data(contentsOf: source) == bytes)
        }
    }

    @Test func exclusiveCreationRefusesFileAndDirectoryCollisions() throws {
        for directory in [false, true] {
            try fixture { source, target in
                try Data("source".utf8).write(to: source)
                if directory { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
                else { try Data("existing".utf8).write(to: target) }
                do {
                    _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
                    Issue.record("Expected a collision")
                } catch ExclusivePublication.Failure.collision { }
                #expect(FileManager.default.fileExists(atPath: target.path))
                if !directory { #expect(try String(contentsOf: target, encoding: .utf8) == "existing") }
            }
        }
    }

    @Test func racingWriterWinsWithoutBeingOverwritten() throws {
        try fixture { source, target in
            try Data("incoming".utf8).write(to: source)
            let options = ExclusivePublication.Options(forceCopy: true, checkCancellation: {
                if !FileManager.default.fileExists(atPath: target.path) {
                    try Data("racing writer".utf8).write(to: target, options: .withoutOverwriting)
                }
            })
            do {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
                Issue.record("Expected collision with racing writer")
            } catch ExclusivePublication.Failure.collision { }
            #expect(try String(contentsOf: target, encoding: .utf8) == "racing writer")
            #expect(try String(contentsOf: source, encoding: .utf8) == "incoming")
        }
    }

    @Test func cancellationDuringBoundedCopyRemovesOnlyOwnedOutput() throws {
        try fixture { source, target in
            let bytes = Data(repeating: 9, count: 3_000_000)
            try bytes.write(to: source)
            let options = ExclusivePublication.Options(forceCopy: true, didCopyChunk: { _ in throw CancellationError() })
            #expect(throws: CancellationError.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try Data(contentsOf: source) == bytes)
        }
    }

    @Test func rollbackRetainsModifiedFile() throws {
        try fixture { source, target in
            try Data("original".utf8).write(to: source)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            let handle = try FileHandle(forWritingTo: target)
            try handle.write(contentsOf: Data("changed!".utf8)); try handle.close()
            #expect(throws: ExclusivePublication.Failure.self) { try receipt.rollbackSynchronously() }
            #expect(try String(contentsOf: target, encoding: .utf8) == "changed!")
        }
    }

    @Test func rollbackRetainsForeignReplacement() throws {
        try fixture { source, target in
            try Data("original".utf8).write(to: source)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            try Data("foreign".utf8).write(to: target, options: .atomic)
            #expect(throws: ExclusivePublication.Failure.self) { try receipt.rollbackSynchronously() }
            #expect(try String(contentsOf: target, encoding: .utf8) == "foreign")
        }
    }

    @Test func directoryRollbackKeepsUnknownChildrenAndReportsPartialPath() throws {
        try fixture { source, target in
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            try Data("owned".utf8).write(to: source.appendingPathComponent("owned"))
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            try Data("foreign".utf8).write(to: target.appendingPathComponent("foreign"))
            do { try receipt.rollbackSynchronously(); Issue.record("Expected retained directory") }
            catch ExclusivePublication.Failure.rollbackIncomplete(let paths) { #expect(paths.contains(target)) }
            #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("owned").path))
            #expect(try String(contentsOf: target.appendingPathComponent("foreign"), encoding: .utf8) == "foreign")
        }
    }

    @Test func fallbackRefusesSymlinksWithoutFollowingThem() throws {
        try fixture { source, target in
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: source.deletingLastPathComponent())
            #expect(throws: ExclusivePublication.Failure.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func nativeRenamePreservesSymlinkAndCanRollBack() throws {
        try fixture { source, target in
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: source.deletingLastPathComponent())
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target)
            #expect(!receipt.usedCopyFallback)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == source.deletingLastPathComponent().path)
            try receipt.rollbackSynchronously()
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: source.path) == source.deletingLastPathComponent().path)
        }
    }

    // MARK: - Disks without an exclusive rename: USB sticks with exFAT or FAT32

    /// `scripts/stress-full-disk.sh` and `scripts/check-release-build.py` do this on such disks.
    private static let reserving = ExclusivePublication.Options(forceReservation: true)

    @Test func takingTheNameFirstMovesEverythingThereIsAndCanRollBack() throws {
        try fixture { source, target in
            let nested = source.appendingPathComponent("nested"), link = nested.appendingPathComponent("link")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: nested.appendingPathComponent("file"))
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "file")
            #expect(chmod(nested.path, 0o750) == 0)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: Self.reserving)
            #expect(!receipt.usedCopyFallback)
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path + "/nested/link") == "file")
            #expect(try FileManager.default.attributesOfItem(atPath: target.path + "/nested")[.posixPermissions] as? Int == 0o750)
            try receipt.rollbackSynchronously()
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try String(contentsOf: nested.appendingPathComponent("file"), encoding: .utf8) == "x")
        }
    }

    @Test func takingTheNameFirstMovesFilesAndLinks() throws {
        try fixture { source, target in
            try Data("x".utf8).write(to: source)
            _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: Self.reserving)
            #expect(try String(contentsOf: target, encoding: .utf8) == "x")
        }
        try fixture { source, target in
            try FileManager.default.createSymbolicLink(atPath: source.path, withDestinationPath: "nowhere")
            _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: Self.reserving)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == "nowhere")
        }
    }

    /// An empty folder is the one thing a rename would replace.
    @Test(arguments: [true, false], ["empty folder", "folder", "empty file", "file", "link"])
    func aNameThatIsTakenIsNeverTakenOver(isFolder: Bool, existing: String) throws {
        let manager = FileManager.default
        try fixture { source, target in
            if isFolder { try manager.createDirectory(at: source, withIntermediateDirectories: false) } else { try Data("new".utf8).write(to: source) }
            switch existing {
            case "empty folder", "folder":
                try manager.createDirectory(at: target, withIntermediateDirectories: false)
                if existing == "folder" { try Data().write(to: target.appendingPathComponent("theirs")) }
            case "link": try manager.createSymbolicLink(atPath: target.path, withDestinationPath: "nowhere")
            default: try Data((existing == "file" ? "theirs" : "").utf8).write(to: target)
            }
            var before = stat(), after = stat()
            #expect(lstat(target.path, &before) == 0)
            let error = #expect(throws: ExclusivePublication.Failure.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: Self.reserving)
            }
            guard case .collision = error else { Issue.record("\(String(describing: error))"); return }
            #expect(lstat(target.path, &after) == 0 && before.st_ino == after.st_ino && before.st_size == after.st_size)
            #expect(manager.fileExists(atPath: source.path))
        }
    }

    /// Between taking the name and the rename, another app can still write there.
    @Test(arguments: [true, false]) func whatAnotherAppPutsUnderTheNameStays(isFolder: Bool) throws {
        try fixture { source, target in
            if isFolder {
                try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            } else {
                try Data("new".utf8).write(to: source)
            }
            let theirs = isFolder ? target.appendingPathComponent("theirs") : target
            let options = ExclusivePublication.Options(forceReservation: true, didReserve: { _ in try Data("theirs".utf8).write(to: theirs) })
            let error = #expect(throws: ExclusivePublication.Failure.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            }
            guard case .collision = error else { Issue.record("\(String(describing: error))"); return }
            #expect(try String(contentsOf: theirs, encoding: .utf8) == "theirs")
            #expect(FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test(arguments: [true, false]) func aNameThatWasTakenForNothingIsGivenBack(isFolder: Bool) throws {
        try fixture { source, target in
            if isFolder {
                try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            } else {
                try Data("new".utf8).write(to: source)
            }
            let options = ExclusivePublication.Options(forceReservation: true, didReserve: { _ in throw CancellationError() })
            #expect(throws: CancellationError.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: options)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func respellingLeavesOtherDisksAsTheyAre() throws {
        try fixture { source, _ in
            let written = source.path + "/U\u{308}ber.md"
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            #expect(FileManager.default.createFile(atPath: written, contents: Data("x".utf8)))
            #expect(!ExFATNames.isExFAT(source.path))
            ExFATNames.respell(in: source)
            #expect(try String(contentsOfFile: written, encoding: .utf8) == "x")
            #expect(ExFATNames.remove(source) && !FileManager.default.fileExists(atPath: source.path))
            #expect(!ExFATNames.remove(source))
        }
    }

    @Test func explicitHelperPayloadIsNeverFilteredByPrefix() throws {
        try fixture { source, target in
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            let bytes = Data("explicit arbitrary helper".utf8)
            try bytes.write(to: source.appendingPathComponent("._payload"))
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            #expect(try Data(contentsOf: target.appendingPathComponent("._payload")) == bytes)
            try receipt.rollbackSynchronously()
        }
    }

    @Test func replacementOfExplicitHelperDuringCancelledCopyIsRetained() throws {
        try fixture { source, target in
            let helper = source.deletingLastPathComponent().appendingPathComponent("._selected")
            let published = target.deletingLastPathComponent().appendingPathComponent("._published")
            try Data(repeating: 7, count: 2_000_000).write(to: helper)
            let foreign = Data("foreign helper replacement".utf8)
            let options = ExclusivePublication.Options(forceCopy: true, didCopyChunk: { _ in
                try foreign.write(to: published, options: .atomic)
                throw CancellationError()
            })
            do {
                _ = try ExclusivePublication.publishSynchronously(source: helper, to: published, options: options)
                Issue.record("Expected retained replacement")
            } catch ExclusivePublication.Failure.rollbackIncomplete(let paths) { #expect(paths.contains(published)) }
            #expect(try Data(contentsOf: published) == foreign)
            #expect(try Data(contentsOf: helper) == Data(repeating: 7, count: 2_000_000))
        }
    }

    @Test func semanticCompanionRequiresAppleDoubleAndCorroboratedPairedAttributes() throws {
        try fixture { source, target in
            let fork = Data("resource fork payload".utf8)
            try Data("file".utf8).write(to: source)
            #expect(fork.withUnsafeBytes { setxattr(source.path, "com.apple.ResourceFork", $0.baseAddress, fork.count, 0, 0) } == 0)
            let companion = source.deletingLastPathComponent().appendingPathComponent("._source")
            #expect(copyfile(source.path, companion.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_METADATA)) == 0)
            let helper = try Data(contentsOf: companion)
            let parent = open(source.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
            defer { close(parent) }
            #expect(try ExclusivePublication.isSemanticCompanion("._source", parent: parent, requireExFAT: false))
            try Data("arbitrary helper".utf8).write(to: companion)
            #expect(try !ExclusivePublication.isSemanticCompanion("._source", parent: parent, requireExFAT: false))
            try helper.write(to: companion)
            try FileManager.default.removeItem(at: source)
            #expect(try !ExclusivePublication.isSemanticCompanion("._source", parent: parent, requireExFAT: false))
            _ = target
        }
    }

    @Test func semanticCompanionRejectsExtraUnmatchedAttributesAndUnknownPayload() throws {
        try fixture { source, _ in
            try Data("source".utf8).write(to: source)
            let value = Array("extra attribute".utf8)
            #expect(value.withUnsafeBytes { setxattr(source.path, "com.stow.extra", $0.baseAddress, value.count, 0, 0) } == 0)
            let companion = source.deletingLastPathComponent().appendingPathComponent("._source")
            #expect(copyfile(source.path, companion.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_METADATA)) == 0)
            let packed = try Data(contentsOf: companion)
            let parent = open(source.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
            defer { close(parent) }
            #expect(try ExclusivePublication.isSemanticCompanion("._source", parent: parent, requireExFAT: false))
            #expect(removexattr(source.path, "com.stow.extra", 0) == 0)
            #expect(try !ExclusivePublication.isSemanticCompanion("._source", parent: parent, requireExFAT: false))

            var unknownEntry = packed
            unknownEntry[29] = 10 // Unknown AppleDouble entry instead of Finder info.
            #expect(ExclusivePublication.strictCompanionAttributes(in: unknownEntry) == nil)
            var unknownPayload = packed
            unknownPayload.append(0x77)
            #expect(ExclusivePublication.strictCompanionAttributes(in: unknownPayload) == nil)
            if let marker = packed.range(of: Data([0x41, 0x54, 0x54, 0x52])) {
                var partialTable = packed
                partialTable[marker.lowerBound + 34] = 0x7f
                partialTable[marker.lowerBound + 35] = 0xff
                #expect(ExclusivePublication.strictCompanionAttributes(in: partialTable) == nil)
            } else { Issue.record("Packed fixture has no attribute table") }
        }
    }

    @Test func synchronousCancellationAcceptsLocalMutableState() throws {
        try fixture { source, target in
            try Data(repeating: 1, count: 2_000_000).write(to: source)
            var checks = 0
            #expect(throws: CancellationError.self) {
                _ = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true), checkCancellation: {
                    checks += 1
                    if checks == 4 { throw CancellationError() }
                })
            }
            #expect(checks == 4)
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func fallbackPreservesModeTimestampAndExtendedAttribute() throws {
        try fixture { source, target in
            try Data("metadata".utf8).write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: source.path)
            let value = Array("attribute".utf8)
            #expect(value.withUnsafeBytes { setxattr(source.path, "com.stow.publication-test", $0.baseAddress, value.count, 0, 0) } == 0)
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            var original = stat(), copied = stat()
            #expect(lstat(source.path, &original) == 0); #expect(lstat(target.path, &copied) == 0)
            #expect(original.st_mode == copied.st_mode)
            #expect(original.st_mtimespec.tv_sec == copied.st_mtimespec.tv_sec)
            var result = [UInt8](repeating: 0, count: value.count)
            #expect(getxattr(target.path, "com.stow.publication-test", &result, result.count, 0, 0) == value.count)
            #expect(result == value)
            receipt.commit()
        }
    }

    @Test func quarantineMayDifferOnlyInItsCreationTime() {
        func matches(_ source: String, _ output: String) -> Bool {
            ExclusivePublication.quarantineMatchesExceptTime(Array(source.utf8), Array(output.utf8))
        }
        #expect(matches("0086;6b192127;Stow;", "0086;6b192127;Stow;"))
        #expect(matches("0086;6b192127;Stow;", "0086;6b192129;Stow;"))
        #expect(matches("0083;6b192127;Safari;8E4C1B2A-9F7D-4E5A-B1C3-2D6F0A9E8B71", "0083;6b19212a;Safari;8E4C1B2A-9F7D-4E5A-B1C3-2D6F0A9E8B71"))
        #expect(!matches("0083;6b192127;Stow;", "0086;6b192127;Stow;"), "flags must match")
        #expect(!matches("0086;6b192127;Stow;", "0086;6b192127;Other;"), "the agent must match")
        #expect(!matches("0083;6b192127;Safari;8E4C1B2A-9F7D-4E5A-B1C3-2D6F0A9E8B71", "0083;6b192127;Safari;"), "the download event must match")
        #expect(!matches("0086;6b192127;Stow;", "0086;6b192127;Stow"), "the field count must match")
        #expect(!matches("0086;6b192127;Stow;", "0086;later;Stow;"), "the time must be hexadecimal")
        #expect(!matches("0086;6b192127;Stow;", "0086;;Stow;"))
        #expect(!matches("0086", "0086"), "a value without a time is compared exactly elsewhere")
    }

    /// The sandbox stamps each new file in Stow's container with its own quarantine and creation
    /// time, which copyfile can't replace. A copy made in a later second must still publish, keeping
    /// the source's flags and agent. On CI this failed whenever the clock ticked between the two.
    @Test func fallbackCopyMadeInALaterSecondKeepsTheSandboxQuarantine() throws {
        func quarantine(_ url: URL) -> [Substring]? {
            var value = [UInt8](repeating: 0, count: 1024)
            let size = getxattr(url.path, ExclusivePublication.quarantineKey, &value, value.count, 0, 0)
            guard size >= 0 else { return nil }
            return String(decoding: value.prefix(size), as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
        }
        try fixture { source, target in
            try Data("stamped by the sandbox".utf8).write(to: source)
            let written = time(nil)
            while time(nil) <= written { usleep(5_000) }
            let receipt = try ExclusivePublication.publishSynchronously(source: source, to: target, options: .init(forceCopy: true))
            #expect(try Data(contentsOf: target) == Data("stamped by the sandbox".utf8))
            if let original = quarantine(source) {
                let copied = try #require(quarantine(target), "the copy must stay quarantined")
                #expect(copied.count == original.count)
                #expect(copied.first == original.first)
                #expect(copied.dropFirst(2).elementsEqual(original.dropFirst(2)))
            }
            receipt.commit()
        }
    }
}
