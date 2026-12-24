import AppKit
import SwiftUI
import Testing
@testable import Stow

/// How the panels around an archive's files line up, and when Extract All is the main action.
@Suite("Archive panel style")
@MainActor
struct ArchivePanelStyleTests {
    private func archive(_ files: [ArchiveEntry]) -> Archive {
        Archive(name: "Scans 2026.zip", format: .zip, files: files)
    }

    private func entry(_ path: String, folder: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isFolder: folder, size: folder ? 0 : 100, packedSize: folder ? 0 : 50, modified: .now)
    }

    // MARK: - Extract All's accent

    @Test func anEmptyArchiveHasNothingToExtract() {
        #expect(BrowserModel(archive: archive([])).hasNothingToExtract)
        #expect(!BrowserModel(archive: archive([entry("a.txt")])).hasNothingToExtract)
    }

    /// The folder is empty; the archive around it isn't.
    @Test func anEmptyFolderStillLeavesTheArchiveToExtract() {
        let model = BrowserModel(archive: archive([entry("a.txt"), entry("Drafts", folder: true)]))
        model.navigate(to: "Drafts")
        #expect(model.visibleEntries.isEmpty)
        #expect(!model.hasNothingToExtract)
    }

    /// Nothing has come in yet, which isn't the same as nothing being there: the accent would go
    /// and come back as the first entries arrive.
    @Test func anArchiveStillBeingListedIsntEmptyYet() {
        let model = BrowserModel(archive: archive([]), isListing: true)
        #expect(!model.hasNothingToExtract)
        model.applyListing(archive([]), complete: false)
        #expect(!model.hasNothingToExtract)
        model.applyListing(archive([]), complete: true)
        #expect(model.hasNothingToExtract)
    }

    /// Extract All leads in an archive with files that nobody has changed, whichever folder is shown,
    /// and from the first entries on while the rest is still being listed.
    @Test func extractAllLeadsWhileThereIsNothingToSave() {
        let model = BrowserModel(archive: archive([entry("a.txt"), entry("Drafts", folder: true)]))
        #expect(model.leadsWithExtractAll)
        model.navigate(to: "Drafts")
        #expect(model.leadsWithExtractAll)
        #expect(!BrowserModel(archive: archive([])).leadsWithExtractAll)
        let listing = BrowserModel(archive: archive([]), isListing: true)
        #expect(listing.leadsWithExtractAll)
        listing.applyListing(archive([entry("a.txt")]), complete: false)
        #expect(listing.leadsWithExtractAll)
    }

    /// Save is the main action from the first change until it's written, taken back or undone.
    @Test func pendingChangesTakeTheAccentFromExtractAll() {
        let model = BrowserModel(archive: archive([entry("a.txt"), entry("b.txt")]))
        model.editSession.delete(["a.txt"])
        #expect(model.editSession.isEdited)
        #expect(model.leadsWithSaving)
        #expect(!model.leadsWithExtractAll)
        model.editSession.showSavingForDemo(progress: 0.5)
        #expect(!model.leadsWithExtractAll)

        let reverted = BrowserModel(archive: archive([entry("a.txt"), entry("b.txt")]))
        reverted.editSession.delete(["a.txt"])
        reverted.editSession.revert()
        #expect(!reverted.leadsWithSaving)
        #expect(reverted.leadsWithExtractAll)
    }

    /// A save on its own, with no change left pending, still isn't the moment for Extract All.
    @Test func savingAloneTakesTheAccentFromExtractAll() {
        let model = BrowserModel(archive: archive([entry("a.txt")]))
        model.editSession.showSavingForDemo(progress: 0.5)
        #expect(!model.editSession.isEdited)
        #expect(!model.leadsWithExtractAll)
    }

    /// The archive changed on disk under unsaved changes: Save a Copy… has the accent.
    @Test func saveACopyTakesTheAccentFromExtractAll() {
        let model = BrowserModel(archive: archive([entry("a.txt"), entry("b.txt")]))
        model.editSession.rename("a.txt", to: "c.txt")
        model.editSession.revealExternalChangeForDemo()
        #expect(model.editSession.showsExternalChange)
        #expect(!model.leadsWithExtractAll)
    }

    // MARK: - Notice cards

    /// How far a view's first and last drawn columns are from its sides, in points.
    private func drawnInsets(_ view: some View, width: CGFloat = 480) throws -> (leading: CGFloat, trailing: CGFloat) {
        let renderer = ImageRenderer(content: view.frame(width: width))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        func isDrawn(_ x: Int) -> Bool {
            (0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.02 }
        }
        let first = try #require((0..<bitmap.pixelsWide).first(where: isDrawn))
        let last = try #require((0..<bitmap.pixelsWide).last(where: isDrawn))
        return (CGFloat(first) / 2, CGFloat(bitmap.pixelsWide - 1 - last) / 2)
    }

    /// Under the Browser's path capsule, both cards start and end where the capsule's row does.
    /// Glance's header brings its own inset, so there they fill what they're given.
    @Test(arguments: [ArchiveNotices.Placement.browser, .glance])
    func noticeCardsLineUpWithThePath(_ placement: ArchiveNotices.Placement) throws {
        let inset = placement == .browser ? FloatingGlass.edgeInset : 0
        let finding = CheckupFinding(severity: .caution, title: "Format mismatch", detail: "It’s a RAR archive.")
        let model = BrowserModel(archive: archive([entry("a.txt")]))
        model.sourceAccessNotice = AppState.unsavedSourceAccess(CocoaError(.fileWriteUnknown))
        for insets in [try drawnInsets(ArchiveNotices(findings: [finding], placement: placement)),
                       try drawnInsets(SourceAccessNotice(model: model, placement: placement))] {
            #expect(abs(insets.leading - inset) <= 0.5)
            #expect(abs(insets.trailing - inset) <= 0.5)
        }
    }
}
