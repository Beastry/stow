import AppKit
import SwiftUI
import Testing
@testable import Stow

/// The keyboard in the Tray's list, and lists with very many rows: opening a Tray of 1,600 files took 2 s,
/// and each arrow key in it 0.6 s.
@Suite("Tray list", .serialized)
@MainActor
struct TrayListTests {
    @MainActor
    private final class Bench {
        let app = AppState()
        var tray: TrayController { app.tray }
        let window: TestWindow
        let list: NSScrollView

        init(_ items: [TrayItem]) async throws {
            app.tray.items = items
            app.tray.isPresented = true // its rows are there only then
            window = TestWindow(TrayView(tray: app.tray).environment(app), size: CGSize(width: 348, height: 488))
            try await window.orderIn()
            list = try #require(window.descendant(NSScrollView.self))
            try window.focus(list)
            try await window.settle()
        }

        convenience init(count: Int) async throws {
            try await self.init((1...count).map { TrayItem(name: "File \($0).txt", size: 1) })
        }

        /// Where the selected row is, when it's only one.
        var selected: Int? {
            tray.selection.count == 1 ? tray.visibleItems.firstIndex { tray.selection.contains($0.id) } : nil
        }
        var offset: CGFloat { list.contentView.bounds.minY }
        var height: CGFloat { list.documentView?.frame.height ?? 0 }

        /// All of the row is on show. All rows are as high.
        func shows(_ row: Int) -> Bool {
            let pitch = height / CGFloat(tray.visibleItems.count), top = CGFloat(row) * pitch
            return top >= offset - 6 && top + pitch <= offset + list.contentView.bounds.height + 6
        }

        /// The window goes to the pointer, which stays where it is: with its bottom strip under it, or clear of it.
        func place(underThePointer: Bool) async throws {
            let frame = try #require(list.window).frame, pointer = NSEvent.mouseLocation
            list.window?.setFrameOrigin(underThePointer ? NSPoint(x: pointer.x - frame.width / 2, y: pointer.y - 40)
                                                        : NSPoint(x: pointer.x + 50, y: pointer.y + 50))
            for _ in 0..<3 { try await window.settle() }
        }

        func scroll(to y: CGFloat) async throws {
            list.contentView.scroll(to: NSPoint(x: 0, y: y))
            list.reflectScrolledClipView(list.contentView)
            for _ in 0..<3 { try await window.settle() }
        }

        func close() {
            window.close()
            tray.items = []
        }
    }

    /// The arrow keys selected rows below the fold and left them there, out of sight. Later that was so for one
    /// row in each direction, while the pointer was over the Tray but not over its rows.
    @Test(arguments: [false, true]) func arrowsKeepTheRowInView(underThePointer: Bool) async throws {
        let bench = try await Bench(count: 20)
        defer { bench.close() }
        try await bench.place(underThePointer: underThePointer)
        for row in 0..<20 {
            try await bench.window.press(.down)
            #expect(bench.selected == row && bench.shows(row), "\(row)")
        }
        try await bench.window.press(.down)
        #expect(bench.selected == 19)
        for row in (0..<19).reversed() {
            try await bench.window.press(.up)
            #expect(bench.selected == row && bench.shows(row), "\(row), going up")
        }
        try await bench.window.press(.down, .shift)
        #expect(bench.tray.selection == Set(bench.tray.items[0...1].map(\.id)))
    }

    /// A row that's scrolled away isn't there to have the keyboard, so the list has it.
    @Test func theKeyboardStaysWhenItsRowIsScrolledAway() async throws {
        let bench = try await Bench(count: 1_600)
        defer { bench.close() }
        for _ in 0..<12 { try await bench.window.press(.down) }
        #expect(bench.selected == 11 && bench.shows(11))
        try await bench.scroll(to: 30_000)
        #expect(abs(bench.offset - 30_000) < 1 && bench.selected == 11 && !bench.shows(11))
        try await bench.window.press(.down)
        #expect(bench.selected == 12)
        try await bench.window.wait("the next row shows") { bench.shows(12) }
        // From the end of the list, too.
        try await bench.scroll(to: bench.height - bench.list.contentView.bounds.height)
        try await bench.window.press(.up)
        try await bench.window.wait("the row above shows") { bench.selected == 11 && bench.shows(11) }
    }

    /// Return on a folder took the row that had the keyboard away, and the arrow keys with it.
    @Test func arrowsWorkInAFolder() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        for name in ["one.txt", "two.txt"] { try Data(name.utf8).write(to: folder.url.appending(path: name)) }
        let bench = try await Bench([TrayItem(url: folder.url)])
        defer { bench.close() }
        try await bench.window.press(.down)
        try await bench.window.press(.enter)
        try await bench.window.wait("the folder is open with the keyboard on its first file") { bench.tray.folderTitle != nil && bench.selected == 0 }
        try await bench.window.press(.down)
        #expect(bench.selected == 1 && bench.tray.visibleItems.count == 2)
    }

    /// Without its row the keyboard started over at the top.
    @Test func arrowsGoOnFromARowThatWasRemoved() async throws {
        let bench = try await Bench(count: 30)
        defer { bench.close() }
        let ids = bench.tray.items.map(\.id)
        for _ in 0..<6 { try await bench.window.press(.down) }
        bench.tray.removeSelected()
        try await bench.window.settle()
        try await bench.window.press(.down)
        #expect(bench.tray.items.count == 29 && bench.tray.selection == [ids[6]])
    }

    /// What was just dropped on the Tray is at its end.
    @Test func whatWasAddedComesIntoView() async throws {
        let folder = try TemporaryFolder()
        defer { folder.cleanUp() }
        let file = folder.url.appending(path: "new.txt")
        try Data("a".utf8).write(to: file)
        let bench = try await Bench(count: 1_600)
        defer { bench.close() }
        bench.tray.add([file])
        try await bench.window.wait("the new row shows") { bench.tray.items.count == 1_601 && bench.shows(1_600) }
    }

    /// Timed against a Tray of 40 on the same Mac. With every row there, 1,600 took 15 times as long.
    @Test func aFullTrayOpensAsFastAsASmallOne() async throws {
        func time(_ count: Int) throws -> Duration {
            let app = AppState()
            app.tray.items = (1...count).map { TrayItem(name: "File \($0).txt", size: 1) }
            app.tray.isPresented = true
            defer { app.tray.items = [] }
            return ContinuousClock().measure {
                let window = TestWindow(TrayView(tray: app.tray).environment(app), size: CGSize(width: 348, height: 488))
                window.root.layoutSubtreeIfNeeded()
                window.close()
            }
        }
        _ = try time(40)
        let small = try time(40), full = try time(1_600)
        print("TRAY 40 rows \(small), 1,600 rows \(full)")
        #expect(full < small * 4 + .milliseconds(150))
    }
}
