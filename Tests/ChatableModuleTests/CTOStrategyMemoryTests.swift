import XCTest
@testable import ChatableModule

final class CTOStrategyMemoryTests: XCTestCase {
    private var root: URL!
    private let termia = CTOScopeTarget(label: "Termiable", directory: "/work/termia")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cto-strategy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func memory(_ day: String = "2027-01-02") -> CTOStrategyMemory {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = formatter.date(from: day + " 12:00")!
        return CTOStrategyMemory(root: root, now: { date })
    }

    private func file(_ relative: String) -> URL { root.appendingPathComponent("Projects/" + relative) }

    @discardableResult private func write(_ text: String, to relative: String) throws -> URL {
        let url = file(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func text(_ relative: String) throws -> String { try String(contentsOf: file(relative), encoding: .utf8) }

    // MARK: Creation

    func testFirstEntryCreatesOneDedicatedNoteBesideTheExistingOnes() throws {
        try write("---\ntitle: Mimpli\n---\n\n# Mimpli\n\n## Roadmap\n\nNotes longues.\n", to: "termia/termia.md")
        let before = try text("termia/termia.md")
        XCTAssertFalse(try memory().read(termia).exists, "Reading creates nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file("termia").path), ["termia.md"])

        let result = try memory().update(termia, section: .decisions, content: "Une fiche par projet.")
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.note.url.lastPathComponent, "Strategie CTO - termia.md")
        XCTAssertEqual(try text("termia/Strategie CTO - termia.md"), """
        ---
        title: "Stratégie CTO — termia"
        aliases: ["Stratégie CTO termia"]
        created: 2027-01-02
        updated: 2027-01-02
        tags: [projet, strategie, cto]
        ---

        # Stratégie CTO — termia

        Fiche générale : [[Projects/termia/termia|termia]]

        ## Décisions architecturales

        - 2027-01-02 — Une fiche par projet.

        """)
        XCTAssertEqual(try text("termia/termia.md"), before, "The project's other notes are never written")
    }

    func testFiveSectionsAreWrittenInOrderAndReadBack() throws {
        for section in CTOStrategySection.allCases.reversed() {
            try memory().update(termia, section: section, content: "Entrée \(section.rawValue)")
        }
        let note = try memory().read(termia)
        XCTAssertEqual(note.bodies, [
            .roadmap: "- Entrée roadmap",
            .decisions: "- 2027-01-02 — Entrée decisions",
            .progress: "- 2027-01-02 — Entrée progress",
            .debt: "- Entrée debt",
            .blockers: "- Entrée blockers",
        ])
        let headings = try text("Termiable/Strategie CTO - Termiable.md").components(separatedBy: "\n").filter { $0.hasPrefix("## ") }
        XCTAssertEqual(headings, ["## Roadmap", "## Décisions architecturales", "## Avancement", "## Dette technique", "## Blocages"])
    }

    func testMissingVaultIsReportedAndNeverCreated() throws {
        let absent = root.appendingPathComponent("absent")
        let memory = CTOStrategyMemory(root: absent)
        XCTAssertFalse(memory.isAvailable)
        XCTAssertNil(memory.index(of: [termia], timeout: 5))
        XCTAssertThrowsError(try memory.read(termia)) { XCTAssertEqual($0 as? CTOStrategyError, .memoryUnavailable) }
        XCTAssertThrowsError(try memory.update(termia, section: .debt, content: "x"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
    }

    // MARK: Preservation

    private let edited = """
    ---
    created: 2026-12-01
    updated: 2026-12-01
    owner: Jeremy
    ---

    # Ma stratégie

    Texte libre.

    ## Roadmap
    1. Linux
    2. iOS

    ## Idées personnelles

    ```markdown
    ## Blocages
    exemple
    ```

    ## AVANCEMENT

    - 2026-12-01 — Début.
      Détail indenté.
    ## Dette technique

    Un paragraphe.
    """

    func testAppendOnlyAddsItsLinesToANoteEditedInObsidian() throws {
        try write(edited, to: "termia/Strategie CTO - termia.md")
        try memory().update(termia, section: .progress, content: "Livré.\nAvec preuve.")
        try memory().update(termia, section: .debt, content: "- Tests lents")
        try memory().update(termia, section: .blockers, content: "Compte Apple")

        let expected = edited
            .replacingOccurrences(of: "updated: 2026-12-01", with: "updated: 2027-01-02")
            .replacingOccurrences(of: "  Détail indenté.\n", with: "  Détail indenté.\n- 2027-01-02 — Livré.\n  Avec preuve.\n\n")
            + "\n\n- Tests lents\n\n## Blocages\n\n- Compte Apple\n"
        XCTAssertEqual(try text("termia/Strategie CTO - termia.md"), expected)
    }

    func testWindowsLineEndingsAreKept() throws {
        try write(edited.replacingOccurrences(of: "\n", with: "\r\n"), to: "termia/Strategie CTO - termia.md")
        try memory().update(termia, section: .debt, content: "Tests lents")
        let result = try text("termia/Strategie CTO - termia.md")
        XCTAssertTrue(result.contains("Un paragraphe.\r\n\r\n- Tests lents\r\n"))
        XCTAssertFalse(result.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
    }

    func testReplaceNeedsTheRevisionOfTheCurrentSection() throws {
        try write(edited, to: "termia/Strategie CTO - termia.md")
        let original = try text("termia/Strategie CTO - termia.md")
        XCTAssertThrowsError(try memory().update(termia, section: .roadmap, content: "iOS", mode: .replace)) {
            XCTAssertEqual($0 as? CTOStrategyError, .revisionRequired(.roadmap))
        }
        let revision = try XCTUnwrap(memory().read(termia).revision(of: .roadmap))
        XCTAssertEqual(try text("termia/Strategie CTO - termia.md"), original)

        // The user edits the note in Obsidian after CTO read it.
        try write(original.replacingOccurrences(of: "2. iOS", with: "2. Android"), to: "termia/Strategie CTO - termia.md")
        XCTAssertThrowsError(try memory().update(termia, section: .roadmap, content: "iOS", mode: .replace, revision: revision)) {
            XCTAssertEqual($0 as? CTOStrategyError, .outdatedRevision(.roadmap))
        }
        XCTAssertTrue(try text("termia/Strategie CTO - termia.md").contains("2. Android"))

        // A change elsewhere in the note does not prevent the replacement.
        let current = try XCTUnwrap(memory().read(termia).revision(of: .roadmap))
        try memory().update(termia, section: .debt, content: "Autre section")
        try memory().update(termia, section: .roadmap, content: "1. iOS", mode: .replace, revision: current)
        let result = try text("termia/Strategie CTO - termia.md")
        XCTAssertTrue(result.contains("## Roadmap\n\n1. iOS\n\n## Idées personnelles\n\n```markdown\n## Blocages\nexemple\n```"))
        XCTAssertTrue(result.contains("owner: Jeremy") && result.contains("Texte libre.") && result.contains("- Autre section"))
    }

    func testEmptyReplacementRemovesTheSectionOnly() throws {
        try write(edited, to: "termia/Strategie CTO - termia.md")
        let revision = try memory().read(termia).revision(of: .progress)
        try memory().update(termia, section: .progress, content: "", mode: .replace, revision: revision)
        let note = try memory().read(termia)
        XCTAssertNil(note.bodies[.progress])
        XCTAssertEqual(note.bodies[.roadmap], "1. Linux\n2. iOS")
        XCTAssertEqual(note.bodies[.debt], "Un paragraphe.")
        XCTAssertFalse(try text("termia/Strategie CTO - termia.md").contains("AVANCEMENT"))
    }

    func testSectionDuplicatedByAMergeIsReadWholeAndReplacedOnce() throws {
        try write("# S\n\n## Blocages\n\n- A\n\n## Roadmap\n\n- R\n\n## Blocages\n\n- B\n", to: "termia/Strategie CTO - termia.md")
        let note = try memory().read(termia)
        XCTAssertEqual(note.bodies[.blockers], "- A\n- B")
        try memory().update(termia, section: .blockers, content: "- C", mode: .replace, revision: note.revision(of: .blockers))
        XCTAssertEqual(try text("termia/Strategie CTO - termia.md"), "# S\n\n## Blocages\n\n- C\n\n## Roadmap\n\n- R\n")
    }

    func testContentCannotBreakTheNoteApart() throws {
        try memory().update(termia, section: .roadmap, content: "Cap")
        try memory().update(termia, section: .decisions, content: "Choix\n## Roadmap\n```sh\n# commentaire\n```")
        let note = try memory().read(termia)
        XCTAssertEqual(note.bodies[.roadmap], "- Cap")
        XCTAssertEqual(note.bodies[.decisions], "- 2027-01-02 — Choix\n  ### Roadmap\n  ```sh\n  # commentaire\n  ```")

        let before = try Data(contentsOf: note.url)
        XCTAssertThrowsError(try memory().update(termia, section: .debt, content: "```\nouvert")) {
            XCTAssertEqual($0 as? CTOStrategyError, .unclosedCodeBlock)
        }
        XCTAssertThrowsError(try memory().update(termia, section: .debt, content: "  \n")) {
            XCTAssertEqual($0 as? CTOStrategyError, .emptyContent)
        }
        XCTAssertEqual(try Data(contentsOf: note.url), before)
    }

    func testNoteThatCannotBeEditedSafelyIsLeftUntouched() throws {
        let broken = "# S\n\n```\njamais fermé\n"
        try write(broken, to: "termia/Strategie CTO - termia.md")
        XCTAssertThrowsError(try memory().update(termia, section: .debt, content: "x")) {
            guard case .unexpectedStructure = $0 as? CTOStrategyError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try text("termia/Strategie CTO - termia.md"), broken)

        let latin1 = Data([0x23, 0x20, 0xE9, 0x0A])
        try latin1.write(to: file("termia/Strategie CTO - termia.md"))
        XCTAssertThrowsError(try memory().update(termia, section: .debt, content: "x"))
        XCTAssertEqual(try Data(contentsOf: file("termia/Strategie CTO - termia.md")), latin1)
    }

    func testRepeatedEntryIsWrittenOnceAndExistingDatesAreKept() throws {
        XCTAssertTrue(try memory().update(termia, section: .progress, content: "Version 2 livrée").changed)
        XCTAssertFalse(try memory().update(termia, section: .progress, content: "- Version 2 livrée").changed)
        try memory("2027-01-05").update(termia, section: .progress, content: "- 2027-01-03 — Correctif\n- Mesure")
        XCTAssertEqual(try memory().read(termia).bodies[.progress],
                       "- 2027-01-02 — Version 2 livrée\n- 2027-01-03 — Correctif\n- 2027-01-05 — Mesure")
    }

    func testConcurrentUpdatesAreAllKept() throws {
        let memory = memory()
        let target = termia
        DispatchQueue.concurrentPerform(iterations: 30) { index in
            _ = try? memory.update(target, section: index.isMultiple(of: 2) ? .debt : .blockers, content: "Entrée \(index)")
        }
        let note = try memory.read(termia)
        XCTAssertEqual(note.bodies[.debt]?.components(separatedBy: "\n").count, 15)
        XCTAssertEqual(note.bodies[.blockers]?.components(separatedBy: "\n").count, 15)
    }

    // MARK: Location

    func testProjectFolderIsReusedWhateverItsCaseOrMachine() throws {
        XCTAssertEqual(CTOStrategyMemory.match(["Termiable", "termia"], in: ["termia", "Termius"]), "termia")
        XCTAssertEqual(CTOStrategyMemory.match(["brefgo"], in: ["Brefgo"]), "Brefgo")
        XCTAssertEqual(CTOStrategyMemory.match(["atelier-animation"], in: ["Atelier animation"]), "Atelier animation")
        XCTAssertNil(CTOStrategyMemory.match(["video-2"], in: ["video 2", "video2"]), "Ambiguous names are not guessed")
        XCTAssertNil(CTOStrategyMemory.match(["termi"], in: ["termia"]))

        try write("x", to: "Formable/formable.md")
        let remote = CTOScopeTarget(directory: "/home/agentia/Projects/formable", connectionID: UUID(), connectionName: "agentia")
        try memory().update(remote, section: .debt, content: "x")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Projects").path), ["Formable"])
    }

    func testProjectNameCannotEscapeTheProjectsFolder() throws {
        for (name, expected) in [("../../secret", "secret"), ("a/b:c", "a-b-c"), ("Notes [v2]", "Notes -v2")] {
            XCTAssertEqual(CTOStrategyMemory.folderName(for: name), expected)
        }
        XCTAssertNil(CTOStrategyMemory.folderName(for: " .. "))
        let note = try memory().update(CTOScopeTarget(label: "../../dehors", directory: "/x/.."), section: .debt, content: "x").note
        XCTAssertEqual(note.url.deletingLastPathComponent().deletingLastPathComponent().path, root.appendingPathComponent("Projects").path)
    }

    // MARK: Results and index

    func testShortenedSectionHasNoRevision() throws {
        try memory().update(termia, section: .progress, content: "début " + String(repeating: "x", count: 2000) + " fin")
        try memory().update(termia, section: .debt, content: "courte")
        let result = try memory().read(termia).toControlDictionary(maxChars: 500)
        let sections = try XCTUnwrap(result["sections"] as? [String: [String: Any]])
        XCTAssertEqual(Set(sections.keys), Set(CTOStrategySection.allCases.map(\.rawValue)))
        XCTAssertEqual(sections["progress"]?["truncated"] as? Bool, true)
        XCTAssertNil(sections["progress"]?["revision"])
        XCTAssertTrue((sections["progress"]?["content"] as? String)?.hasSuffix(" fin") == true, "Latest entries are kept")
        XCTAssertNotNil(sections["debt"]?["revision"])
        XCTAssertEqual(sections["roadmap"]?["content"] as? String, "")
        let one = try memory().read(termia).toControlDictionary(only: .debt, maxChars: 500)
        XCTAssertEqual((one["sections"] as? [String: Any])?.keys.map { $0 }, ["debt"])
    }

    func testIndexNamesNotesWithoutTheirContent() throws {
        try memory().update(termia, section: .debt, content: "secret de contenu")
        let index = try XCTUnwrap(memory().index(of: [termia, CTOScopeTarget(directory: "/work/autre")], timeout: 5))
        XCTAssertEqual(index.entries, [.init(label: "Termiable", updated: "2027-01-02", sections: [.debt])])
        let reminder = CTOPromptBuilder.strategyReminder(index)
        XCTAssertTrue(reminder.contains("Termiable (à jour au 2027-01-02 ; debt)"))
        XCTAssertFalse(reminder.contains("secret de contenu"))
    }

    // MARK: Synchronization

    func testSeveralUpdatesTriggerOneSynchronizationAndFailureIsReported() throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock(); var value = 0
            func increment() { lock.withLock { value += 1 } }
        }
        let counter = Counter(), ran = expectation(description: "sync")
        let sync = CTOStrategySync(delay: 0.2) {
            counter.increment()
            ran.fulfill()
            throw CTOStrategySync.Failure(errorDescription: "hors ligne")
        }
        let memory = CTOStrategyMemory(root: root, sync: sync)
        for section in CTOStrategySection.allCases { try memory.update(termia, section: section, content: "x") }
        try memory.update(termia, section: .debt, content: "x") // unchanged
        wait(for: [ran], timeout: 5)
        let deadline = Date().addingTimeInterval(2)
        while sync.lastError == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(sync.lastError, "hors ligne")
        XCTAssertEqual(counter.lock.withLock { counter.value }, 1)
    }

    func testWorkSyncIsOptionalAndRunsFromTheHomeFolder() throws {
        XCTAssertNil(CTOStrategySync.workSync(home: root, environment: ["PATH": "/nonexistent"]))
        XCTAssertFalse(CTOStrategySync(runner: nil).isAvailable)
        let command = root.appendingPathComponent(".local/bin/work-sync")
        try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        func install(_ script: String) throws -> CTOStrategySync.Runner {
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: command)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
            return try XCTUnwrap(CTOStrategySync.workSync(home: root, environment: ["PATH": "/usr/bin:/bin"], retryDelay: 0))
        }
        try install("echo \"$1\" > called")()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("called"), encoding: .utf8), "sync\n")
        XCTAssertThrowsError(try install("echo conflit >&2; exit 1")()) { XCTAssertEqual($0.localizedDescription, "conflit") }
    }
}
