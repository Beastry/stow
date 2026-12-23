import AppKit
import UniformTypeIdentifiers

/// The apps that can edit a kind of file, for Edit in Another App. Apps that only show or run such a
/// file are left out: a web page's usual app is a browser, and a script's is Terminal, which runs it.
enum EditorApps {
    struct App: Identifiable, Equatable {
        let url: URL
        let name: String
        var id: URL { url }
    }

    /// The usual app first, when it's an editor; the others by name.
    static func apps(for fileName: String) -> [App] {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if let known = cache[ext] { return known }
        let type = type(for: fileName)
        let usual = NSWorkspace.shared.urlForApplication(toOpen: type)
        var seen: Set<String> = [Bundle.main.bundleIdentifier ?? ""]
        let all = ([usual].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: type)).filter { app in
            // Several copies of one app count once; the first is the one macOS prefers.
            seen.insert(Bundle(url: app)?.bundleIdentifier ?? app.path).inserted
        }
        let editors = all.filter { edits($0, type, ext: ext) }.map { App(url: $0, name: name(of: $0)) }
        let first = editors.first { $0.url == usual }
        let rest = editors.filter { $0 != first }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let apps = [first].compactMap(\.self) + rest
        cache[ext] = apps
        return apps
    }

    static func preferred(for fileName: String) -> App? { apps(for: fileName).first }

    /// Whether macOS opens this kind of file in `app` anyway.
    static func isUsual(_ app: App, for fileName: String) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: type(for: fileName)) == app.url
    }

    /// Apps come and go while Stow runs.
    static func forget() { cache = [:] }

    private static var cache: [String: [App]] = [:]

    private static func type(for fileName: String) -> UTType {
        let type = UTType(filenameExtension: (fileName as NSString).pathExtension)
        if let type, !type.isDynamic { return type }
        // "README", "notes.nfo": text by Stow's own list, though macOS has no type for them.
        return EntryKind.infer(fromName: fileName) == .text || !fileName.contains(".") ? .plainText : type ?? .data
    }

    /// Whether the app says it edits such files. One that says nothing readable gets the benefit of the doubt.
    private static func edits(_ app: URL, _ type: UTType, ext: String) -> Bool {
        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        guard let kinds = info?["CFBundleDocumentTypes"] as? [[String: Any]] else { return true }
        return edits(kinds, type, ext: ext)
    }

    static func edits(_ kinds: [[String: Any]], _ type: UTType, ext: String) -> Bool {
        kinds.contains { kind in
            guard (kind["CFBundleTypeRole"] as? String ?? "Editor") == "Editor" else { return false }
            let types = (kind["LSItemContentTypes"] as? [String] ?? []).compactMap { UTType($0) }
            // Extensions count only for an entry without types, as Launch Services has it.
            guard types.isEmpty else { return types.contains { type.conforms(to: $0) } }
            let extensions = (kind["CFBundleTypeExtensions"] as? [String] ?? []).map { $0.lowercased() }
            return extensions.contains(ext) || extensions.contains("*")
        }
    }

    private static func name(of app: URL) -> String {
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
