import CryptoKit
import Darwin
import Foundation

/// Something an editor saved in a working copy's folder under another name (#449): by Save As…, Duplicate
/// or a change of format, which can make it a package. It isn't the entry any more, so Stow never puts it
/// into the archive by itself, but it's somebody's work: it's offered until it's exported or discarded.
nonisolated struct SavedBeside: Equatable, Sendable, Identifiable {
    let url: URL
    /// This state of it, told without reading it. A decision counts for this state only: saving again asks again.
    let mark: String
    let saved: Date
    var id: URL { url }
    var name: String { url.lastPathComponent }

    /// Nil for what holds nothing: a link, or a folder without files.
    init?(_ url: URL) {
        guard let root = Self.look(url.path) else { return nil }
        self.url = url
        guard root.isFolder else {
            guard root.isFile else { return nil }
            (mark, saved) = (root.mark, root.modified)
            return
        }
        // One that can't be looked through counts as it is.
        guard access(url.path, R_OK | X_OK) == 0 else {
            (mark, saved) = (root.mark, root.modified)
            return
        }
        var parts: [String] = [], newest = Date.distantPast
        for case let path as String in FileManager.default.enumerator(atPath: url.path) ?? .init() {
            guard (path as NSString).lastPathComponent != ".DS_Store",
                  let item = Self.look(url.path + "/" + path), !item.isFolder else { continue }
            parts.append(path + "\0" + item.mark)
            newest = max(newest, item.modified)
        }
        guard !parts.isEmpty else { return nil }
        mark = SHA256.hash(data: Data(parts.sorted().joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
        saved = newest
    }

    private static func look(_ path: String) -> (mark: String, modified: Date, size: Int64, isFile: Bool, isFolder: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return ("\(info.st_ino).\(info.st_size).\(time.tv_sec).\(time.tv_nsec)",
                Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9),
                info.st_size, info.st_mode & S_IFMT == S_IFREG, info.st_mode & S_IFMT == S_IFDIR)
    }

    /// Everything in `folder` but the document (nil: it's gone) and what editors keep there for themselves.
    /// `original` is the name the document was opened under.
    static func all(in folder: URL, document: URL?, original: String) -> [SavedBeside] {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        return names.sorted().compactMap { name in
            guard name != document?.lastPathComponent else { return nil }
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let item = look(url.path),
                  !isLeftover(name, size: item.isFile ? item.size : nil, present: names, original: original, hasDocument: document != nil)
            else { return nil }
            return SavedBeside(url)
        }
    }

    /// What editors leave for themselves, which goes with the copy. Narrow on purpose: a file that isn't
    /// surely one of these is offered, never deleted. `size` is nil for a folder.
    static func isLeftover(_ name: String, size: Int64?, present: Set<String>, original: String, hasDocument: Bool) -> Bool {
        // Locks, swap files and Finder's settings never are what somebody saved.
        if let size {
            if name == ".DS_Store" || name.wholeMatch(of: /\.~lock\..+#/) != nil { return true }
            // Office's hold a name; a document is larger.
            if name.hasPrefix("~$"), size <= 1_024 { return true }
            if let owner = name.wholeMatch(of: /\.(.+)\.(?:sw[a-p]|un~)/)?.1 ?? name.wholeMatch(of: /\._(.+)/)?.1,
               owner == original || present.contains(String(owner)) { return true }
        }
        // Backups and half-written saves are worth nothing beside the file they belong to. Without it,
        // one of them may be all that's left.
        if let owner = name.wholeMatch(of: /(.+?)(?:\.~\d+~|~)/)?.1 ?? name.wholeMatch(of: /#(.+)#/)?.1
            ?? name.wholeMatch(of: /(.+)\.sb-[0-9a-fA-F]{8}-\w{6}/)?.1 {
            return present.contains(String(owner))
        }
        return hasDocument && (name.wholeMatch(of: /\.dat\.nosync[0-9a-fA-F]+\.\w{6}/) != nil
            || name.wholeMatch(of: /~WR[A-Z]\d{4}\.tmp/) != nil)
    }
}

/// One thing somebody has to decide about, as it was when they were asked: the document's newest save, or
/// a file saved beside it. Whatever is saved after that is another question.
struct UndecidedEdit: Identifiable {
    enum Content: Equatable {
        /// The save as it was read, or the document's own state when it couldn't be.
        case document(WorkingCopyVersion?, FileSignature?)
        case beside(SavedBeside)
    }

    let copy: WorkingCopy
    let content: Content

    var beside: SavedBeside? { if case .beside(let item) = content { item } else { nil } }
    var id: String { copy.id.uuidString + "/" + (beside?.name ?? "") }
    var name: String { beside?.name ?? copy.name }
    /// What Export writes.
    var url: URL {
        switch content {
        case .document(let version, _): version?.url ?? copy.documentURL
        case .beside(let item): item.url
        }
    }
    var saved: Date {
        beside?.saved ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? copy.record.started
    }
    /// The same thing as it is now.
    var current: UndecidedEdit {
        guard let beside else { return copy.documentEdit }
        return UndecidedEdit(copy: copy, content: .beside(SavedBeside(beside.url) ?? beside))
    }
}
