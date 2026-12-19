import XCTest
@testable import LayoutBuddy

final class LayoutDeciderTests: XCTestCase {
    private let decider = LayoutDecider()

    func testKnownWordTypedInWrongLayoutConverts() {
        XCTAssertEqual(decider.decide("ghbdsn", typedIn: .latin), .convert("привіт"))
        XCTAssertEqual(decider.decide("руддщ", typedIn: .cyrillic), .convert("hello"))
    }

    func testKnownWordInItsOwnLayoutIsKept() {
        XCTAssertEqual(decider.decide("hello", typedIn: .latin), .keep)
        XCTAssertEqual(decider.decide("привіт", typedIn: .cyrillic), .keep)
    }

    func testUserWordMakesBothReadingsPlausible() {
        var decider = LayoutDecider()
        decider.isUserWord = { word, script in word == "ghbdsn" && script == .latin }
        XCTAssertEqual(decider.decide("ghbdsn", typedIn: .latin), .ambiguous("привіт"))
    }

    func testLatinPunctuationKeysInsideAWordMeanUkrainianLetters() {
        XCTAssertEqual(decider.decide("j[jxt", typedIn: .latin), .convert("охоче"))
    }

    func testShiftedKeyBeforeAMistypedWordIsItsCapital() {
        // "<" is Shift+Б, "{" Shift+Х, ":" Shift+Ж on Ukrainian-PC.
        let surname = decider.decide(token: "jylfhtyrj", afterShiftedKey: "<", typedIn: .latin)
        XCTAssertEqual(surname?.core, "<jylfhtyrj")
        XCTAssertEqual(surname?.decision, .convert("Бондаренко"))
        XCTAssertEqual(decider.decide(token: "nj", afterShiftedKey: "{", typedIn: .latin)?.decision, .convert("Хто"))
        XCTAssertEqual(decider.decide(token: "bnnz", afterShiftedKey: ":", typedIn: .latin)?.decision, .convert("Життя"))
    }

    func testShiftedKeyBeforeAWordTypedRightStaysPunctuation() {
        XCTAssertNil(decider.decide(token: "hello", afterShiftedKey: "\"", typedIn: .latin))
        XCTAssertNil(decider.decide(token: "div", afterShiftedKey: "<", typedIn: .latin))
        XCTAssertNil(decider.decide(token: "ghbdsn", afterShiftedKey: "(", typedIn: .latin), "same key in both layouts")
        XCTAssertNil(decider.decide(token: "Jylfhtyrj", afterShiftedKey: "<", typedIn: .latin), "already capitalized")
        XCTAssertNil(decider.decide(token: "руддщ", afterShiftedKey: "<", typedIn: .cyrillic))
    }

    func testAlwaysConvertListWins() {
        var decider = LayoutDecider()
        decider.isAlwaysConverted = { $0.lowercased() == "ghbdsn" || $0.lowercased() == "claude" }
        // "привіт" is a word typed right, but the user wants it converted.
        XCTAssertEqual(decider.decide("привіт", typedIn: .cyrillic), .convert("ghbdsn"))
        XCTAssertEqual(decider.decide(token: "Сдфгву", typedIn: .cyrillic).decision, .convert("Claude"))
        // The "." key typed with it comes along: "ю" is "." on the Latin layout.
        XCTAssertEqual(decider.decide(token: "сдфгвую", typedIn: .cyrillic).decision, .convert("claude."))
        // Only into the word on the list, not out of it.
        XCTAssertEqual(decider.decide("claude", typedIn: .latin), .keep)
    }

    func testAlwaysConvertYieldsToAWordLearnedFromUndo() {
        var decider = LayoutDecider()
        decider.isAlwaysConverted = { $0 == "claude" }
        decider.isUserWord = { word, script in word == "сдфгву" && script == .cyrillic }
        XCTAssertNotEqual(decider.decide("сдфгву", typedIn: .cyrillic), .convert("claude"))
    }

    func testTrailingKeyIsALetterWhenThatMakesAKnownWord() {
        let result = decider.decide(token: "lzre.", typedIn: .latin)
        XCTAssertEqual(result.core, "lzre.")
        XCTAssertEqual(result.trailing, "")
        XCTAssertEqual(result.decision, .convert("дякую"))
    }

    func testTrailingKeyIsPunctuationOtherwise() {
        let result = decider.decide(token: "ghbdsn,", typedIn: .latin)
        XCTAssertEqual(result.core, "ghbdsn")
        XCTAssertEqual(result.trailing, ",")
        XCTAssertEqual(result.decision, .convert("привіт"))
    }

    func testUnknownWordsAreJudgedByLetterStatistics() {
        // Long, rare inflections that no lexicon lists.
        for (word, script) in [("перепрограмуванням", KeyboardLayoutConverter.Script.cyrillic),
                               ("misconfiguration", .latin)] {
            let other: KeyboardLayoutConverter.Script = script == .latin ? .cyrillic : .latin
            let typed = KeyboardLayoutConverter.convert(word, from: script, to: other)
            XCTAssertEqual(decider.decide(typed, typedIn: other), .convert(word))
        }
    }

    func testIdentifiersNamesAndAcronymsAreLeftAlone() {
        XCTAssertEqual(decider.decide("getValue", typedIn: .latin), .keep)
        XCTAssertEqual(decider.decide("Mykola", typedIn: .latin), .keep)
        XCTAssertEqual(decider.decide("kubectl", typedIn: .latin), .keep)
        XCTAssertEqual(decider.decide("PR", typedIn: .latin), .keep)
        XCTAssertEqual(decider.decide("don't", typedIn: .latin), .keep)
    }

    func testSingleLetters() {
        XCTAssertEqual(decider.decide("d", typedIn: .latin), .convert("в"))
        XCTAssertEqual(decider.decide("a", typedIn: .latin), .keep)
        // A capital letter on its own is too often a label ("Plan D").
        XCTAssertEqual(decider.decide("D", typedIn: .latin), .ambiguous("В"))
    }

    // Punctuation inside a Latin word isn't English, but domains, file names
    // and code aren't Ukrainian either — only real Ukrainian words convert.
    func testDomainsFileNamesAndCodeAreNotConverted() {
        for word in ["gmail.com", "google.com", "ukr.net", "file.txt", "index.html", "e.g", "i.e", "arr[i]", "a.m"] {
            XCTAssertEqual(decider.decide(word, typedIn: .latin), .keep, word)
        }
    }

    func testUkrainianWordsWithPunctuationKeysStillConvert() {
        for word in ["люди", "сюди", "охоче", "будь", "жовтий", "їжа", "хліб", "заходи", "дякую", "тюрма", "вежа"] {
            let typed = KeyboardLayoutConverter.convert(word, from: .cyrillic, to: .latin)
            XCTAssertEqual(decider.decide(typed, typedIn: .latin), .convert(word), typed)
        }
    }

    func testTwoInitialCapitalsAreFixedInTheRightLayout() {
        XCTAssertEqual(decider.decide("ПЕрших", typedIn: .cyrillic), .fixCase("Перших"))
        XCTAssertEqual(decider.decide("THese", typedIn: .latin), .fixCase("These"))
    }

    func testTwoInitialCapitalsDoNotBlockConversion() {
        // Used to be skipped as an "identifier" because of the inner capital.
        XCTAssertEqual(decider.decide("GHbdsn", typedIn: .latin), .convert("Привіт"))
    }

    func testTwoInitialCapitalsLeaveAcronymsAlone() {
        for word in ["IDs", "PCs", "URLs", "iPhone", "macOS", "USA", "ID"] {
            XCTAssertNil(LayoutDecider.fixingTwoInitialCapitals(word), word)
        }
        XCTAssertEqual(decider.decide("IDs", typedIn: .latin), .keep)
    }

    func testTwoInitialCapitalsLeaveNamesSpelledThatWayAlone() {
        for word in ["OAuth", "CMake", "VMware", "IPython", "IPsec", "DBus", "MBps", "GBps", "KBps", "JUnits"] {
            XCTAssertEqual(decider.decide(word, typedIn: .latin), .keep, word)
        }
    }

    // The word lists miss many forms ("літер"): the capitals are fixed anyway.
    func testTwoInitialCapitalsAreFixedInWordsMissingFromTheWordList() {
        XCTAssertEqual(decider.decide("ЛІтер", typedIn: .cyrillic), .fixCase("Літер"))
        XCTAssertEqual(decider.decide("ВИправлення", typedIn: .cyrillic), .fixCase("Виправлення"))
        XCTAssertEqual(decider.decide("KUbernetes", typedIn: .latin), .fixCase("Kubernetes"))
    }

    func testTwoInitialCapitalsRespectTheUserDictionary() {
        var decider = LayoutDecider()
        decider.isUserWord = { word, script in word == "THese" && script == .latin }
        XCTAssertEqual(decider.decide("THese", typedIn: .latin), .keep)
    }

    func testTwoInitialCapitalsCanBeTurnedOff() {
        var decider = LayoutDecider()
        decider.fixesTwoInitialCapitals = { false }
        XCTAssertEqual(decider.decide("ПЕрших", typedIn: .cyrillic), .keep)
    }

    /// The decider runs inside the event tap: it must stay far below the
    /// time it takes to type a key.
    func testDecisionIsFastEnoughForTheEventTap() {
        let words = ["ghbdsn", "hello", "gthtghjuhfvedfyyzv", "kubectl", "руддщ", "привіт", "j[jxt"]
        _ = decider.decide("warm", typedIn: .latin)   // load the models outside the timing
        let rounds = 2_000
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<rounds {
            for word in words { _ = decider.decide(word, typedIn: word.first!.isASCII ? .latin : .cyrillic) }
        }
        let perWord = (CFAbsoluteTimeGetCurrent() - start) / Double(rounds * words.count)
        XCTAssertLessThan(perWord, 50e-6, "decide() took \(perWord * 1e6) µs per word")
    }
}
