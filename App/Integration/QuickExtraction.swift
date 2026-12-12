import Foundation

/// Settings › Extraction › Double-click extracts (#328): an archive opened from Finder is extracted
/// next to itself, as Finder's Extract Here does, instead of opening a window. Off by default.
///
/// What macOS hands Stow for a document open is the same `odoc` Apple Event (the files, plus a
/// Launch Services parameter) whether Finder opened the file by double-click, Open With or a drop
/// on the app; nothing in it says which. What differs is the process that asked: the event's
/// sender. So the rule is about where the open came from, not how:
/// - Finder follows the preference. Holding Shift at open time temporarily reverses it.
/// - Anything else (Quick Look's Open in Stow, the Dock, Mail, WeChat, `open`): opens as usual.
///   Those files often sit in another app's container, where a result next to them would be lost.
/// - Finder's own Open in Stow (a `stow://` hand-off), File ›
///   Open and Open Recent: open as usual.
/// - Disk images and installer packages always open, as do files Stow doesn't list as archives
///   (an .exe tried with Open With) and archives already open in a window (it comes forward).
nonisolated enum QuickExtraction {
    static let finder = "com.apple.finder"

    /// How a document open reached Stow.
    struct Origin: Equatable, Sendable {
        /// The sender's bundle identifier, when macOS says.
        var sender: String?
        /// Captured before the open is queued during launch.
        var shiftHeld = false
    }

    /// The keyboard and mouse as a document open arrives (#372).
    struct Input: Equatable, Sendable {
        /// Shift is down now.
        var shift = false
        /// Shift, Control, Option or Command is down now.
        var modifier = false
        /// Seconds since a mouse button last went down.
        var sinceClick: TimeInterval = .infinity
        /// Seconds since a modifier key last went down or up.
        var sinceModifierChange: TimeInterval = .infinity
        /// Seconds since a key was last typed.
        var sinceKeyDown: TimeInterval = .infinity
    }

    /// How long after its click a Finder open still counts a modifier let go since.
    static let clickWindow: TimeInterval = 5
    /// A modifier let go this soon before the click still belongs to it: a quick Shift-click lets
    /// go of Shift and presses the button at about the same moment, in either order. The system
    /// also keeps these times coarsely (to the half second on the Mac tested), so the two often
    /// read exactly the same.
    static let clickLead: TimeInterval = 0.1

    /// Whether Shift counts as held for a Finder open (#372). Shift still down counts. But
    /// Finder's Open With acts 0.6–0.8 s after the click, and a cold start takes another 0.3 s
    /// before the open arrives, so a Shift pressed for the click is often up by then. The open
    /// carries no key state; the system only keeps when each kind of input last happened. So a
    /// modifier let go after the click (or just before it), with nothing still down and no key
    /// typed since, counts as Shift held for it. An Option or Command click let go as quickly
    /// reads the same and counts too. A keyboard open (Command-Down, Command-O) types a key, so
    /// letting go of Command after it doesn't count.
    static func shiftHeld(_ input: Input) -> Bool {
        if input.shift { return true }
        return !input.modifier
            && input.sinceClick <= clickWindow
            && input.sinceModifierChange < input.sinceClick + clickLead
            && input.sinceKeyDown > input.sinceClick
    }

    /// Which archives to extract right away, and which to open as before, in the order given.
    static func route(_ urls: [URL], enabled: Bool, origin: Origin?,
                      isOpen: (URL) -> Bool) -> (extract: [URL], open: [URL]) {
        guard let origin, origin.sender == finder, enabled != origin.shiftHeld else { return ([], urls) }
        var extract: [URL] = [], open: [URL] = []
        for url in urls {
            if extracts(url), !isOpen(url) { extract.append(url) } else { open.append(url) }
        }
        return (extract, open)
    }

    /// Whether opening `urls` came to nothing but extraction, so Finder gets its place back (#413).
    /// Anything that opens, or a hand-off among them, leaves Stow in front.
    static func onlyExtracts(_ urls: [URL], route: (extract: [URL], open: [URL])) -> Bool {
        !route.extract.isEmpty && route.extract.count == urls.count
    }

    /// Archives only; never disk images or installer packages, which have better homes.
    static func extracts(_ url: URL) -> Bool {
        guard url.isFileURL, let type = ArchiveTypes.type(forFileName: url.lastPathComponent) else { return false }
        return type.group != .diskImages && type.id != "com.apple.installer-package-archive"
    }

    /// A double-click never stops to ask: only an explicit Moves to the Trash removes the original.
    static func afterwards(_ setting: Preferences.AfterwardsArchive) -> Preferences.AfterwardsArchive {
        setting == .trash ? .trash : .keep
    }
}
