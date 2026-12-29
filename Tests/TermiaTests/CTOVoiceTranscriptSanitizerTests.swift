import XCTest
@testable import ChatableModule

final class CTOVoiceTranscriptSanitizerTests: XCTestCase {
    private func settle(_ duration: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    // MARK: - Real-world hallucination loops observed on Termiable macOS

    func testCollapsesTuVoisRepeatedFiftyTimesAtStartOfMessage() {
        let prefix = (["Tu vois"] + Array(repeating: "tu vois", count: 49)).joined(separator: ", ")
        let input = "\(prefix), il faut corriger le bug sur Termiable."
        XCTAssertTrue(CTOVoiceTranscriptSanitizer.hasRepetitionLoop(input))
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(input),
            "Tu vois, il faut corriger le bug sur Termiable."
        )
    }

    func testCollapsesTuVoisRepeatedSeventyTimesStandalone() {
        let input = (["Tu vois"] + Array(repeating: "tu vois", count: 69)).joined(separator: ", ") + ","
        XCTAssertEqual(CTOVoiceTranscriptSanitizer.sanitize(input), "Tu vois")

        let withPeriod = (["Tu vois"] + Array(repeating: "tu vois", count: 69)).joined(separator: ", ") + "."
        XCTAssertEqual(CTOVoiceTranscriptSanitizer.sanitize(withPeriod), "Tu vois.")
    }

    func testCollapsesJeu1RegrateLeRepeatedFifteenTimes() {
        let repeated = "Jeu1 · regraté le " + Array(repeating: "jeu1 · regraté le", count: 14).joined(separator: " ")
        XCTAssertTrue(CTOVoiceTranscriptSanitizer.hasRepetitionLoop(repeated))
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(repeated),
            "Jeu1 · regraté le"
        )

        // With trailing partial echo ("jeu1") at the end of the loop
        let withTrailingPartial = repeated + " jeu1"
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(withTrailingPartial),
            "Jeu1 · regraté le"
        )

        // Followed by normal French speech
        let withSuffix = repeated + " et ensuite lance les tests."
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(withSuffix),
            "Jeu1 · regraté le et ensuite lance les tests."
        )
    }

    func testCollapsesSingleWordPathologicalLoopsAndMultipleDistinctLoops() {
        let singleWordLoop = "Je veux vraiment vraiment vraiment vraiment vraiment corriger ce bug."
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(singleWordLoop),
            "Je veux vraiment corriger ce bug."
        )

        let multipleLoops = "Tu vois, tu vois, tu vois, tu vois, on vérifie d'abord, et puis voilà, et puis voilà, et puis voilà."
        XCTAssertEqual(
            CTOVoiceTranscriptSanitizer.sanitize(multipleLoops),
            "Tu vois, on vérifie d'abord, et puis voilà."
        )
    }

    // MARK: - Natural French preservation

    func testPreservesNaturalFrenchSentencesAndLegitimateRepetitions() {
        let naturalSentences = [
            "Oui oui, c'est très très bien, nous nous sommes compris.",
            "Si si, vous vous êtes trompés sur ce point.",
            "Bon bon, on va faire un essai rapide.",
            "Toc toc toc, qui est là ?",
            "Tu vois, tu vois ce que je veux dire ?",
            "Lance les tests unitaires sur Termiable, vérifie le diff, puis commit et push sur dev.",
            "Vérifie les fichiers jeu1, jeu2 et jeu3 dans le dossier Sources/ChatableModule.",
            "Le serveur ovh3 répond bien, mais Caffeine est encore en train de compiler.",
            "C’est l’heure d’ouvrir une pull request propre sur GitHub.",
        ]

        for sentence in naturalSentences {
            XCTAssertFalse(
                CTOVoiceTranscriptSanitizer.hasRepetitionLoop(sentence),
                "False positive loop detected on natural sentence: \(sentence)"
            )
            XCTAssertEqual(
                CTOVoiceTranscriptSanitizer.sanitize(sentence),
                sentence,
                "Natural sentence was unexpectedly modified: \(sentence)"
            )
        }
    }

    // MARK: - End-to-end delivery through CTOVoiceEngine

    func testVoiceEngineSanitizesLoopingTranscriptBeforeDelivery() {
        let floor = CTOSpeechFloor()
        let router = CTODictationRouter()
        let prefs = CTOVoicePreferences(reviewMode: .immediate)
        let tab = FakeVoiceTab(prefs, floor: floor, router: router)
        tab.visibility = .focused
        defer { tab.engine.stop() }

        tab.press()
        tab.release()
        settle(0.35)
        XCTAssertEqual(tab.transcriptions.count, 1)

        let looping = (["Tu vois"] + Array(repeating: "tu vois", count: 49)).joined(separator: ", ") + ", lance le build dev."
        tab.transcriptions[0](looping)
        settle(0.05)

        XCTAssertEqual(tab.sent, ["Tu vois, lance le build dev."])
    }
}
