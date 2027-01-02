import AppKit
import Testing
@testable import Stow

/// What happens to an archive's window under a sheet, during a step, and when Glance and the full window
/// change places.
@Suite("Closing archive windows", .serialized, .enabled(if: SevenZip.bundled() != nil, "7zz isn't bundled"))
@MainActor
struct WindowClosingTests {
    /// Opened first, in the welcome's place, or beside another archive.
    enum Place: CaseIterable { case first, another }

    // MARK: Close Archive under a sheet

    /// SwiftUI didn't dismiss a window under its sheet: the first archive's stayed, empty, and the welcome
    /// came up beside it with the Pack sheet. Another archive's closed, and what was set up in the sheet
    /// went with it.
    @Test(arguments: Place.allCases) func theArchiveStaysUntilItsPackSheetsAreAnswered(place: Place) async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Archive.zip", in: place)
            #expect(session.canCloseArchive)
            let requests = try ["a.txt", "b.txt"].map(stow.request)
            requests.forEach(session.askToPack)
            try await stow.until("the first Pack sheet") { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            #expect(!session.canCloseArchive, "off, as Close is")

            // As Stow itself does once the archive has gone to the Trash.
            session.closeArchive()
            try await stow.pass(.milliseconds(400))
            #expect(window.isVisible && session.browser != nil && window.attachedSheet === sheet)
            #expect(session.packRequest?.id == requests[0].id)

            try stow.cancel(sheet)
            try await stow.until("the next Pack sheet") { window.attachedSheet.map { $0 !== sheet } == true }
            #expect(session.browser != nil && session.packRequest?.id == requests[1].id)
            try stow.cancel(try #require(window.attachedSheet))
            try await stow.until("the archive has closed") { !window.isVisible && session.browser == nil }
            try await stow.until("only what belongs there") {
                stow.open("archive").count == (place == .first ? 0 : 1) && stow.open("welcome").count == (place == .first ? 1 : 0)
            }
            #expect(stow.app.archiveSessions.allSatisfy(\.packRequests.isEmpty) && !stow.app.hasLifetimeWork)
        }
    }

    /// Its two seconds were up while a busy Mac held Stow, and the archive closed before the next Pack sheet
    /// had had a chance to come up.
    @Test(arguments: Place.allCases) func theArchiveWaitsForItsNextPackSheetOnABusyMac(place: Place) async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Archive.zip", in: place)
            let requests = try ["a.txt", "b.txt"].map(stow.request)
            requests.forEach(session.askToPack)
            try await stow.until("the first Pack sheet") { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            session.closeArchive()
            try stow.cancel(sheet)
            let deadline = ContinuousClock.now + .seconds(10)
            while window.attachedSheet === sheet, ContinuousClock.now < deadline { await Task.yield() }
            // Already there on a Mac that's busy by itself.
            if window.attachedSheet == nil { stow.hold(for: 2.2) }
            try await stow.until("the next Pack sheet") { window.attachedSheet != nil }
            #expect(session.browser != nil && session.packRequest?.id == requests[1].id)
            try stow.cancel(try #require(window.attachedSheet))
            try await stow.until("the archive has closed") { !window.isVisible && session.browser == nil }
        }
    }

    /// With another archive open, closing the first brings up no welcome. The Pack sheet for what it was
    /// still extracting then had no window, and Stow took itself to be at work.
    @Test func whatTheFirstArchiveExtractedComesUpInTheOthersWindow() async throws {
        try await StowWindows.run { stow in
            let (first, _) = try await stow.show("Archive.zip", in: .first)
            let (_, window) = try await stow.show("Other.zip", in: .another)
            first.extractAndRepack(try #require(first.browser))
            first.closeArchive()
            try await stow.until("the Pack sheet") { window.attachedSheet != nil }
            #expect(first.packRequests.isEmpty && stow.open("archive") == [window] && stow.open("welcome").isEmpty)
            let folder = try #require(stow.app.archiveSessions.compactMap(\.packRequest).first?.temporarySource)
            try stow.cancel(try #require(window.attachedSheet))
            try await stow.until("what was extracted is gone") { !FileManager.default.fileExists(atPath: folder.path) }
            #expect(!stow.app.hasLifetimeWork)
        }
    }

    // MARK: A step that goes on without its window

    enum Leaving { case close, closeArchive, glance }

    /// The question had no window: nobody saw it, and Stow stayed at work and refused to quit. (Closing the
    /// first archive with no other open brings up the welcome, which asks.)
    @Test(arguments: [(Place.first, Leaving.close), (.first, .glance), (.another, .close), (.another, .closeArchive), (.another, .glance)])
    func theArchiveComesBackToAskForItsPassword(place: Place, leaving: Leaving) async throws {
        try await StowWindows.run { stow in
            let (session, _) = try await stow.show("Sealed.zip", .sealed, in: place)
            let model = try #require(session.browser)
            session.extractAndRepack(model)
            try #require(model.isRunningStep)
            try await stow.leave(session, leaving)
            try await stow.until("the question") { session.passwords.question != nil }
            try await stow.until("its window") {
                session.glance.isShown ? session.glance.window?.isVisible == true : session.archiveWindow?.attachedSheet != nil
            }
            #expect(session.browser === model && stow.app.archiveSessions.contains { $0 === session })
            session.passwords.answer(nil, to: try #require(session.passwords.question).id)
            try await stow.until("Stow has nothing left to do") { !stow.app.isBusy && !stow.app.hasLifetimeWork }
        }
    }

    /// The question was there, but not its sheet yet, which takes SwiftUI a few hundredths of a second. The
    /// window closed in between, and only Quit brought the question back.
    @Test(arguments: [(Place.first, Leaving.close), (.first, .closeArchive), (.another, .close), (.another, .closeArchive)])
    func aQuestionThatComesAsTheWindowClosesIsStillAsked(place: Place, leaving: Leaving) async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Sealed.zip", .sealed, in: place)
            let model = try #require(session.browser)
            var question: PasswordPrompt.Question?
            model.passwords.ask = { [ask = model.passwords.ask] in
                let asked = $0
                let answer = Task.immediate { await ask(asked) }
                question = session.passwords.question
                #expect(question != nil && window.attachedSheet == nil)
                if leaving == .close { window.performClose(nil) } else { session.closeArchive() }
                return await answer.value
            }
            session.extractAndRepack(model)
            try await stow.until("the question") { question != nil }
            // Longer than closing takes, so it's the sheet that stays.
            try await stow.pass(.milliseconds(400))
            try await stow.until("its sheet") { stow.asks(in: session) }
            #expect(session.passwords.question == question)
            session.passwords.answer(nil, to: try #require(question).id)
            try await stow.until("Stow has nothing left to do") { !stow.app.isBusy && !stow.app.hasLifetimeWork }
        }
    }

    /// The step needed its password only after the archive had been opened again, and brought its own window
    /// back to ask: the archive was in two windows.
    @Test(arguments: [(Place.first, Leaving.close), (.first, .closeArchive), (.another, .close), (.another, .closeArchive)])
    func anArchiveOpenedAgainComesBackWithItsStep(place: Place, leaving: Leaving) async throws {
        try await StowWindows.run { stow in
            let (session, _) = try await stow.show("Sealed.zip", .sealed, in: place)
            let model = try #require(session.browser)
            let url = try #require(model.archive.source?.url)
            var isAsking = false, mayAsk = false
            model.passwords.ask = { [ask = model.passwords.ask] question in
                isAsking = true
                while !mayAsk { try? await Task.sleep(for: .milliseconds(10)) }
                return await ask(question)
            }
            session.extractAndRepack(model)
            try await stow.until("the step needs a password") { isAsking }
            try await stow.leave(session, leaving)
            try await stow.until("the archive has closed") { session.browser == nil }

            stow.app.openPreferred(url)
            #expect(stow.app.archiveSession(for: url) === session && session.browser === model)
            try await stow.until("its window") { session.archiveWindow?.isVisible == true }
            mayAsk = true
            try await stow.until("the question") { stow.asks(in: session) }
            try await stow.pass(.milliseconds(400))
            #expect(stow.app.archiveSessions.count { $0.browser?.archive.source?.url == url } == 1)
            #expect(stow.open("archive").count == (place == .first ? 1 : 2))
            #expect(stow.open("welcome").isEmpty)
            session.passwords.answer(nil, to: try #require(session.passwords.question).id)
            try await stow.until("Stow has nothing left to do") { !stow.app.isBusy && !stow.app.hasLifetimeWork }
        }
    }

    /// Several archives extracted at once, or one from Finder's menu, ask on the welcome. It closed in the
    /// same moment. A welcome that has been closed for a second gives up its content, and is on screen again
    /// before that is back: closed then, Stow didn't notice, and nobody saw the question (#576).
    @Test(arguments: [true, false]) func aQuestionThatComesAsTheWelcomeClosesIsStillAsked(hasItsContent: Bool) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            try await stow.pass(.milliseconds(300))
            if !hasItsContent {
                stow.open("welcome").first?.performClose(nil)
                try await stow.until("the welcome has given up its content") { ClosedWindows.shared.isReleased("welcome") }
                try await stow.pass(.milliseconds(300))
                app.showMainWindow()
                try #require(!stow.open("welcome").isEmpty)
            }
            let answer = Task.immediate { await app.batch.passwords.ask(stow.question) }
            let question = try #require(app.passwords.question)
            stow.open("welcome").first?.performClose(nil)
            try #require(stow.open("welcome").isEmpty)
            #expect(app.mainWindowDismissed)
            try await stow.until("its sheet") { stow.asks(in: app) }
            app.passwords.answer("swordfish", to: question.id)
            #expect(await answer.value == "swordfish")
        }
    }

    /// SwiftUI loses a request for a window it's still closing, as once on a slow Mac. Here the first one for
    /// the welcome that comes after the close is lost.
    @Test func aWelcomeThatDoesNotComeIsAskedForAgain() async throws {
        try await StowWindows.run { stow in
            let app = stow.app, show = app.showMainWindow
            defer { app.showMainWindow = show }
            show()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            let answer = Task.immediate { await app.passwords.ask(stow.question) }
            var requests = 0
            app.showMainWindow = {
                requests += 1
                if requests > 1 { show() }
            }
            stow.open("welcome").first?.performClose(nil)
            try await stow.until("its sheet") { stow.asks(in: app) }
            // Once it's there, it isn't brought to the front again and again.
            try await stow.pass(.milliseconds(1200))
            #expect(requests == 2)
            app.passwords.answer("swordfish", to: try #require(app.passwords.question).id)
            #expect(await answer.value == "swordfish")
        }
    }

    /// The first archive has closed and another's window is open, so there is no welcome.
    @Test func aQuestionForSeveralArchivesIsAskedBesideAnother() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            let (first, _) = try await stow.show("Archive.zip", in: .first)
            let (_, window) = try await stow.show("Other.zip", in: .another)
            first.closeArchive()
            try await stow.until("only the other's window") { stow.open("archive") == [window] }
            try await stow.pass(.milliseconds(300))
            try #require(stow.open("welcome").isEmpty)
            let answer = Task { await app.batch.passwords.ask(stow.question) }
            try await stow.until("its sheet") { stow.asks(in: app) }
            app.passwords.answer("swordfish", to: try #require(app.passwords.question).id)
            #expect(await answer.value == "swordfish")
            try await stow.until("no welcome beside it") { stow.open("welcome").isEmpty }
        }
    }

    /// Nobody was told, and Stow stayed at work for good. The first archive's failure was there again only
    /// after a click on the Dock icon.
    @Test(arguments: [(Place.first, Leaving.close), (.first, .closeArchive), (.first, .glance),
                      (.another, .close), (.another, .closeArchive), (.another, .glance)])
    func theArchiveComesBackWithItsFailedStep(place: Place, leaving: Leaving) async throws {
        try await StowWindows.run { stow in
            let (session, _) = try await stow.show("Damaged.zip", .damaged, in: place)
            let model = try #require(session.browser)
            session.extractAndRepack(model)
            try #require(model.isRunningStep)
            try await stow.leave(session, leaving)
            try await stow.until("the failure") { if case .failed = model.activity?.phase { true } else { false } }
            try await stow.until("its window") {
                session.browser === model && (session.glance.isShown ? session.glance.window : session.archiveWindow)?.isVisible == true
            }
            try await stow.until("no welcome beside it") { stow.open("welcome").isEmpty }
            #expect(!stow.app.isBusy && !stow.app.hasLifetimeWork)
        }
    }

    // MARK: A window with nothing left to show

    enum Unopened: CaseIterable { case broken, locked }

    /// The first archive's window stayed, empty: SwiftUI didn't dismiss it while the sheet that said why was
    /// still sliding away.
    @Test(arguments: Unopened.allCases, [false, true])
    func anArchiveThatCantBeOpenedTakesItsWindowAlong(_ unopened: Unopened, besideAnother: Bool) async throws {
        try await StowWindows.run { stow in
            let url = try stow.archive(unopened == .broken ? "Broken.zip" : "Locked.7z", unopened == .broken ? .broken : .locked)
            stow.app.openPreferred(url)
            let session = try #require(stow.app.archiveSession(for: url))
            try await stow.until("why it can't be opened, or its password") { session.archiveWindow?.attachedSheet != nil }
            if besideAnother { _ = try await stow.show("Other.zip", in: .another) }
            let window = try #require(session.archiveWindow), sheet = try #require(window.attachedSheet)
            if let question = session.passwords.question { session.passwords.answer(nil, to: question.id) } else { try stow.cancel(sheet) }
            try await stow.until("no empty window") { !window.isVisible }
            try await stow.until("the welcome only by itself") { stow.open("welcome").count == (besideAnother ? 0 : 1) }
            #expect(stow.open("archive").count == (besideAnother ? 1 : 0) && !stow.app.hasLifetimeWork)
        }
    }

    /// Opened again from Quick Look or the Tray, it only came forward with the old failure, also when the
    /// file had been put right.
    @Test(arguments: Place.allCases, [false, true])
    func anArchiveThatCouldntBeOpenedIsTriedAgain(place: Place, inGlance: Bool) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            if place == .another { _ = try await stow.show("First.zip", in: .first) }
            app.presentationDefaults.set(inGlance ? "glance" : "browser", forKey: SettingsKeys.archiveWindowMode)
            let url = try stow.archive("Archive.zip", .broken)
            app.openPreferred(url)
            let session = try #require(app.archiveSession(for: url))
            #expect(session !== app && session.glance.isShown == inGlance)
            try await stow.until("why it can't be opened") { session.openFailure != nil && session.isUnderSheet }

            _ = try stow.archive("Archive.zip")
            app.openInBrowser(url)
            try await stow.until("the archive in its full window") {
                session.browser?.isListing == false && session.archiveWindow?.isVisible == true && !session.isUnderSheet
            }
            #expect(session.openFailure == nil && !session.glance.isShown && app.archiveSession(for: url) === session)
        }
    }

    /// Its session stayed behind, with nothing in it.
    @Test func anArchiveThatCantBeOpenedInGlanceLeavesNothing() async throws {
        try await StowWindows.run { stow in
            let (first, _) = try await stow.show("Archive.zip", in: .first)
            first.glance.collapse(animated: false)
            stow.app.openPreferred(try stow.archive("Broken.zip", .broken))
            let broken = try #require(stow.app.additionalSessions.last)
            try await stow.until("why it can't be opened") { broken.glance.window?.attachedSheet != nil }
            try stow.cancel(try #require(broken.glance.window?.attachedSheet))
            try await stow.until("nothing of it is left") { stow.app.additionalSessions.count == 1 }
            #expect(first.glance.isShown && stow.open("glance").count == 1)
        }
    }

    // MARK: The welcome beside an archive

    enum Asking: CaseIterable { case pack, password }

    /// An archive that opens while the welcome asks something has a window of its own, and what's set up in
    /// the welcome's sheet stays. The welcome stayed too, for good.
    @Test(arguments: Asking.allCases) func theWelcomeGoesOnceItsSheetIsAnswered(_ asking: Asking) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            let welcome = try #require(stow.open("welcome").first)
            // The password as for one of several archives being extracted.
            var answer: Task<String?, Never>?
            switch asking {
            case .pack: app.askToPack(try stow.request("a.txt"))
            case .password: answer = Task { await app.passwords.ask(.init(archiveName: "Sealed.zip", purpose: .batchExtract, isRetry: false)) }
            }
            try await stow.until("its sheet") { welcome.attachedSheet != nil }
            let sheet = try #require(welcome.attachedSheet)

            let url = try stow.archive("Archive.zip")
            app.openPreferred(url)
            try await stow.until("the archive") { app.archiveSession(for: url)?.archiveWindow?.isVisible == true }
            try await stow.pass(.milliseconds(400))
            #expect(welcome.isVisible && welcome.attachedSheet === sheet, "as it was set up")

            if let question = app.passwords.question { app.passwords.answer(nil, to: question.id) } else { try stow.cancel(sheet) }
            _ = await answer?.value
            try await stow.until("the welcome has gone") { !welcome.isVisible }
            // It goes as soon as the archive has its window, where a slow Mac may still be reading it.
            try await stow.until("the archive, and nothing more to do") { app.archiveSession(for: url)?.browser != nil && !app.hasLifetimeWork }
            #expect(app.archiveSession(for: url)?.archiveWindow?.isVisible == true)
        }
    }

    /// How packing goes shows only there.
    @Test func theWelcomeStaysWhileItShowsHowPackingGoes() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            app.askToPack(try stow.request("a.txt"))
            try await stow.until("its sheet") { stow.open("welcome").first?.attachedSheet != nil }
            let url = try stow.archive("Archive.zip")
            app.openPreferred(url)
            try await stow.until("the archive") { app.archiveSession(for: url)?.browser != nil }
            app.packing.preview(name: "a.zip", phase: .running(0.5))
            defer { app.packing.dismiss() }
            try stow.cancel(try #require(stow.open("welcome").first?.attachedSheet))
            try await stow.until("no sheet") { stow.open("welcome").first?.attachedSheet == nil }
            try await stow.pass(.milliseconds(300))
            #expect(stow.open("welcome").count == 1)
            app.packing.dismiss()
            try await stow.until("the welcome has gone") { stow.open("welcome").isEmpty }
        }
    }

    // MARK: What runs beside the archive

    /// The last archive makes way for the welcome, whichever was opened first. Only the first one's did.
    @Test func theLastArchiveClosedByTheCommandBringsTheWelcomeBack() async throws {
        try await StowWindows.run { stow in
            let (first, _) = try await stow.show("Archive.zip", in: .first)
            let (other, window) = try await stow.show("Other.zip", in: .another)
            first.closeArchive()
            try await stow.until("only the other's window") { stow.open("archive") == [window] }
            try await stow.pass(.milliseconds(300))
            #expect(stow.open("welcome").isEmpty)
            other.closeArchive()
            try await stow.until("the welcome") { stow.open("archive").isEmpty && stow.open("welcome").count == 1 }
        }
    }

    /// The welcome shows how extracting several archives goes. An archive opened there took over, results and
    /// all; now it's another session's window.
    @Test(arguments: [Leaving.close, .closeArchive]) func resultsChangeWindowsWithTheArchive(leaving: Leaving) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            app.batch.preview([("a.zip", .done), ("b.zip", .running(0.5))])
            let work = app.work
            defer {
                work.batch.preview([])
                app.packing.dismiss()
            }
            let (session, _) = try await stow.show("Archive.zip", in: .first)
            #expect(session.work === work && app.work.isIdle)
            try await stow.until("the welcome has gone") { stow.open("welcome").isEmpty }

            // Packed meanwhile: the welcome has that, too.
            session.packing.preview(name: "c.zip", phase: .running(0.5))
            try await stow.leave(session, leaving)
            try await stow.until("the archive has closed") { session.browser == nil }
            #expect(app.work === work && session.work.isIdle && work.packing.hasActivity)
            try await stow.until("nothing of it is left") { app.additionalSessions.isEmpty }
            #expect(stow.open("welcome").count == (leaving == .close ? 0 : 1))
        }
    }

    enum NoArchive: CaseIterable { case closedWhileOpening, byTheCommand, broken }

    /// Glance took along what the welcome was showing, and then its archive never came: what still ran was
    /// in a session without a window, and Stow refused to quit.
    @Test(arguments: NoArchive.allCases) func workGoesBackWhenGlanceClosesWithoutItsArchive(how: NoArchive) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.presentationDefaults.set("glance", forKey: SettingsKeys.archiveWindowMode)
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            app.batch.preview([("a.zip", .done), ("b.zip", .running(0.5))])
            let work = app.work
            defer { work.batch.preview([]) }
            let url = try stow.archive("Next.zip", how == .broken ? .broken : .plain)
            app.openPreferred(url)
            let session = try #require(app.archiveSession(for: url))
            #expect(session.work === work && session.glance.isShown)
            switch how {
            case .closedWhileOpening: session.glance.stopOpening()
            case .byTheCommand: WindowCloseCommand.shared.perform(in: session.glance.window, app: session)
            case .broken:
                try await stow.until("why it can't be opened") { session.glance.window?.attachedSheet != nil }
                try stow.cancel(try #require(session.glance.window?.attachedSheet))
            }
            try await stow.until("Glance has gone") { !session.glance.isShown }
            try await stow.until("nothing of it is left") { app.additionalSessions.isEmpty }
            #expect(app.work === work && work.session === app)
        }
    }

    /// Open in Stow, on Glance's failure card, opens the archive in the full window. What Glance showed comes along.
    @Test func workStaysWhenTheFullWindowTakesOverFromAnEmptyGlance() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            app.presentationDefaults.set("glance", forKey: SettingsKeys.archiveWindowMode)
            app.showMainWindow()
            try await stow.until("the welcome") { !stow.open("welcome").isEmpty }
            app.batch.preview([("b.zip", .running(0.5))])
            let work = app.work
            defer { work.batch.preview([]) }
            let url = try stow.archive("Next.zip", .plain)
            app.openPreferred(url)
            let session = try #require(app.archiveSession(for: url))
            session.glance.stopOpening()
            session.open(url)
            session.showMainWindow()
            try await stow.until("the archive") { session.browser?.isListing == false }
            try await stow.pass(.milliseconds(200))
            #expect(session.work === work && session.archiveWindow?.isVisible == true)
        }
    }

    /// The welcome had results of its own when an archive's window closed with some. Those were gone as soon
    /// as nothing ran there any more, a failure too.
    @Test func resultsWaitUntilTheWelcomeIsDoneWithItsOwn() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            let (session, _) = try await stow.show("Archive.zip", in: .first)
            let work = session.work, own = app.work
            defer {
                work.batch.preview([])
                own.batch.preview([])
            }
            work.batch.preview([("a.zip", .done)])
            own.batch.preview([("b.zip", .running(0.5))])
            try await stow.leave(session, .close)
            try await stow.until("the archive has closed") { session.browser == nil }
            try await stow.pass(.milliseconds(300))
            #expect(app.work === own && session.work === work && app.additionalSessions.contains { $0 === session })

            own.batch.preview([])
            try await stow.until("they're on the welcome") { app.work === work }
            try await stow.until("nothing of the archive is left") { app.additionalSessions.isEmpty }
        }
    }

    /// Stow doesn't quit while something runs, and shows it. The archive it ran in had closed: a window with
    /// nothing in it came up, or another archive.
    @Test(arguments: [false, true]) func quittingShowsWhatAClosedArchiveRuns(besideAnother: Bool) async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            if besideAnother { _ = try await stow.show("Other.zip", in: .first) }
            let (session, _) = try await stow.show("Archive.zip", in: besideAnother ? .another : .first)
            let work = session.work, own = app.work
            defer { work.batch.preview([]); own.batch.preview([]) }
            work.batch.preview([("a.zip", .running(0.5))])
            // The welcome's own results are in the way.
            if !besideAnother { own.batch.preview([("b.zip", .done)]) }
            try await stow.leave(session, .close)
            try await stow.until("the archive has closed") { session.browser == nil }
            try await stow.pass(.milliseconds(300))

            app.presentWhatRuns()
            try await stow.until("the welcome with it") { !stow.open("welcome").isEmpty && app.work === work }
            // It stays, and no window without an archive comes up.
            try await stow.pass(.milliseconds(500))
            #expect(!stow.open("welcome").isEmpty && stow.open("archive").count == (besideAnother ? 1 : 0))

            work.batch.preview([])
            if besideAnother {
                try await stow.until("the welcome has gone") { stow.open("welcome").isEmpty }
            } else {
                try await stow.until("the welcome's own results") { app.work === own }
            }
        }
    }

    /// Refused while files from Finder were still being looked at: the archive opened last came forward instead of
    /// the one used last, and the Pack sheet came up there. The long release test found it once in 300 sequences.
    @Test func aRefusedQuitKeepsTheArchiveUsedLast() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            let (first, window) = try await stow.show("First.zip", in: .first)
            let (second, _) = try await stow.show("Second.zip", in: .another)
            first.presentArchive()
            app.pack([try stow.archive("Loose.zip")])
            #expect(app.isBusy)
            app.presentWhatRuns()
            #expect(app.mostRecentArchiveSession === first)
            try await stow.until("the Pack sheet") { first.packRequest != nil || second.packRequest != nil }
            #expect(first.packRequest != nil && second.packRequest == nil)
            try await stow.until("it's up") { window.attachedSheet != nil }
            first.packRequest = nil
            try await stow.until("it has closed") { window.attachedSheet == nil }
        }
    }

    /// Both ask on the welcome then, and the second question answered the first with nothing.
    @Test func aQuestionWaitsForTheOneTheWelcomeAsks() async throws {
        try await StowWindows.run { stow in
            let app = stow.app
            let (session, _) = try await stow.show("Archive.zip", in: .first)
            let work = session.work, own = app.work
            defer {
                work.batch.preview([])
                own.batch.preview([])
            }
            work.batch.preview([("a.zip", .running(0.5))])
            own.batch.preview([("b.zip", .running(0.5))])
            let second = PasswordPrompt.Question(archiveName: "a.zip", purpose: .batchExtract, isRetry: false)
            let answers = (Task.immediate { await own.batch.passwords.ask(stow.question) },
                           Task.immediate { await work.batch.passwords.ask(second) })
            #expect(app.passwords.question == stow.question && session.passwords.question == second)
            session.archiveWindow?.performClose(nil)
            try await stow.until("the archive has closed") { session.browser == nil }
            try await stow.pass(.milliseconds(400))
            #expect(app.passwords.question == stow.question)

            app.passwords.answer("one", to: stow.question.id)
            #expect(await answers.0.value == "one")
            try await stow.until("the second question") { app.passwords.question == second }
            app.passwords.answer("two", to: second.id)
            #expect(await answers.1.value == "two")
        }
    }

    /// Checking several archives came to a password as the window closed.
    @Test func aQuestionGoesWithTheWorkThatAsksIt() async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Archive.zip", in: .first)
            session.batch.preview([("a.zip", .running(0.5))])
            let work = session.work
            defer { work.batch.preview([]) }
            let answer = Task.immediate { await work.batch.passwords.ask(stow.question) }
            #expect(session.passwords.question == stow.question && window.attachedSheet == nil)
            window.performClose(nil)
            try await stow.until("its sheet, on the welcome") { stow.asks(in: stow.app) }
            #expect(session.passwords.question == nil && work.batch.passwords.isAsking)
            stow.app.passwords.answer("swordfish", to: try #require(stow.app.passwords.question).id)
            #expect(await answer.value == "swordfish")
        }
    }

    // MARK: Glance under a sheet

    /// The Pack sheet went over to Glance empty, and was gone when Glance closed: after a finished step, or
    /// for the full window that Finder asked for. It waited until Glance was back.
    @Test(arguments: Place.allCases) func aPackSheetKeepsItsWindow(place: Place) async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Archive.zip", in: place)
            #expect(!session.isUnderSheet)
            session.askToPack(try stow.request("a.txt"))
            try await stow.until("the Pack sheet") { window.attachedSheet != nil }
            #expect(session.isUnderSheet, "Switch to Glance is off")
            try stow.cancel(try #require(window.attachedSheet))
            try await stow.until("no sheet") { !session.isUnderSheet && session.packRequests.isEmpty }

            session.glance.collapse(animated: false)
            try await stow.until("Glance") { session.glance.window?.isVisible == true && !window.isVisible }
            session.askToPack(try stow.request("b.txt"))
            try await stow.until("the Pack sheet in Glance") { session.glance.window?.attachedSheet != nil }
            let sheet = try #require(session.glance.window?.attachedSheet)
            #expect(session.isUnderSheet, "Open in Full Window is off")
            // A step that's done, with Settings › Extraction set to close the window after it.
            session.browser?.onCloseWindow?()
            // Open in Stow, from Quick Look or Finder.
            session.openInBrowser(try #require(session.browser?.archive.source?.url))
            try await stow.pass(.milliseconds(300))
            #expect(session.glance.isShown && session.glance.window?.attachedSheet === sheet && !window.isVisible)
            try stow.cancel(sheet)
            try await stow.until("no sheet in Glance") { !session.isUnderSheet && session.packRequests.isEmpty }
            session.browser?.onCloseWindow?()
            #expect(!session.glance.isShown)
        }
    }

    /// Glance can close while Stow extracts what it's going to pack.
    @Test(arguments: Place.allCases) func whatGlanceExtractedIsAskedAboutOnScreen(place: Place) async throws {
        try await StowWindows.run { stow in
            let (session, _) = try await stow.show("Archive.zip", in: place)
            session.glance.collapse(animated: false)
            session.extractAndRepack(try #require(session.browser))
            session.glance.close()
            try await stow.until("the Pack sheet") { stow.app.archiveSessions.contains { $0.packRequest != nil && $0.isUnderSheet } }
        }
    }

    enum Sheet: CaseIterable { case pack, encoding, move, notice }

    /// Glance's question is a card in the window, with everything behind it off. That took the sheets in Glance
    /// along: one in front of the question had neither a button nor a key that worked, nobody got to the question
    /// under it, and Stow, at work until it was answered, refused to quit. The long release test found it.
    @Test(arguments: Sheet.allCases, [false, true]) func aSheetInGlanceCanBeClosedOverAQuestion(sheet: Sheet, questionFirst: Bool) async throws {
        try await StowWindows.run { stow in
            let (session, _) = try await stow.show("Archive.zip", in: .first)
            session.glance.collapse(animated: false)
            try await stow.until("Glance") { session.glance.window?.isVisible == true }
            let glance = try #require(session.glance.window), model = try #require(session.browser)
            @MainActor func show() async throws {
                switch sheet {
                case .pack: session.askToPack(try stow.request("a.txt"))
                case .encoding: model.isChoosingEncoding = true
                case .move: model.moveRequest = MoveRequest(items: ["one.txt"], archiveName: "Archive.zip", folders: ["Folder"]) { _ in }
                case .notice: model.editSession.showsReadOnly = true
                }
                try await stow.until("the sheet") { glance.attachedSheet != nil }
            }
            if !questionFirst { try await show() }
            // As for a locked archive that Finder extracts meanwhile.
            let answer = Task.immediate { await session.passwords.ask(stow.question) }
            try await stow.pass(.milliseconds(300))
            if questionFirst { try await show() }

            try stow.cancel(try #require(glance.attachedSheet))
            try await stow.until("the sheet has closed") { glance.attachedSheet == nil }
            #expect(session.passwords.question != nil)
            try stow.cancel(glance)
            try await stow.until("the question has gone") { session.passwords.question == nil }
            #expect(await answer.value == nil)
            #expect(session.glance.isShown)
        }
    }

    // MARK: The window an archive is in

    /// While another app is in front, no window of Stow's is key. A Glance that had closed then went on as
    /// the archive's window: a finished step didn't close the full one, and questions went where nobody
    /// could see them. Tests run like that.
    @Test(arguments: Place.allCases) func theArchiveIsInTheWindowThatShowsIt(place: Place) async throws {
        try await StowWindows.run { stow in
            let (session, window) = try await stow.show("Archive.zip", in: place)
            let model = try #require(session.browser)
            #expect(model.editingWindow === window)
            session.glance.collapse(animated: false)
            try await stow.until("Glance") { session.glance.window?.isVisible == true && !window.isVisible }
            #expect(model.editingWindow === session.glance.window)
            session.glance.expand(byKeyboard: true)
            try await stow.until("the full window") { window.isVisible && !session.glance.isShown }
            try await stow.pass(.milliseconds(200))
            #expect(model.editingWindow === window)

            // A step that's done, with Settings › Extraction set to close the window after it.
            model.onCloseWindow?()
            try await stow.until("closed") { !window.isVisible && session.browser == nil }
        }
    }

    /// The hidden window's view is rebuilt for every archive the session opens.
    @Test func aHiddenViewLeavesTheArchiveInItsWindow() {
        let model = BrowserModel(archive: SampleArchive.make())
        let full = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let glance = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let inFull = EditingWindowDelegate(), inGlance = EditingWindowDelegate()
        defer { (full.delegate, glance.delegate) = (nil, nil) }
        inFull.attach(full, model: model, isShown: true)
        inGlance.attach(glance, model: model, isShown: false)
        #expect(model.editingWindow === full)
        inGlance.attach(glance, model: model, isShown: true)
        inFull.attach(full, model: model, isShown: false)
        #expect(model.editingWindow === glance)
    }
}

/// The running app with its own windows, see-through: the archives' and the welcome, which is
/// SwiftUI's, the others' and Glance. `AppRoot` hands over between them only there.
@MainActor
private final class StowWindows {
    let app: AppState
    private let folder: TemporaryFolder
    private let before: UserDefaults
    private let suite = "WindowClosing.\(UUID().uuidString)"
    private var observer: (any NSObjectProtocol)?

    static func run(_ body: (StowWindows) async throws -> Void) async throws {
        let stow = try StowWindows()
        do { try await body(stow) } catch {
            await stow.close()
            throw error
        }
        await stow.close()
    }

    private init() throws {
        app = try #require(Self.delegate()?.app, "the running app's state")
        folder = try TemporaryFolder()
        before = app.presentationDefaults
        let store = try #require(UserDefaults(suiteName: suite))
        store.set("lastUsed", forKey: SettingsKeys.archiveWindowMode)
        app.presentationDefaults = store
        // As in the app. Whether another suite had turned it on decided what these tests saw (#576).
        ClosedWindows.shared.install()
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.hide() }
        }
    }

    /// SwiftUI is the app's delegate and passes on what Stow's own answers.
    private static func delegate() -> AppDelegate? {
        if let own = NSApp.delegate as? AppDelegate { return own }
        let selector = #selector(NSApplicationDelegate.applicationDockMenu(_:))
        return (NSApp.delegate as? NSObject)?.forwardingTarget(for: selector) as? AppDelegate
    }

    private static func scene(_ name: String) -> [NSWindow] {
        NSApp.windows.filter { window in
            let id = window.identifier?.rawValue ?? ""
            return id == name || id.hasPrefix(name + "-")
        }
    }

    private static func hide() {
        let windows = ["welcome", "archive", "glance"].flatMap(scene) + NSApp.windows.filter { $0.sheetParent != nil }
        for window in windows where window.alphaValue != 0 {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
        }
    }

    func open(_ name: String) -> [NSWindow] { Self.scene(name).filter(\.isVisible) }

    /// Does what `ApplicationLifecycle` does when something changes, which tests don't have running.
    func pass(_ time: Duration) async throws {
        let end = ContinuousClock.now + time
        repeat {
            Self.hide()
            app.releaseFinishedWork()
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < end
    }

    /// Nothing in Stow gets a turn, as on a Mac that's busy with other things.
    func hold(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func until(_ comment: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await pass(.milliseconds(10)) }
        let holds = condition()
        try #require(holds, holds ? comment : "\(comment.rawValue). There is: \(situation)")
    }

    /// For a failure that only GitHub sees.
    private var situation: String {
        let windows = ["welcome", "archive", "glance"].flatMap(open).map { window in
            "\(window.identifier?.rawValue.prefix(12) ?? "")\(window.attachedSheet == nil ? "" : " under a sheet")"
        }
        let sessions = app.archiveSessions.enumerated().map { index, session in
            "\(index): question \(session.passwords.question != nil), closed \(session.mainWindowDismissed), "
                + "archive \(session.browser != nil), pack requests \(session.packRequests.count)"
        }
        return "windows \(windows), sessions \(sessions), without content \(ClosedWindows.shared.released.sorted())"
    }

    /// Closes the archive's window, or Glance, and waits for that.
    func leave(_ session: AppState, _ leaving: WindowClosingTests.Leaving) async throws {
        let window = try #require(session.archiveWindow)
        var hasClosed = false
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
            MainActor.assumeIsolated { hasClosed = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        switch leaving {
        case .close: window.performClose(nil)
        case .closeArchive: session.closeArchive()
        case .glance:
            session.glance.collapse(animated: false)
            session.glance.close()
        }
        try await until("the window has closed") { hasClosed }
    }

    /// Opened as from Finder: on screen with its whole title bar.
    func show(_ name: String, _ content: Content = .plain, in place: WindowClosingTests.Place) async throws -> (session: AppState, window: NSWindow) {
        if place == .another, !app.archiveSessions.contains(where: \.isOnScreen) { _ = try await show("First.zip", in: .first) }
        let url = try archive(name, content)
        app.openPreferred(url)
        try await until("\(name) is on screen") {
            guard let session = app.archiveSession(for: url), session.browser?.isListing == false else { return false }
            return session.archiveWindow?.isVisible == true && (session.archiveWindow?.toolbar?.items.count ?? 0) > 1
        }
        let session = try #require(app.archiveSession(for: url))
        #expect(session !== app && app.archiveSessions.filter(\.isOnScreen).count == (place == .first ? 1 : 2))
        return (session, try #require(session.archiveWindow))
    }

    /// `sealed` needs a password for its files, `locked` for their names. A step in `damaged` fails, and
    /// `broken` isn't an archive.
    enum Content { case plain, sealed, locked, damaged, broken }

    func archive(_ name: String, _ content: Content = .plain) throws -> URL {
        let url = folder.url.appending(path: name)
        switch content {
        case .plain: try ZipFixture(entries: [.file("one.txt", "one"), .file("two.txt", "two")]).write(to: url)
        case .sealed: try sevenZip(["-tzip", "-mem=ZipCrypto"], to: url)
        case .locked: try sevenZip(["-t7z", "-mhe=on"], to: url)
        case .damaged:
            try ZipFixture(entries: [.file("one.txt", String(repeating: "one", count: 100))]).write(to: url)
            var bytes = try Data(contentsOf: url)
            bytes[bytes.startIndex + 60] ^= 0xFF
            try bytes.write(to: url)
        case .broken: try Data("plain words".utf8).write(to: url)
        }
        // Stow waits for a file that has just changed, in case it's still being written.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
        return url
    }

    private func sevenZip(_ options: [String], to url: URL) throws {
        try Data("one".utf8).write(to: folder.url.appending(path: "one.txt"))
        let process = Process()
        process.executableURL = try #require(SevenZip.bundled()).executable
        process.arguments = ["a", "-bso0", "-bsp0", "-pswordfish"] + options + [url.path, "one.txt"]
        process.currentDirectoryURL = folder.url
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// As for one of several archives that are extracted.
    let question = PasswordPrompt.Question(archiveName: "Sealed.zip", purpose: .batchExtract, isRetry: false)

    /// The question is up in a window that belongs to `session`.
    func asks(in session: AppState) -> Bool {
        session.passwords.question != nil
            && [session.archiveWindow, session.welcomeWindow].contains { $0?.isVisible == true && $0?.attachedSheet != nil }
    }

    /// As Finder's Compress with Stow… asks.
    func request(_ name: String) throws -> PackRequest {
        let url = folder.url.appending(path: name)
        try Data(name.utf8).write(to: url)
        var request = PackRequest(files: [PackFile(path: name, size: 1, isFolder: false, source: url)])
        request.origins = [url]
        return request
    }

    /// Esc.
    func cancel(_ sheet: NSWindow) throws {
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        #expect(sheet.performKeyEquivalent(with: key))
    }

    private var isAtTheStart: Bool {
        app.archiveSessions.count == 1 && !app.usesBrowserWindow && !app.glance.isShown && app.packRequests.isEmpty
            && app.passwords.question == nil
            && !["archive", "glance", "welcome"].contains { !open($0).isEmpty }
    }

    /// By force where it takes that, so one test says nothing about the next.
    private func close() async {
        for _ in 0..<20 where !isAtTheStart {
            for session in app.archiveSessions {
                if let question = session.passwords.question { session.passwords.answer(nil, to: question.id) }
                while session.packRequest != nil { session.packRequest = nil }
                for window in [session.archiveWindow, session.glance.window, session.welcomeWindow].compactMap(\.self) {
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                }
                session.browser?.cancelActivity()
                session.glance.close()
                if session.browser != nil { session.closeArchive() }
            }
            try? await pass(.milliseconds(120))
            // Stow closes an archive's window itself. In the moment between its archive going and that,
            // closing it here can crash SwiftUI (#460).
            for _ in 0..<50 where !open("archive").isEmpty { try? await pass(.milliseconds(20)) }
            for name in ["archive", "welcome", "glance"] { open(name).forEach { $0.close() } }
            // A step that failed without a window is only reached this way.
            for session in app.archiveSessions where session === app || session.hasLifetimeWork { session.prepareToShowMainWindow() }
        }
        #expect(isAtTheStart, "Stow is as it was")
        if let observer { NotificationCenter.default.removeObserver(observer) }
        app.presentationDefaults = before
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        folder.cleanUp()
    }
}
