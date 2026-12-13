import Foundation

/// What the Tray says when an action needs rows whose files it can't use (#393), in the footer
/// in place of the summary.
nonisolated struct TrayUnavailableNotice: Equatable, Sendable {
    /// Actions that make something, and so ask before going on without some of their rows.
    /// Showing and handing over files (Quick Look, Share, Show in Finder, dragging) leave
    /// unusable rows out quietly and only ask when none is left.
    enum Action: Equatable, Sendable { case pack, extract, collect, openInMainWindow }

    /// Every row the action was about, so the footer counts which are usable now.
    var targets: [UUID]
    /// Nil when there's nothing else to act on.
    var action: Action?

    /// "“Report.pdf” isn’t available", or "3 items aren’t available".
    static func title(for rows: [TrayItem]) -> String {
        if rows.count == 1, let row = rows.first { return String(localized: "“\(row.name)” isn’t available") }
        return String(localized: "\(rows.count) items aren’t available")
    }

    /// Why, in one sentence: one reason when they share it.
    static func detail(for rows: [TrayItem]) -> String {
        let one = rows.count == 1
        let states = Set(rows.map(\.availability))
        let offline = rows.compactMap { row -> String? in
            if case .offline(let volume) = row.availability { volume } else { nil }
        }
        if !offline.isEmpty, offline.count == rows.count {
            guard Set(offline).count == 1, let volume = offline.first else {
                return String(localized: "The disks they’re on aren’t connected.")
            }
            return one ? String(localized: "It’s on “\(volume)”, which isn’t connected.")
                       : String(localized: "They’re on “\(volume)”, which isn’t connected.")
        }
        guard states.count == 1, let state = states.first else {
            return String(localized: "Some were deleted or moved, and some can’t be reached right now.")
        }
        switch state {
        case .available, .offline:
            return ""
        case .missing:
            return one ? String(localized: "It was deleted, or moved somewhere Stow can’t follow.")
                       : String(localized: "They were deleted, or moved somewhere Stow can’t follow.")
        case .inTrash:
            return one ? String(localized: "It’s in the Trash.") : String(localized: "They’re in the Trash.")
        case .noAccess:
            return one ? String(localized: "Stow can’t read it any more. It may have moved, or its permissions changed.")
                       : String(localized: "Stow can’t read them any more. They may have moved, or their permissions changed.")
        }
    }

    /// The button that goes on with the rest. Short, so it sits beside Remove from Tray in the
    /// Tray's narrow footer; the title above has already said what's left out.
    static func continueTitle(_ action: Action) -> String {
        switch action {
        case .pack: String(localized: "Pack the Rest…")
        case .extract: String(localized: "Extract the Rest")
        case .collect: String(localized: "Collect the Rest…")
        case .openInMainWindow: String(localized: "Continue with the Rest")
        }
    }
}
