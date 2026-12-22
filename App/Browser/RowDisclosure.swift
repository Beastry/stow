import SwiftUI

/// A list row's place in the tree (#450): its indent, then a column for the chevron that opens a
/// folder under its own row. Every row keeps the column, chevron or not, so icons and names line
/// up. Only the rows on screen draw one; the rows themselves come from `BrowserModel.visibleEntries`.
///
/// Opening and closing is at once, by click or key, as in Finder's list: it's done many times a
/// day, and rows sliding would only delay reading them (DESIGN.md › Motion).
struct RowDisclosure: View {
    let model: BrowserModel
    let entry: ArchiveEntry

    /// The chevron's column, the same as each level's indent, so a folder's chevron stands under
    /// its parent's icon.
    static let step: CGFloat = 16
    /// Names keep some room however deep a folder goes.
    static let maxDepth = 12

    /// Counts clicks on chevrons, so the table's own click handling can tell one just happened.
    static private(set) var clicks = 0

    var body: some View {
        let isOpen = model.isOpenInPlace(entry)
        ZStack {
            if model.canOpenInPlace(entry) {
                Button {
                    Self.clicks += 1
                    model.setOpenInPlace(!isOpen, [entry])
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        // No taller than the icon beside it, so folders' rows keep the files' height.
                        .frame(width: Self.step, height: 18)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                // The keyboard opens folders from their rows; the row says so to assistive apps.
                .focusable(false)
                .accessibilityHidden(true)
            }
        }
        .frame(width: Self.step)
        .padding(.leading, CGFloat(min(model.depth(of: entry), Self.maxDepth)) * Self.step)
        .transaction { $0.animation = nil }
    }
}

extension View {
    /// Puts the row's indent and chevron before its icon, where the list opens folders in place.
    func rowDisclosure(for entry: ArchiveEntry, in model: BrowserModel) -> some View {
        HStack(spacing: Space.xs) {
            if model.opensFoldersInPlace { RowDisclosure(model: model, entry: entry) }
            self
        }
    }

    /// Whether a folder's row is open, and an action that opens or closes it.
    @ViewBuilder
    func disclosureAccessibility(for entry: ArchiveEntry, in model: BrowserModel) -> some View {
        if model.opensFoldersInPlace, model.canOpenInPlace(entry) {
            let isOpen = model.isOpenInPlace(entry)
            accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
                .accessibilityAction(named: isOpen ? Text("Collapse") : Text("Expand")) {
                    model.setOpenInPlace(!isOpen, [entry])
                }
        } else {
            self
        }
    }

    /// Left and Right in the list, as in Finder's: Right opens the selected folders, Left closes
    /// them or goes to the folder a row is in. Up, Down and their Shift are the table's own.
    func disclosureKeys(_ model: BrowserModel) -> some View {
        onKeyPress(keys: [.leftArrow, .rightArrow]) { [weak model] press in
            guard let model, model.renamingPath == nil,
                  press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            return model.disclose(press.key == .leftArrow ? .left : .right) ? .handled : .ignored
        }
    }
}
