import Foundation
import Testing
@testable import Stow

private typealias Problem = PackNameTemplate.Problem

/// 2026-12-22 at 23:30 in Los Angeles, which is already the 23rd in Shanghai and in UTC.
private let evening = Date(timeIntervalSince1970: 1_798_011_000)
private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

private func fill(_ template: String, name: String = "Report", preset: String = "Client", in zone: TimeZone = losAngeles) throws -> String {
    try PackNameTemplate(template).filled(name: name, preset: preset, date: evening, timeZone: zone)
}

@Suite("Pack name templates")
struct PackNameTemplateTests {
    @Test(arguments: [
        ("{name}", "Report"),
        ("{name} {date}", "Report 2026-12-22"),
        ("{date}_{preset}_{name}", "2026-12-22_Client_Report"),
        ("Final", "Final"),
        ("  {NAME} { Date }  ", "Report 2026-12-22"),
        ("｛name｝版", "Report版"),
        ("v1.2 {name}", "v1.2 Report")
    ])
    func fillsIn(_ template: String, _ expected: String) throws {
        #expect(try fill(template) == expected)
    }

    @Test func isSavedInOneForm() throws {
        #expect(try PackNameTemplate("  ｛NAME｝ { date }").text == "{name} {date}")
        #expect(try PackNameTemplate("{name} {date}") == PackNameTemplate(" {Name} {DATE} "))
    }

    @Test(arguments: [
        ("", Problem.empty), ("   ", .empty),
        ("../{name}", .separator), ("a/b", .separator), ("{name}:{date}", .separator), ("/{name}", .separator),
        ("{name}\n{date}", .control), ("a\u{0}b", .control), ("{name}\t1", .control),
        (".{name}", .leadingDot), ("..", .leadingDot), (".hidden", .leadingDot),
        ("{name", .brace), ("name}", .brace), ("{{name}}", .brace), ("{name}}", .brace),
        ("{time}", .unknown("{time}")), ("{}", .unknown("{}")), ("{name.txt}", .unknown("{name.txt}")),
        ("{name} {name}", .repeated(.name)), ("{date}{DATE}", .repeated(.date)),
        ("{name}.zip", .fileExtension(".zip")), ("{name}.TAR.GZ", .fileExtension(".tar.gz")), ("{name}.7z", .fileExtension(".7z")),
        (String(repeating: "a", count: 121), .tooLong), (String(repeating: "é", count: 41), .tooLong)
    ])
    private func refuses(_ template: String, _ problem: Problem) {
        #expect(throws: problem) { try PackNameTemplate(template) }
    }

    @Test func theLongestTextStillLeavesRoomForTheName() throws {
        let template = String(repeating: "a", count: 118) + "{name}{date}{preset}"
        let result = try fill(template, name: String(repeating: "n", count: 300), preset: String(repeating: "p", count: 60))
        #expect(result.decomposedBytes == PackNameTemplate.maximumBytes)
        #expect(result.contains("n2026-12-22p") && result.filter { $0 == "n" }.count >= 30)
    }

    /// The name gives way, a whole character at a time; the date never does.
    @Test(arguments: ["x", "é", "字", "👩‍👩‍👧‍👦"])
    func aLongNameIsCutBetweenCharacters(_ character: String) throws {
        let name = String(repeating: character, count: 250)
        let result = try fill("{name} {date}", name: name)
        #expect(result.decomposedBytes <= PackNameTemplate.maximumBytes)
        #expect(result.hasSuffix(" 2026-12-22"))
        #expect(name.hasPrefix(result.dropLast(11)))
        // ".tar.zst.001" and a collision number still fit in what a disk allows.
        #expect((result + " 999.tar.zst.001").decomposedBytes <= 255)
    }

    /// Nothing a preset or an item is called can lead out of the folder or hide the archive.
    @Test(arguments: [
        ("{preset}", "../Clients", "-Clients"), ("{preset} {date}", "/etc", "-etc 2026-12-22"), ("{preset}", "a:b/c\u{7}", "a-b-c-"),
        ("{preset}.old", "..", "old"), ("{preset} {name}", ". .", "Report")
    ])
    func unsafePresetNamesBecomeSafe(_ template: String, _ preset: String, _ expected: String) throws {
        #expect(try fill(template, preset: preset) == expected)
    }

    @Test func aNameThatComesToNothingIsNotUsed() throws {
        var naming = PackNaming(template: try PackNameTemplate("{preset}"), preset: "...", date: evening, timeZone: losAngeles)
        #expect(naming.name(for: "Report") == nil)
        #expect(PackRequest.separateName("Report.pdf", isFolder: false, audience: .mac, naming: naming) == "Report")
        naming.preset = "Client"
        #expect(naming.name(for: "Report") == "Client")
        #expect(PackNaming.plain.name(for: "Report") == nil)
    }

    /// The day where the Mac is, written the same way whatever calendar and language it uses.
    @Test func theDateIsTheDayInTheGivenTimeZone() throws {
        #expect(try fill("{date}", in: losAngeles) == "2026-12-22")
        #expect(try fill("{date}", in: shanghai) == "2026-12-23")
        #expect(PackNameTemplate.day(Date(timeIntervalSince1970: 0), in: .gmt) == "1970-01-01")
        let preset = PackPreset(name: "P", settings: .init(PackOptions()), nameTemplate: "{date}")
        #expect(preset.naming(at: evening, in: shanghai).name(for: "x") == "2026-12-23")
    }
}

@Suite("Names from a preset")
struct PackNamingTests {
    private func request(_ files: (path: String, isFolder: Bool)..., in folder: URL? = nil) -> PackRequest {
        PackRequest(files: files.map { PackFile(path: $0.path, size: 1, isFolder: $0.isFolder) },
                    roots: files.map(\.path), directory: folder)
    }

    private func naming(_ template: String, preset: String = "Client") throws -> PackNaming {
        PackNaming(template: try PackNameTemplate(template), preset: preset, date: evening, timeZone: losAngeles)
    }

    /// `{name}` drops all of a compound extension; without a preset, names stay as they were.
    @Test func oneItemGivesItsNameAndSeveralGiveArchive() {
        #expect(request(("Site.tar.gz", false)).sourceName == "Site")
        #expect(request(("Report.final.pdf", false)).sourceName == "Report.final")
        #expect(request(("Photos.v1", true)).sourceName == "Photos.v1")
        #expect(request((".env", false)).sourceName == ".env")
        #expect(request(("a.txt", false), ("b.txt", false)).sourceName == "Archive")
        var named = request(("a.txt", false))
        named.suggestedNameOverride = "Harbor.tar"
        #expect(named.sourceName == "Harbor.tar", "A name someone gave a new archive is used as it is")
    }

    @Test func everyItemOfOnePerItemGetsItsOwnName() throws {
        let items = request(("Site.tar.gz", false), ("Photos.v1", true), ("read:me.txt", false))
        #expect(items.separateNames(audience: .mac) == ["Site", "Photos.v1", "read-me"])
        #expect(items.separateNames(audience: .mac, naming: try naming("{name} {date}"))
            == ["Site 2026-12-22", "Photos.v1 2026-12-22", "read-me 2026-12-22"])
        #expect(items.separateReports(options: PackOptions(), password: "", overrides: [:], naming: try naming("{preset}-{name}")).map(\.0)
            == ["Client-Site", "Client-Photos.v1", "Client-read-me"])
    }

    /// What Windows refuses is still replaced, template or not.
    @Test func recipientRulesStillApply() throws {
        #expect(PackRequest.separateName("a.txt", isFolder: false, audience: .windows, naming: try naming("{name}?")) != "a?")
        let reserved = PackRequest.separateName("con.txt", isFolder: false, audience: .windows, naming: try naming("{name}"))
        #expect(reserved.lowercased() != "con")
        #expect(PackRequest.separateName("con.txt", isFolder: false, audience: .windows) == reserved)
        let long = PackRequest.separateName(String(repeating: "字", count: 300), isFolder: true, audience: .mac, naming: try naming("{name} {date}"))
        #expect(long.decomposedBytes <= PackNameTemplate.maximumBytes && long.hasSuffix(" 2026-12-22"))
    }

    /// Without `{name}` every archive would be called the same: they're numbered, past what's there,
    /// and names that differ only in case or in how an accent is written count as the same.
    @Test func equalNamesAreNumberedInTheFolderTheyGoTo() throws {
        let temp = try TemporaryFolder(), beside = try TemporaryFolder()
        defer { temp.cleanUp(); beside.cleanUp() }
        let items = request(("a.txt", false), ("b.txt", false), ("c.txt", false), in: beside.url)
        let cafe = try naming("{preset}", preset: "Café")
        #expect(items.separateNames(audience: .mac, format: .zip, naming: cafe, in: temp.url) == ["Café", "Café 2", "Café 3"])
        try Data().write(to: temp.url.appending(path: "CAFE\u{301}.ZIP"))
        #expect(items.separateNames(audience: .mac, format: .zip, naming: cafe, in: temp.url) == ["Café 2", "Café 3", "Café 4"])
        #expect(items.separateNames(audience: .mac, format: .zip, naming: cafe) == ["Café", "Café 2", "Café 3"],
                "Without a preset's folder, the items' own folder counts")
    }

    @Test func theNameFieldNeverLosesWhatWasTyped() throws {
        var field = PackNameField(suggested: "Site.tar", source: "Site")
        #expect(field.text == "Site.tar")
        field.fill(with: try naming("{name} {date}"))
        #expect(field.text == "Site 2026-12-22")
        field.fill(with: .plain)
        #expect(field.text == "Site.tar", "Without a preset, the name is what it was")

        field.text = " Harbor "
        field.fill(with: try naming("{preset} {name}"))
        #expect(field.text == "Client Harbor")
        field.fill(with: try naming("{name}-{date}"))
        #expect(field.text == "Harbor-2026-12-22")
        field.fill(with: .plain)
        #expect(field.text == "Harbor")

        field.text = ""
        field.fill(with: try naming("{name} {date}"))
        #expect(field.text == "Site 2026-12-22", "An emptied field starts over")
    }

    @Test(arguments: [
        (["Project-01.txt", "Project-02.txt"], "Project"), (["Project 9.txt", "Project 10.txt", "Project 11.txt"], "Project"),
        (["Report.pdf", "Report.docx"], "Report"), (["Site.tar.gz", "Site.zip"], "Site"), (["Report.pdf", "Report 2.pdf"], "Report"),
        (["Scan (1).pdf", "Scan (2).pdf"], "Scan"), (["2024-01 Report", "2024-02 Report"], nil), (["照片1.jpg", "照片2.jpg"], "照片"),
        (["季度报告（一）.docx", "季度报告（二）.docx"], "季度报告"), (["项目计划.docx", "项目预算.docx"], nil), (["Holiday Beach.jpg", "Holiday Boat.jpg"], "Holiday"),
        (["Report.pdf", "Reporting.pdf"], nil), (["The Cat.txt", "The Dog.txt"], nil), (["a.txt", "b.txt"], nil), (["1.txt", "2.txt"], nil),
        (["..config-1", "..config-2"], "config"), (["Résumé-1.pdf", "Re\u{301}sume\u{301}-2.pdf"], "Résumé"), (["Alone.txt"], nil), ([], nil),
        (["Project-01.txt", "Project-02.txt", "Notes.txt"], nil),
    ] as [([String], String?)])
    func severalItemsGetTheNameTheyShare(_ names: [String], _ shared: String?) {
        #expect(PackRequest.sharedName(of: names) == shared)
    }

    @Test func aSharedNameIsUsedEverywhere() {
        let several = request(("Project-01.txt", false), ("Project-02.txt", false))
        #expect(several.suggestedName == "Project" && several.sourceName == "Project")
        let items = ["Project-01.txt", "Project-02.txt"].map { URL(filePath: "/tmp/\($0)") }
        #expect(QuickCompress.destination(for: items) { _ in false }.lastPathComponent == "Project.zip")
        #expect(QuickCompress.destination(for: items) { $0.lastPathComponent == "Project.zip" }.lastPathComponent == "Project 2.zip")
    }
}
