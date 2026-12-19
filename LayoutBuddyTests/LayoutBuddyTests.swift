import ApplicationServices
import Carbon
import CoreGraphics
import XCTest
@testable import LayoutBuddy

@MainActor
final class LayoutBuddyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AppCoordinator().testSetSimulationMode(true)
    }

    func testEnglishInputProducesUkrainianOutput() {
        let app = makeApp()

        XCTAssertEqual(app.convert("ghbdsn", from: "en", to: "uk"), "привіт")
    }

    func testEnglishWithCommaAndRealWordInputProducesUkrainianOutput() {
        let app = makeApp()

        XCTAssertEqual(app.convert(",elm", from: "en", to: "uk"), "будь")
    }

    func testUkrainianInputProducesEnglishOutput() {
        let app = makeApp()

        XCTAssertEqual(app.convert("руддщ", from: "uk", to: "en"), "hello")
    }

    func testConversionPreservesCase() {
        let app = makeApp()

        XCTAssertEqual(app.convert("Ghbdsn", from: "en", to: "uk"), "Привіт")
        XCTAssertEqual(app.convert("Руддщ", from: "uk", to: "en"), "Hello")
    }

    func testConversionRoundTrips() {
        let app = makeApp()

        let typed = "ghbdsn"
        let cyr = app.convert(typed, from: "en", to: "uk")
        XCTAssertEqual(app.convert(cyr, from: "uk", to: "en"), typed)
    }

    // Ukrainian-PC (as macOS ships it): ґ is on the backtick key and the
    // apostrophe ʼ on the backslash key.
    func testGheAndApostropheKeyMapping() {
        let app = makeApp()

        XCTAssertEqual(app.convert("`", from: "en", to: "uk"), "ґ")
        XCTAssertEqual(app.convert("ґ", from: "uk", to: "en"), "`")
        XCTAssertEqual(app.convert("g\\znm", from: "en", to: "uk"), "пʼять")
        XCTAssertEqual(app.convert("п’ять", from: "uk", to: "en"), "g\\znm")   // typographic apostrophe too
    }

    func testFlipLayoutOfASelection() throws {
        let typed = try XCTUnwrap(KeyboardLayoutConverter.flipLayout(of: "Ghbdsn/ Zr cghfdb&"))
        XCTAssertEqual(typed.text, "Привіт. Як справи?")
        XCTAssertEqual(typed.to, .cyrillic)
        // Flipping twice gives the original back.
        XCTAssertEqual(KeyboardLayoutConverter.flipLayout(of: typed.text)?.text, "Ghbdsn/ Zr cghfdb&")
        XCTAssertEqual(KeyboardLayoutConverter.flipLayout(of: "руддщ цщкдв")?.text, "hello world")
        XCTAssertNil(KeyboardLayoutConverter.flipLayout(of: "123 - 456"))
    }

    func testShiftedPunctuationMapsToTheSameKey() {
        let app = makeApp()

        XCTAssertEqual(app.convert("?", from: "en", to: "uk"), ",")
        XCTAssertEqual(app.convert("/", from: "en", to: "uk"), ".")
        XCTAssertEqual(app.convert("&$^#@", from: "en", to: "uk"), "?;:№\"")
        XCTAssertEqual(app.convert(",", from: "uk", to: "en"), "?")
        XCTAssertEqual(app.convert("{Ghbdsn}", from: "en", to: "uk"), "ХПривітЇ")
    }

    // The table read from the installed layouts matches the built-in one.
    func testKeyMapReadFromInstalledLayoutsMatchesBuiltIn() throws {
        guard let map = KeyMapBuilder.keyMap(latinLayoutID: "com.apple.keylayout.ABC",
                                             cyrillicLayoutID: "com.apple.keylayout.Ukrainian-PC") else {
            throw XCTSkip("ABC / Ukrainian-PC layouts not installed")
        }
        let builtIn = KeyboardLayoutConverter.KeyMap.ukrainianPC
        XCTAssertEqual(map.latinToCyrillic, builtIn.latinToCyrillic)
        XCTAssertEqual(map.latinLetterKeys, builtIn.latinLetterKeys)
    }

    func testUnmappedCharactersPassThroughUnchanged() {
        let app = makeApp()

        // Digits and unsupported language pairs leave text untouched.
        XCTAssertEqual(app.convert("123", from: "en", to: "uk"), "123")
        XCTAssertEqual(app.convert("hello", from: "en", to: "fr"), "hello")
    }

    // MARK: - WordReplacementPlanner (pure index/string geometry)

    private func planReplace(_ text: String, caret: Int, original: String,
                             converted: String, boundary: UnicodeScalar? = nil,
                             radius: Int = 8) -> WordReplacementPlanner.Plan? {
        WordReplacementPlanner.planReplacement(
            fullText: text as NSString, caret: caret,
            original: original, converted: converted,
            boundaryToInsert: boundary, contextRadius: radius)
    }

    func testPlanBakesSwallowedBoundary() {
        // Normal boundary (space) was swallowed and must be reinserted.
        let plan = planReplace("ghbdsn", caret: 6, original: "ghbdsn", converted: "привіт", boundary: " ")
        XCTAssertEqual(plan?.newText, "привіт ")
        XCTAssertEqual(plan?.newCaret, 7)
        XCTAssertEqual(plan?.correctedRange, NSRange(location: 0, length: 6))
    }

    func testPlanLeavesExistingBoundary() {
        // Special boundary (Enter) already in the document; gap == 1, none baked.
        let plan = planReplace("ghbdsn\n", caret: 7, original: "ghbdsn", converted: "привіт")
        XCTAssertEqual(plan?.newText, "привіт\n")
        XCTAssertEqual(plan?.newCaret, 7)
    }

    func testPlanMidWordHasNoBoundary() {
        let plan = planReplace("ghbdsn", caret: 6, original: "ghbdsn", converted: "привіт")
        XCTAssertEqual(plan?.newText, "привіт")
        XCTAssertEqual(plan?.newCaret, 6)
    }

    func testPlanReplacesWordWithPrecedingText() {
        let plan = planReplace("hello ghbdsn", caret: 12, original: "ghbdsn", converted: "привіт", boundary: " ")
        XCTAssertEqual(plan?.newText, "hello привіт ")
        XCTAssertEqual(plan?.newCaret, 13)
        XCTAssertEqual(plan?.correctedRange, NSRange(location: 6, length: 6))
        XCTAssertEqual(plan?.before, "hello ")
        XCTAssertEqual(plan?.after, " ")
    }

    func testPlanPicksMostRecentOccurrence() {
        // `.backwards` search must target the just-typed word, not an earlier one.
        let plan = planReplace("ghbdsn ghbdsn", caret: 13, original: "ghbdsn", converted: "привіт")
        XCTAssertEqual(plan?.newText, "ghbdsn привіт")
        XCTAssertEqual(plan?.correctedRange, NSRange(location: 7, length: 6))
    }

    func testPlanRefusesWhenLettersSitBetweenWordAndCaret() {
        // A letter in the "gap" means we'd corrupt text — must bail (→ keystroke fallback).
        XCTAssertNil(planReplace("ghbdsnx", caret: 7, original: "ghbdsn", converted: "привіт"))
    }

    func testPlanAllowsTwoCharBoundaryGapButNotThree() {
        XCTAssertNotNil(planReplace("ghbdsn. ", caret: 8, original: "ghbdsn", converted: "привіт"))
        XCTAssertNil(planReplace("ghbdsn   ", caret: 9, original: "ghbdsn", converted: "привіт"))
    }

    func testPlanRefusesWhenCaretBeforeWordStart() {
        XCTAssertNil(planReplace("ghbdsn", caret: 3, original: "ghbdsn", converted: "привіт"))
    }

    func testIsWholeWordBeforeCaret() {
        func whole(_ text: String, _ caret: Int, _ word: String) -> Bool {
            WordReplacementPlanner.isWholeWord(word, beforeCaret: caret, in: text as NSString)
        }
        XCTAssertTrue(whole("ghbdsn", 6, "ghbdsn"))                 // start of field
        XCTAssertTrue(whole("hi ghbdsn ", 10, "ghbdsn"))            // boundary already landed
        XCTAssertTrue(whole("hi ghbdsn more", 9, "ghbdsn"))
        XCTAssertFalse(whole("foocsv", 6, "csv"))                   // tail of a longer word
        XCTAssertFalse(whole("csvfoo", 3, "csv"))                   // glued to letters after the caret
        XCTAssertFalse(whole("hi ghbd", 7, "ghbdsn"))               // not in the field (yet)
    }

    func testPlanLastWordConvertsTrailingWord() {
        let plan = WordReplacementPlanner.planLastWord(
            fullText: "hello ghbdsn" as NSString, caret: 12,
            convert: { $0 == "ghbdsn" ? "привіт" : $0 }, contextRadius: 8)
        XCTAssertEqual(plan?.newText, "hello привіт")
        XCTAssertEqual(plan?.correctedRange, NSRange(location: 6, length: 6))
    }

    func testPlanLastWordSkipsTrailingBoundary() {
        let plan = WordReplacementPlanner.planLastWord(
            fullText: "ghbdsn " as NSString, caret: 7,
            convert: { $0 == "ghbdsn" ? "привіт" : $0 }, contextRadius: 8)
        XCTAssertEqual(plan?.newText, "привіт ")
        XCTAssertEqual(plan?.newCaret, 7)
    }

    func testPlanLastWordTreatsApostropheAsWordInternal() {
        let plan = WordReplacementPlanner.planLastWord(
            fullText: "qwe'rty" as NSString, caret: 7,
            convert: { $0.uppercased() }, contextRadius: 8)
        XCTAssertEqual(plan?.original, "qwe'rty")
        XCTAssertEqual(plan?.newText, "QWE'RTY")
    }

    func testPlanLastWordNilWhenConversionIsNoOp() {
        let plan = WordReplacementPlanner.planLastWord(
            fullText: "hello" as NSString, caret: 5,
            convert: { $0 }, contextRadius: 8)
        XCTAssertNil(plan)
    }

    func testAdjustedCaretInsideAndAfterReplacedRange() {
        // Caret inside the replaced word clamps to the new word length.
        XCTAssertEqual(
            WordReplacementPlanner.adjustedCaret(3, afterReplacing: NSRange(location: 0, length: 6), withLength: 4), 3)
        // Caret after the word shifts by the length delta.
        XCTAssertEqual(
            WordReplacementPlanner.adjustedCaret(10, afterReplacing: NSRange(location: 2, length: 3), withLength: 5), 12)
    }

    // MARK: - AX shell (replaceWord/correctLastWord on an in-memory TextTarget)

    func testReplaceWordOnTargetBakesBoundaryAndMovesCaret() {
        let app = makeApp()
        let target = FakeTextTarget("ghbdsn", caret: 6)
        let ok = app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                 boundaryToInsert: " ", restoreLangPrefix: "en")
        XCTAssertTrue(ok)
        XCTAssertEqual(target.text, "привіт ")
        XCTAssertEqual(target.selection, NSRange(location: 7, length: 0))
        XCTAssertEqual(target.writeCount, 1)
    }

    func testReplaceWordOnTargetWithPrecedingText() {
        let app = makeApp()
        let target = FakeTextTarget("hello ghbdsn", caret: 12)
        XCTAssertTrue(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                      boundaryToInsert: nil, restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "hello привіт")
        XCTAssertEqual(target.selection, NSRange(location: 12, length: 0))
    }

    func testReplaceWordOnTargetReturnsFalseAndLeavesStateWhenWriteFails() {
        let app = makeApp()
        let target = FakeTextTarget("ghbdsn", caret: 6)
        target.failWrite = true
        XCTAssertFalse(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                       boundaryToInsert: " ", restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "ghbdsn")                              // unchanged
        XCTAssertEqual(target.selection, NSRange(location: 6, length: 0))  // caret untouched
    }

    func testReplaceWordOnTargetRefusesActiveSelection() {
        let app = makeApp()
        let target = FakeTextTarget("ghbdsn", selection: NSRange(location: 0, length: 6))
        XCTAssertFalse(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                       boundaryToInsert: nil, restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "ghbdsn")
        XCTAssertEqual(target.writeCount, 0)
    }

    func testReplaceWordOnTargetRefusesWhenWordNotFound() {
        let app = makeApp()
        let target = FakeTextTarget("hello", caret: 5)
        XCTAssertFalse(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                       boundaryToInsert: nil, restoreLangPrefix: "en"))
        XCTAssertEqual(target.writeCount, 0)
    }

    func testCorrectLastWordOnTargetConvertsTrailingWord() {
        let app = makeApp()
        let target = FakeTextTarget("hello ghbdsn ", caret: 13)
        let ok = app.correctLastWord(on: target,
                                     convert: { app.convert($0, from: "en", to: "uk") },
                                     restoreLangPrefix: "en")
        XCTAssertTrue(ok)
        XCTAssertEqual(target.text, "hello привіт ")
        XCTAssertEqual(target.selection, NSRange(location: 13, length: 0))
    }

    func testReplaceWordFallsBackWhenAXReportsSuccessButTextUnchanged() {
        let app = makeApp()
        let target = FakeTextTarget("ghbdsn", caret: 6)
        target.lieOnReplace = true   // AX shim claims success but doesn't apply

        XCTAssertFalse(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                       boundaryToInsert: " ", restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "ghbdsn")                              // genuinely unchanged
        // Caret back where it was, so the keystroke fallback deletes the right characters.
        XCTAssertEqual(target.selection, NSRange(location: 6, length: 0))
    }

    // Bug: Telegram applies the AX edit but reports a failure; trusting the
    // error made the keystroke fallback correct the word a second time.
    func testAXEditThatReportsFailureButAppliesCountsAsDone() {
        let app = makeApp()
        let target = FakeTextTarget("ok ghbdsn", caret: 9)
        target.applyButReportFailure = true

        XCTAssertTrue(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                      boundaryToInsert: " ", restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "ok привіт ")
        XCTAssertEqual(target.selection, NSRange(location: 10, length: 0))
    }

    // Bug: selecting the word made Telegram commit its autocorrection
    // ("lzre" → "lore") and the replacement landed after it: "loreдяку".
    func testAutocorrectionCommittedOnSelectIsReplacedToo() {
        let app = makeApp()
        for corrected in ["lore", "lores"] {
            let target = FakeTextTarget("привіт\nlzre", caret: 11)
            target.autocorrectOnSelect = corrected
            XCTAssertTrue(app.replaceWord(on: target, original: "lzre", converted: "дяку",
                                          boundaryToInsert: nil, restoreLangPrefix: "en"), corrected)
            XCTAssertEqual(target.text, "привіт\nдяку", corrected)
            XCTAssertEqual(target.selection, NSRange(location: 11, length: 0), corrected)
        }
    }

    // Bug: the boundary was already in the field ("ghbdsn |"). A failed AX edit
    // left the caret before the space, so the fallback's step back over the
    // space landed before "n" and the result was "привітn".
    func testFailedAXEditRestoresCaretAfterTypedBoundary() {
        let app = makeApp()
        let target = FakeTextTarget("ghbdsn ", caret: 7)
        target.lieOnReplace = true

        XCTAssertFalse(app.replaceWord(on: target, original: "ghbdsn", converted: "привіт",
                                       boundaryToInsert: nil, restoreLangPrefix: "en"))
        XCTAssertEqual(target.selection, NSRange(location: 7, length: 0))
    }

    func testCorrectLastWordOnTargetNoOpReturnsFalse() {
        let app = makeApp()
        let target = FakeTextTarget("hello", caret: 5)
        XCTAssertFalse(app.correctLastWord(on: target, convert: { $0 }, restoreLangPrefix: "en"))
        XCTAssertEqual(target.text, "hello")
        XCTAssertEqual(target.writeCount, 0)
    }

    // Bug: undoing a correction whose corrected form starts with punctuation
    // (e.g. uk "баг" → ",fu") left ",fuбаг" because the undo located the word
    // by letter-run and missed the leading comma.
    func testUndoRestoresPunctuationLeadingCorrection() {
        let app = makeApp()
        app.testDocumentText = ",fu"   // "баг" was force-corrected to ",fu"
        app.testRememberBlindUndo(original: "баг", corrected: ",fu", restoreLangPrefix: "uk")

        app.testUndoLastCorrectionSynchronously()

        XCTAssertEqual(app.testCapturedText(), "баг")   // not ",fuбаг" / ",fu"
    }

    // Bug: after Undo Last Correction the next word stopped auto-correcting.
    // Conversion logic must keep working after an undo.
    func testConversionStillWorksAfterUndo() throws {
        let app = makeApp()

        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "сім ")

        app.testUndoLastCorrectionSynchronously()
        XCTAssertEqual(app.testCapturedText(), "csv ")

        // The next mistyped word must still convert.
        try type("afqke", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertTrue(app.testCapturedText().contains("файлу"),
                      "expected conversion to resume, got: \(app.testCapturedText())")
    }

    // The source language is decided by the typed script (buffer), not the live
    // keyboard layout (which drifts). A correctly-typed Cyrillic word is kept.
    // A word the user adds to their dictionary is treated as valid in that
    // language, so the converter no longer "fixes" it.
    func testDictionaryWordSuppressesConversion() throws {
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let app = makeApp(dictionary: dict)

        // Control: without an entry, "ghbdsn" converts to "привіт".
        try type("ghbdsn", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "привіт ")

        // Add the Latin form to English → now valid in both → a tie → not changed.
        app.testDocumentText = ""
        dict.add("ghbdsn", to: [.english])
        try type("ghbdsn", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")   // left as typed
    }

    func testWordOnTheAlwaysConvertListIsConverted() throws {
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        dict.addAlwaysConvert("claude")
        let app = makeApp(dictionary: dict)
        app.testLatinLayoutOverride = false
        try type("Сдфгву", into: app)
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " ")))
        XCTAssertEqual(app.testCapturedText(), "Claude ")
    }

    func testCorrectlyTypedCyrillicWordIsKept() throws {
        let app = makeApp()
        try type("файлу", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")   // valid uk word → nothing replaced
    }

    func testDeleteClearsBufferWithoutConversion() throws {
        let app = makeApp()

        app.testWordBuffer = "word.x"
        let deleteEvent = try keyEvent(keyCode: CGKeyCode(kVK_Delete))
        let resultDelete = app.testHandleKeyEvent(type: .keyDown, event: deleteEvent)
        XCTAssertEqual(app.testWordBuffer, "word.")
        XCTAssertTrue(resultDelete?.takeUnretainedValue() === deleteEvent)

        app.testWordBuffer = "word"
        let forwardDeleteEvent = try keyEvent(keyCode: CGKeyCode(kVK_ForwardDelete))
        let resultForward = app.testHandleKeyEvent(type: .keyDown, event: forwardDeleteEvent)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
        XCTAssertTrue(resultForward?.takeUnretainedValue() === forwardDeleteEvent)
    }

    func testAtSymbolSkipsLayoutSwitching() throws {
        let app = makeApp()
        app.testWordBuffer = "hello"
        let event = try keyEvent(character: "@")

        let returned = app.testHandleKeyEvent(type: .keyDown, event: event)?.takeUnretainedValue()

        XCTAssertTrue(returned === event)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
        XCTAssertEqual(try firstCharacterCode(from: event), UniChar(64))
    }

    func testEmailAddressRemainsUnchangedAfterSpace() throws {
        let app = makeApp()

        try type("mr.nicholas.x@gmail.com", into: app)

        XCTAssertTrue(app.testWordBuffer.isEmpty)

        let spaceEvent = try keyEvent(character: " ")
        let returned = app.testHandleKeyEvent(type: .keyDown, event: spaceEvent)?.takeUnretainedValue()
        XCTAssertTrue(returned === spaceEvent)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    func testScriptChangeStartsNewWord() throws {
        let app = makeApp()

        try type("hello", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "щ"))
        XCTAssertEqual(app.testWordBuffer, "щ")

        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertTrue(app.testWordBuffer.isEmpty)

        try type("привіт", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "n"))
        XCTAssertEqual(app.testWordBuffer, "n")
    }

    func testBufferedEventsDuringSynthesis() throws {
        let app = makeApp()
        app.testSetSynthesizing(true)

        let event = try keyEvent(character: "a")
        let result = app.testHandleKeyEvent(type: .keyDown, event: event)

        XCTAssertNil(result)
        XCTAssertEqual(app.testQueuedEventsCount(), 1)

        app.testSetSynthesizing(false)
        XCTAssertEqual(app.testQueuedEventsCount(), 0)
    }

    func testSyntheticRestoredTextDoesNotEnterWordBuffer() throws {
        let app = makeApp()

        for character in "csv" {
            let event = try keyEvent(character: character)
            app.testMarkSynthetic(event)
            let returned = app.testHandleKeyEvent(type: .keyDown, event: event)?.takeUnretainedValue()

            XCTAssertTrue(returned === event)
        }

        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    func testHotkeyAppliesAmbiguityToMostRecentWord() {
        let app = makeApp()
        app.testDocumentText = "the best cat"
        app.testPushAmbiguity(original: "the", converted: "еру", targetLangPrefix: "uk", wordsAhead: 2)

        app.testApplyMostRecentAmbiguitySynchronously()

        XCTAssertEqual(app.testDocumentText, "еру best cat")
    }

    func testUndoHotkeyRestoresLastAmbiguousCorrection() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)
        app.testDocumentText = "the best cat"
        app.testPushAmbiguity(original: "the", converted: "еру", targetLangPrefix: "uk", wordsAhead: 2)
        app.testApplyMostRecentAmbiguitySynchronously()
        XCTAssertEqual(app.testDocumentText, "еру best cat")

        let event = try keyEvent(
            keyCode: prefs.undoCorrectionHotkey.keyCode,
            flags: CGEventFlags(rawValue: UInt64(prefs.undoCorrectionHotkey.modifiers.rawValue))
        )
        let result = app.testHandleKeyEvent(type: .keyDown, event: event)

        XCTAssertNil(result)
        XCTAssertEqual(app.testDocumentText, "the best cat")
    }

    func testShortcutTogglesConversion() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)
        let event = try keyEvent(
            keyCode: prefs.toggleHotkey.keyCode,
            flags: CGEventFlags(rawValue: UInt64(prefs.toggleHotkey.modifiers.rawValue))
        )

        XCTAssertTrue(app.testConversionOn)

        _ = app.testHandleKeyEvent(type: .keyDown, event: event)
        XCTAssertFalse(app.testConversionOn)

        _ = app.testHandleKeyEvent(type: .keyDown, event: event)
        XCTAssertTrue(app.testConversionOn)
    }

    // "lzre.?" typed on ABC is "дякую," on Ukrainian-PC: the key that ended
    // the word converts with it.
    func testPunctuationAfterAConvertedWordConvertsToo() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = true   // "." is the ю key only on the Latin layout
        try type("lzre.", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "?"))
        XCTAssertEqual(app.testCapturedText(), "дякую,")
    }

    func testPunctuationAfterAConvertedEnglishWordConvertsToo() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false  // typing Cyrillic: the Ukrainian layout is live
        try type("руддщ", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: ","))
        XCTAssertEqual(app.testCapturedText(), "hello?")
    }

    // A punctuation key typed after switching layouts by hand is meant as typed.
    func testPunctuationTypedAfterALayoutSwitchIsKept() throws {
        let app = makeApp()
        try type("ghbdsn", into: app)
        app.testLatinLayoutOverride = false   // the user switched to Ukrainian before the comma
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: ","))
        XCTAssertEqual(app.testCapturedText(), "привіт,")
    }

    // Chat apps send on Return: it must wait until the word before it is fixed.
    func testReturnWaitsForTheWordBeforeIt() throws {
        let app = makeApp()
        try type("ghbdsn", into: app)
        let enter = try keyEvent(character: "\r", keyCode: CGKeyCode(kVK_Return))
        let returned = app.testHandleKeyEvent(type: .keyDown, event: enter)
        XCTAssertNil(returned, "Return is held, then replayed after the edit")
        XCTAssertEqual(app.testCapturedText(), "привіт")
        // The hold is over: the next key isn't queued behind it.
        let next = try keyEvent(character: "f")
        XCTAssertTrue(app.testHandleKeyEvent(type: .keyDown, event: next)?.takeUnretainedValue() === next)
        XCTAssertEqual(app.testQueuedEventsCount(), 0)
    }

    func testReturnAfterAWordThatStaysGoesStraightThrough() throws {
        let app = makeApp()
        try type("hello", into: app)
        let enter = try keyEvent(character: "\r", keyCode: CGKeyCode(kVK_Return))
        XCTAssertTrue(app.testHandleKeyEvent(type: .keyDown, event: enter)?.takeUnretainedValue() === enter)
        XCTAssertEqual(app.testQueuedEventsCount(), 0)
    }

    // A word whose start we didn't see is checked in the field first; Return
    // isn't held forever when there is no field to check.
    func testReturnIsNotStuckAfterAWordWithUnknownStart() throws {
        let app = makeApp()
        _ = app.testHandleKeyEvent(type: .leftMouseDown, event: try mouseDownEvent())
        try type("ghbdsn", into: app)
        let enter = try keyEvent(character: "\r", keyCode: CGKeyCode(kVK_Return))
        _ = app.testHandleKeyEvent(type: .keyDown, event: enter)
        let next = try keyEvent(character: "f")
        XCTAssertTrue(app.testHandleKeyEvent(type: .keyDown, event: next)?.takeUnretainedValue() === next)
        XCTAssertEqual(app.testQueuedEventsCount(), 0)
    }

    // A shifted punctuation key that types a letter in the other layout stays punctuation.
    func testPunctuationIsNotConvertedIntoALetter() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = true
        try type("ghbdsn", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: ":"))
        XCTAssertEqual(app.testCapturedText(), "привіт:")
    }

    // Undo restores the punctuation key as typed, not as converted.
    func testUndoBringsBackTheTypedPunctuation() throws {
        let prefs = LayoutPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let app = makeApp(preferences: prefs)
        app.testLatinLayoutOverride = true
        try type("lzre.", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "?"))
        XCTAssertEqual(app.testCapturedText(), "дякую,")
        _ = app.testHandleKeyEvent(type: .keyDown, event: try undoEvent(prefs))
        XCTAssertEqual(app.testCapturedText(), "lzre.?")
    }

    // Keystroke edits know exactly how far the caret moved: a few characters
    // typed after a correction are fine, more put it out of reach.
    func testKeystrokeUndoStaysWithinReach() throws {
        for (typedAfter, expected) in [("12", "csv "), ("1234", "сім ")] {
            let prefs = LayoutPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
            let app = makeApp(preferences: prefs)
            try type("csv ", into: app)
            XCTAssertEqual(app.testCapturedText(), "сім ")
            try type(typedAfter, into: app)
            _ = app.testHandleKeyEvent(type: .keyDown, event: try undoEvent(prefs))
            XCTAssertEqual(app.testCapturedText(), expected, typedAfter)
        }
    }

    // Undoing a capitals fix ("OAuth") keeps the word as typed from then on.
    func testUndoingACapitalsFixLearnsTheWord() throws {
        let prefs = LayoutPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let app = makeApp(preferences: prefs, dictionary: dict)
        try type("THese ", into: app)
        XCTAssertEqual(app.testCapturedText(), "These ")
        _ = app.testHandleKeyEvent(type: .keyDown, event: try undoEvent(prefs))
        XCTAssertEqual(app.testCapturedText(), "THese ")
        app.testDocumentText = ""
        try type("THese ", into: app)
        XCTAssertEqual(app.testCapturedText(), "")   // left as typed this time
    }

    func testTwoInitialCapitalsAreFixedWithoutAConversion() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("ПЕрших", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "Перших ")
    }

    // Undoing an automatic correction keeps that word as typed from then on.
    func testUndoingAnAutomaticCorrectionLearnsTheWord() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs, dictionary: dict)

        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "сім ")
        let undo = try keyEvent(keyCode: prefs.undoCorrectionHotkey.keyCode,
                                flags: CGEventFlags(rawValue: UInt64(prefs.undoCorrectionHotkey.modifiers.rawValue)))
        _ = app.testHandleKeyEvent(type: .keyDown, event: undo)
        XCTAssertEqual(app.testCapturedText(), "csv ")
        XCTAssertTrue(dict.contains("csv", languagePrefix: "en"))

        app.testDocumentText = ""
        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")   // left as typed this time
    }

    // A learned word with Ukrainian-letter keys ("lzre.") isn't forced through either.
    func testLearnedWordBeatsTheLetterKeyRule() throws {
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        dict.add("lzre.", to: [.english])
        let app = makeApp(dictionary: dict)
        app.testLatinLayoutOverride = true
        try type("lzre.", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")
    }

    // Undoing a fix the user asked for (ambiguous word) teaches nothing.
    func testUndoingAManualFixLearnsNothing() throws {
        let dict = UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let app = makeApp(dictionary: dict)
        app.testDocumentText = "the "
        app.testPushAmbiguity(original: "the", converted: "еру", targetLangPrefix: "uk", wordsAhead: 0)
        app.testApplyMostRecentAmbiguitySynchronously()
        app.testUndoLastCorrectionSynchronously()
        XCTAssertFalse(dict.contains("the", languagePrefix: "en"))
    }

    // An address typed on the Ukrainian layout: "ьнлщдф" + the quote that
    // sits where "@" is becomes "mykola@", and the domain typed after the
    // layout switch is left alone (it used to become "пьфшдюсщь").
    func testEmailTypedOnTheUkrainianLayoutKeepsItsDomain() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("ьнлщдф", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "\""))
        XCTAssertEqual(app.testCapturedText(), "mykola@")

        app.testLatinLayoutOverride = true
        try type("gmail.com", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "mykola@")
    }

    // The whole address typed on the Ukrainian layout — local part, the quote
    // on the "@" key and the domain — becomes the address, not "ькютшсрщдфіюч\"gmail.com".
    func testWholeEmailTypedOnTheUkrainianLayoutIsConverted() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("ькютшсрщдфіюч\"пьфшдюсщь", into: app)
        let space = try keyEvent(character: " ")
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: space))
        XCTAssertEqual(app.testCapturedText(), "mr.nicholas.x@gmail.com ")
    }

    func testEmailTypedOnTheUkrainianLayoutBeforeReturn() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("мфінф\"глкютуе", into: app)
        let enter = try keyEvent(character: "\r", keyCode: CGKeyCode(kVK_Return))
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: enter), "held until the address is converted")
        XCTAssertEqual(app.testCapturedText(), "vasya@ukr.net")
        XCTAssertEqual(app.testQueuedEventsCount(), 0)
    }

    func testEmailReadingOfTextTypedOnTheUkrainianLayout() {
        let cases: [(String, String?)] = [
            ("ькютшсрщдфіюч\"пьфшдюсщь", "mr.nicholas.x@gmail.com"),
            ("ькютшсрщдфіюч\"пьфшдюсщью", "mr.nicholas.x@gmail.com."),   // the Latin "." key after it
            ("ькютшсрщдфіюч\"пьфшдюсщь.", "mr.nicholas.x@gmail.com."),   // the Ukrainian "." after it
            ("ькютшсрщдфіюч\"пьфшдюсщь,", "mr.nicholas.x@gmail.com,"),
            ("ш2024\"нфрщщюсщьюгф", "i2024@yahoo.com.ua"),
            // Ukrainian text with quotes is not an address.
            ("слово\"", nil),
            ("\"слово\"знаю", nil),
            ("слово\"знаючи", nil),                     // "pyf.xb" has no known domain
            ("привіт\"світ", nil),                      // no dot in the domain
            ("\"ькют\"пьфшдюсщь", nil),                // two quotes
            ("ькют\"пьфшдюсщь\"", "mr.n@gmail.com\""),  // a closing quote after it stays
            ("mr.nicholas@gmail.com", nil),             // typed on the Latin layout
        ]
        for (typed, expected) in cases {
            XCTAssertEqual(AppCoordinator.emailTypedOnUkrainianLayout(typed), expected, typed)
        }
    }

    // In a Ukrainian sentence the full stop after the address is typed as
    // such; the domain must not be converted on its own at it.
    func testEmailFollowedByUkrainianPunctuationIsConvertedWhole() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("ькютшсрщдфіюч\"пьфшдюсщь.", into: app)
        XCTAssertEqual(app.testCapturedText(), "", "nothing converted at the full stop")
        let space = try keyEvent(character: " ")
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: space))
        XCTAssertEqual(app.testCapturedText(), "mr.nicholas.x@gmail.com. ")
    }

    // A closing quote right after a Ukrainian word stays as typed.
    func testUkrainianQuoteAfterAWordIsNotAnAddress() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = false
        try type("\"привіт\"", into: app)
        let space = try keyEvent(character: " ")
        XCTAssertTrue(app.testHandleKeyEvent(type: .keyDown, event: space)?.takeUnretainedValue() === space)
        XCTAssertEqual(app.testCapturedText(), "")
    }

    func testShiftedKeyBeforeAMistypedWordBecomesItsCapital() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = true
        try type("<jylfhtyrj", into: app)
        let space = try keyEvent(character: " ")
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: space))
        XCTAssertEqual(app.testCapturedText(), "Бондаренко ")
    }

    func testOpeningQuoteBeforeAnEnglishWordStays() throws {
        let app = makeApp()
        app.testLatinLayoutOverride = true
        try type("\"hello", into: app)
        let space = try keyEvent(character: " ")
        XCTAssertTrue(app.testHandleKeyEvent(type: .keyDown, event: space)?.takeUnretainedValue() === space)
        XCTAssertEqual(app.testCapturedText(), "")
    }

    func testWordStartIsCheckedAtTheEndOfAFieldWithoutACaret() {
        // Warp reports its whole terminal as the field's text and no caret;
        // the line being typed is at its end.
        let warp = "Cloning into 'x'...\n~/repo git:(main) 0 • +0 -0 ghbdsn " as NSString
        let caret = AppCoordinator.caretForWholeWordCheck(text: warp, selection: nil)
        XCTAssertEqual(caret, warp.length)
        XCTAssertTrue(WordReplacementPlanner.isWholeWord("ghbdsn", beforeCaret: caret!, in: warp))
        // The tail of a longer word is still left alone.
        let tail = "~/repo $ cdghbdsn " as NSString
        XCTAssertFalse(WordReplacementPlanner.isWholeWord("ghbdsn", beforeCaret: tail.length, in: tail))
        // A reported caret is used as is; a selection means no check.
        XCTAssertEqual(AppCoordinator.caretForWholeWordCheck(text: warp, selection: NSRange(location: 3, length: 0)), 3)
        XCTAssertNil(AppCoordinator.caretForWholeWordCheck(text: warp, selection: NSRange(location: 3, length: 2)))
    }

    // An ambiguous word a few words back, in a field that ignores AX edits
    // (the Claude app): the arrow-key distance is read from the field.
    func testCaretStepsBackToAWordAreReadFromTheField() {
        let text = "еру і щось там далі 👍" as NSString
        let wordEnd = ("еру" as NSString).length
        XCTAssertEqual(AppCoordinator.caretSteps(from: wordEnd, to: text.length, in: text), 18)   // the emoji is one step
        XCTAssertEqual(AppCoordinator.caretSteps(from: wordEnd, to: wordEnd, in: text), 0)
        XCTAssertNil(AppCoordinator.caretSteps(from: wordEnd, to: 1, in: text))                     // caret before the word
        XCTAssertNil(AppCoordinator.caretSteps(from: 0, to: text.length, in: text, limit: 10))      // too far
        let twoLines = "the і\nеру і" as NSString
        XCTAssertNil(AppCoordinator.caretSteps(from: 3, to: twoLines.length, in: twoLines))         // across a line break
    }

    // The word is looked for right before the caret, with a little slack —
    // never further back, where an older copy of it may be.
    func testSavedWordIsLookedForOnlyNearWhereItWasTyped() {
        let text = "the і щось\nthe " as NSString
        let read: (Int) -> String? = { start in
            start >= 0 && start + 3 <= text.length ? text.substring(with: NSRange(location: start, length: 3)) : nil
        }
        XCTAssertEqual(AppCoordinator.wordStart(of: "the", near: 11, slack: 2, read: read), 11)
        XCTAssertEqual(AppCoordinator.wordStart(of: "the", near: 12, slack: 2, read: read), 11)   // off by one
        XCTAssertNil(AppCoordinator.wordStart(of: "the", near: 6, slack: 2, read: read))          // not the older one at 0
    }

    func testWebFieldsAreToldApartFromNativeOnes() {
        // Attribute names Chrome reported for a <textarea> on a page and for
        // the name field of its Save sheet: AX writes failing in the first
        // must not turn them off in the second.
        let webTextArea = ["AXRole", "AXValue", "AXSelectedTextRange", "AXEditableAncestor",
                           "AXHighestEditableAncestor", "AXDOMIdentifier", "AXDOMClassList"]
        let saveSheetField = ["AXRole", "AXValue", "AXSelectedText", "AXSelectedTextRange",
                              "AXPlaceholderValue", "AXIdentifier", "AXTitleUIElement"]
        XCTAssertTrue(AppCoordinator.isWebContent(attributeNames: webTextArea))
        XCTAssertFalse(AppCoordinator.isWebContent(attributeNames: saveSheetField))
    }

    func testConvertSelectionHotkeyFlipsTheSelection() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)
        app.testSelectedText = "Ghbdsn? zr"

        let hotkey = try keyEvent(keyCode: prefs.convertSelectionHotkey.keyCode,
                                  flags: CGEventFlags(rawValue: UInt64(prefs.convertSelectionHotkey.modifiers.rawValue)))
        XCTAssertNil(app.testHandleKeyEvent(type: .keyDown, event: hotkey))
        XCTAssertEqual(app.testSelectedText, "Привіт, як")
        _ = app.testHandleKeyEvent(type: .keyDown, event: hotkey)
        XCTAssertEqual(app.testSelectedText, "Ghbdsn? zr")
    }

    // Right-click → Services → "LayoutBuddy: Convert Layout" returns the
    // converted selection on the same pasteboard.
    func testConvertLayoutServiceReturnsTheConvertedText() {
        let app = makeApp()
        let pb = NSPasteboard(name: NSPasteboard.Name("LayoutBuddyTests-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("Ghbdsn/ Zr cghfdb&", forType: .string)
        app.convertLayoutService(pb, userData: nil, error: nil)
        XCTAssertEqual(pb.string(forType: .string), "Привіт. Як справи?")
    }

    func testPunctuationAfterAKeptWordStaysAsTyped() throws {
        let app = makeApp()
        try type("hello", into: app)
        let question = try keyEvent(character: "?")
        let returned = app.testHandleKeyEvent(type: .keyDown, event: question)?.takeUnretainedValue()
        XCTAssertTrue(returned === question)
        XCTAssertEqual(app.testCapturedText(), "")
    }

    func testUAWordFollowedByExclamationConvertsAndKeepsPunctuation() throws {
        let app = makeApp()

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "!"))

        XCTAssertEqual(app.testCapturedText(), "works!")
    }

    func testUndoRestoresAutomaticCorrectionBeforePunctuation() throws {
        let app = makeApp()

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "!"))
        XCTAssertEqual(app.testCapturedText(), "works!")

        app.testUndoLastCorrectionSynchronously()

        XCTAssertEqual(app.testCapturedText(), "цщклі!")
    }

    func testConvertAmbiguousHotkeyRestoresLastAutomaticCorrectionWhenNoAmbiguityExists() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "!"))
        XCTAssertEqual(app.testCapturedText(), "works!")

        let event = try keyEvent(
            keyCode: prefs.convertHotkey.keyCode,
            flags: CGEventFlags(rawValue: UInt64(prefs.convertHotkey.modifiers.rawValue))
        )
        let result = app.testHandleKeyEvent(type: .keyDown, event: event)

        XCTAssertNil(result)
        XCTAssertEqual(app.testCapturedText(), "цщклі!")
    }

    // Bug: with no ambiguous word, the hotkey reverted an older correction,
    // stepping back word by word — the caret ran across the text and changed
    // an unrelated word. Once another word is typed it must leave text alone.
    func testConvertAmbiguousHotkeyLeavesOlderCorrectionAlone() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "!"))
        XCTAssertEqual(app.testCapturedText(), "works!")
        try type("hello ", into: app)
        app.testDocumentText = "works! hello "

        let event = try keyEvent(keyCode: prefs.convertHotkey.keyCode,
                                 flags: CGEventFlags(rawValue: UInt64(prefs.convertHotkey.modifiers.rawValue)))
        _ = app.testHandleKeyEvent(type: .keyDown, event: event)
        XCTAssertEqual(app.testCapturedText(), "works! hello ")
    }

    // Punctuation after a correction isn't another word: the correction is
    // still the last word, so the hotkey can still flip it back.
    func testPunctuationDoesNotCountAsAWord() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)

        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "сім ")
        try type("- ", into: app)

        let event = try keyEvent(keyCode: prefs.convertHotkey.keyCode,
                                 flags: CGEventFlags(rawValue: UInt64(prefs.convertHotkey.modifiers.rawValue)))
        _ = app.testHandleKeyEvent(type: .keyDown, event: event)
        XCTAssertEqual(app.testCapturedText(), "csv ")
    }

    // An ambiguous word only reachable by keystrokes is dropped once more
    // than one word follows it, instead of being "fixed" blind.
    func testDistantKeystrokeOnlyAmbiguityIsDropped() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)
        app.testDocumentText = "the "
        app.testPushAmbiguity(original: "the", converted: "еру", targetLangPrefix: "uk", wordsAhead: 0)

        try type("one two ", into: app)
        app.testDocumentText = "the one two "

        let event = try keyEvent(keyCode: prefs.convertHotkey.keyCode,
                                 flags: CGEventFlags(rawValue: UInt64(prefs.convertHotkey.modifiers.rawValue)))
        _ = app.testHandleKeyEvent(type: .keyDown, event: event)
        XCTAssertEqual(app.testCapturedText(), "the one two ")
    }

    func testCursorNavigationClearsCurrentWordBuffer() throws {
        let app = makeApp()

        try type("цщклі", into: app)
        XCTAssertEqual(app.testWordBuffer, "цщклі")

        let leftArrow = try keyEvent(keyCode: CGKeyCode(kVK_LeftArrow))
        let result = app.testHandleKeyEvent(type: .keyDown, event: leftArrow)

        XCTAssertTrue(result?.takeUnretainedValue() === leftArrow)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    // Opening our menu from the menu bar (no window under the pointer there)
    // keeps what the menu's commands need.
    func testClickInTheMenuBarKeepsTheBuffer() throws {
        let app = makeApp()
        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .leftMouseDown, event: try mouseDownEvent(at: CGPoint(x: 300, y: 5)))
        XCTAssertEqual(app.testWordBuffer, "цщклі")
    }

    func testClickMidWordDropsBufferAndSkipsTheFragment() throws {
        let app = makeApp()

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .leftMouseDown, event: try mouseDownEvent())
        XCTAssertTrue(app.testWordBuffer.isEmpty)

        // The caret may now sit inside an existing word: what follows is a
        // fragment and must not be converted, even though it would be alone.
        try type("цщклі", into: app)
        let boundary = try keyEvent(character: "!")
        let returned = app.testHandleKeyEvent(type: .keyDown, event: boundary)?.takeUnretainedValue()
        XCTAssertTrue(returned === boundary)
        XCTAssertEqual(app.testCapturedText(), "")
    }

    func testConversionResumesAfterAnObservedBoundary() throws {
        let app = makeApp()

        _ = app.testHandleKeyEvent(type: .leftMouseDown, event: try mouseDownEvent())
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))

        try type("цщклі", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: "!"))
        XCTAssertEqual(app.testCapturedText(), "works!")
    }

    func testOptionDeleteDropsBuffer() throws {
        let app = makeApp()
        try type("ghbdsn", into: app)

        let optDelete = try keyEvent(keyCode: CGKeyCode(kVK_Delete), flags: .maskAlternate)
        let returned = app.testHandleKeyEvent(type: .keyDown, event: optDelete)?.takeUnretainedValue()

        XCTAssertTrue(returned === optDelete)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    func testBackspaceIntoOlderTextSkipsTheNextFragment() throws {
        let app = makeApp()

        // Empty buffer + backspace: we're now editing a word typed earlier.
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(keyCode: CGKeyCode(kVK_Delete)))
        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")
    }

    // MARK: - Key-event routing

    func testConversionDisabledLetsKeystrokesPassThroughUnbuffered() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = LayoutPreferences(defaults: defaults)
        let app = makeApp(preferences: prefs)

        let toggle = try keyEvent(
            keyCode: prefs.toggleHotkey.keyCode,
            flags: CGEventFlags(rawValue: UInt64(prefs.toggleHotkey.modifiers.rawValue)))
        _ = app.testHandleKeyEvent(type: .keyDown, event: toggle)
        XCTAssertFalse(app.testConversionOn)

        let letter = try keyEvent(character: "a")
        let returned = app.testHandleKeyEvent(type: .keyDown, event: letter)?.takeUnretainedValue()
        XCTAssertTrue(returned === letter)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    func testCommandShortcutPassesThroughAndDropsBuffer() throws {
        let app = makeApp()
        try type("csv", into: app)

        // ⌘V may have pasted text into the middle of what we buffered.
        let event = try keyEvent(character: "v", flags: .maskCommand)
        let returned = app.testHandleKeyEvent(type: .keyDown, event: event)?.takeUnretainedValue()
        XCTAssertTrue(returned === event)
        XCTAssertTrue(app.testWordBuffer.isEmpty)

        try type("csv", into: app)
        _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: " "))
        XCTAssertEqual(app.testCapturedText(), "")   // fragment after the paste is left alone
    }

    func testOptionComboPassesThroughAndDropsBuffer() throws {
        let app = makeApp()
        app.testWordBuffer = "hel"

        let event = try keyEvent(character: "s", flags: .maskAlternate)
        let returned = app.testHandleKeyEvent(type: .keyDown, event: event)?.takeUnretainedValue()

        XCTAssertTrue(returned === event)
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    func testValidEnglishWordIsNotConverted() throws {
        let app = makeApp()

        try type("hello", into: app)
        let space = try keyEvent(character: " ")
        let returned = app.testHandleKeyEvent(type: .keyDown, event: space)?.takeUnretainedValue()

        XCTAssertTrue(returned === space)            // boundary passes through, not swallowed
        XCTAssertEqual(app.testCapturedText(), "")   // nothing replaced
        XCTAssertTrue(app.testWordBuffer.isEmpty)
    }

    private func makeApp(preferences: LayoutPreferences = LayoutPreferences(),
                         dictionary: UserDictionary? = nil) -> AppCoordinator {
        // Isolate the dictionary per test so it never touches real user data.
        let dict = dictionary ?? UserDictionary(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let app = AppCoordinator(preferences: preferences, userDictionary: dict)
        app.testSetSimulationMode(true)
        return app
    }

    private func type(_ text: String, into app: AppCoordinator) throws {
        for character in text {
            _ = app.testHandleKeyEvent(type: .keyDown, event: try keyEvent(character: character))
        }
    }

    private func undoEvent(_ prefs: LayoutPreferences) throws -> CGEvent {
        try keyEvent(keyCode: prefs.undoCorrectionHotkey.keyCode,
                     flags: CGEventFlags(rawValue: UInt64(prefs.undoCorrectionHotkey.modifiers.rawValue)))
    }

    private func keyEvent(character: Character? = nil, keyCode: CGKeyCode = 0, flags: CGEventFlags = []) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        event.flags = flags
        if let scalar = character?.unicodeScalars.first {
            var value = UniChar(scalar.value)
            event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &value)
        }
        return event
    }

    /// A click inside a window (below the menu bar) unless told otherwise.
    private func mouseDownEvent(at point: CGPoint = CGPoint(x: 300, y: 300)) throws -> CGEvent {
        try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                              mouseCursorPosition: point, mouseButton: .left))
    }

    private func firstCharacterCode(from event: CGEvent) throws -> UniChar {
        var value: UniChar = 0
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 1, actualStringLength: &length, unicodeString: &value)
        XCTAssertEqual(length, 1)
        return value
    }
}

/// In-memory `TextTarget` standing in for a focused AX element, so the AX-write
/// orchestration (`replaceWord`/`correctLastWord`) can be exercised
/// deterministically without a live control.
final class FakeTextTarget: TextTarget {
    private var content: NSString
    private var caret: NSRange
    var failWrite = false
    var lieOnReplace = false   // mimic an AX shim that reports success but doesn't apply the edit
    var applyButReportFailure = false   // mimic Telegram: applies the edit, returns an error
    /// Mimic an app committing a pending autocorrection when the word is
    /// selected: the selected text becomes this and the caret collapses after it.
    var autocorrectOnSelect: String?
    private(set) var writeCount = 0
    private(set) var selectCount = 0

    init(_ text: String, caret: Int) {
        self.content = text as NSString
        self.caret = NSRange(location: caret, length: 0)
    }

    init(_ text: String, selection: NSRange) {
        self.content = text as NSString
        self.caret = selection
    }

    var axElement: AXUIElement? { nil }   // non-AX target → no precise undo recorded
    var text: String? { content as String }
    var selection: NSRange? { caret }

    func write(_ newText: String) -> Bool {
        guard !failWrite else { return false }
        content = newText as NSString
        writeCount += 1
        return true
    }

    func replace(_ range: NSRange, with text: String) -> Bool {
        guard !failWrite else { return false }
        if lieOnReplace { caret = range; return true }   // word selected, success reported, text unchanged
        if applyButReportFailure {
            let mutable = content.mutableCopy() as! NSMutableString
            mutable.replaceCharacters(in: range, with: text)
            content = mutable
            caret = NSRange(location: range.location + (text as NSString).length, length: 0)
            return false
        }
        let mutable = content.mutableCopy() as! NSMutableString
        mutable.replaceCharacters(in: range, with: text)
        content = mutable
        writeCount += 1
        return true
    }

    func select(_ range: NSRange) -> Bool {
        selectCount += 1
        if range.length > 0, let corrected = autocorrectOnSelect {
            autocorrectOnSelect = nil
            let mutable = content.mutableCopy() as! NSMutableString
            mutable.replaceCharacters(in: range, with: corrected)
            content = mutable
            caret = NSRange(location: range.location + (corrected as NSString).length, length: 0)
            return true
        }
        caret = range
        return true
    }
}

// MARK: - WordParser

final class WordParserTests: XCTestCase {
    private func scalar(_ string: String) -> UnicodeScalar { string.unicodeScalars.first! }

    func testSplitTrailingMappedStripsTrailingPunctuation() {
        let p = WordParser()
        XCTAssertEqual(p.splitTrailingMapped("привіт").core, "привіт")
        XCTAssertEqual(p.splitTrailingMapped("привіт").trailingCount, 0)

        let one = p.splitTrailingMapped("будь.")
        XCTAssertEqual(one.core, "будь")
        XCTAssertEqual(one.trailingCount, 1)

        let three = p.splitTrailingMapped("test.,;")
        XCTAssertEqual(three.core, "test")
        XCTAssertEqual(three.trailingCount, 3)

        XCTAssertEqual(p.splitTrailingMapped(".,;").core, "")
        XCTAssertEqual(p.splitTrailingMapped("a.b").core, "a.b")   // non-trailing dot is kept
    }

    func testContainsSuspiciousMappedExcludesApostrophe() {
        let p = WordParser()
        XCTAssertFalse(p.containsSuspiciousMapped("ghbdsn"))
        XCTAssertTrue(p.containsSuspiciousMapped("ghbdsn."))
        XCTAssertTrue(p.containsSuspiciousMapped("a,b"))
        XCTAssertTrue(p.containsSuspiciousMapped("[x]"))
        XCTAssertTrue(p.containsSuspiciousMapped("two words"))      // space counts
        XCTAssertFalse(p.containsSuspiciousMapped("it's"))          // apostrophe excluded
    }

    func testIsMappedLatinPunctuation() {
        let p = WordParser()
        for c in "[];',." { XCTAssertTrue(p.isMappedLatinPunctuation(scalar(String(c))), "\(c)") }
        XCTAssertFalse(p.isMappedLatinPunctuation(scalar("/")))
        XCTAssertFalse(p.isMappedLatinPunctuation(scalar("a")))
    }

    func testIsWordInternal() {
        let p = WordParser()
        XCTAssertTrue(p.isWordInternal(scalar("'")))
        XCTAssertTrue(p.isWordInternal(scalar("’")))
        XCTAssertTrue(p.isWordInternal(scalar("-")))
        XCTAssertFalse(p.isWordInternal(scalar("a")))
        XCTAssertFalse(p.isWordInternal(scalar(" ")))
    }

    func testIsBoundary() {
        let p = WordParser()
        XCTAssertTrue(p.isBoundary(scalar(" ")))
        XCTAssertTrue(p.isBoundary(scalar(".")))
        XCTAssertTrue(p.isBoundary(scalar("!")))
        XCTAssertFalse(p.isBoundary(scalar("-")))   // word-internal, not a boundary
        XCTAssertFalse(p.isBoundary(scalar("'")))   // word-internal
        XCTAssertFalse(p.isBoundary(scalar("a")))
    }

    func testLetterClassification() {
        let p = WordParser()
        XCTAssertTrue(p.isLatinLetter(scalar("a")))
        XCTAssertTrue(p.isLatinLetter(scalar("Z")))
        XCTAssertFalse(p.isLatinLetter(scalar("я")))
        XCTAssertFalse(p.isLatinLetter(scalar("1")))

        XCTAssertTrue(p.isCyrillicLetter(scalar("я")))
        XCTAssertTrue(p.isCyrillicLetter(scalar("ї")))
        XCTAssertTrue(p.isCyrillicLetter(scalar("ґ")))
        XCTAssertFalse(p.isCyrillicLetter(scalar("a")))
    }

    func testBufferAppendCompleteAndClear() {
        let p = WordParser()
        XCTAssertNil(p.completeWord())                       // empty buffer → nil
        for sc in "hi".unicodeScalars { p.append(character: sc) }
        XCTAssertEqual(p.buffer, "hi")
        XCTAssertEqual(p.completeWord(), "hi")               // returns and clears
        XCTAssertTrue(p.buffer.isEmpty)
        XCTAssertNil(p.completeWord())
    }

    func testRemoveLastIsSafeOnEmptyBuffer() {
        let p = WordParser()
        p.removeLast()                                       // must not crash
        XCTAssertTrue(p.buffer.isEmpty)
        for sc in "ab".unicodeScalars { p.append(character: sc) }
        p.removeLast()
        XCTAssertEqual(p.buffer, "a")
        p.clear()
        XCTAssertTrue(p.buffer.isEmpty)
    }
}

// MARK: - UserDictionary

final class UserDictionaryTests: XCTestCase {
    private func makeDict() throws -> UserDictionary {
        UserDictionary(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
    }

    func testAddContainsRemoveIsCaseInsensitive() throws {
        let d = try makeDict()
        d.add("Kyiv", to: [.english])
        XCTAssertTrue(d.contains("kyiv", languagePrefix: "en"))
        XCTAssertTrue(d.contains("KYIV", languagePrefix: "en"))
        XCTAssertFalse(d.contains("kyiv", languagePrefix: "uk"))
        d.remove("kyiv", from: .english)
        XCTAssertFalse(d.contains("kyiv", languagePrefix: "en"))
    }

    func testAlwaysConvertListIsCaseInsensitiveAndKept() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let d = UserDictionary(defaults: defaults)
        XCTAssertTrue(d.addAlwaysConvert(" Claude "))
        XCTAssertFalse(d.addAlwaysConvert("claude"))
        XCTAssertTrue(d.alwaysConverts("CLAUDE"))
        XCTAssertEqual(d.alwaysConvert, ["claude"])
        XCTAssertFalse(d.contains("claude", languagePrefix: "en"), "a separate list")
        XCTAssertTrue(UserDictionary(defaults: defaults).alwaysConverts("claude"), "saved")
        d.removeAlwaysConvert("Claude")
        XCTAssertFalse(UserDictionary(defaults: defaults).alwaysConverts("claude"))
    }

    func testAddToBothLanguages() throws {
        let d = try makeDict()
        d.add("баг", to: [.english, .ukrainian])
        XCTAssertTrue(d.contains("баг", languagePrefix: "en"))
        XCTAssertTrue(d.contains("баг", languagePrefix: "uk"))
    }

    func testTrimsWhitespaceAndIgnoresEmpty() throws {
        let d = try makeDict()
        d.add("  hello  ", to: [.english])
        XCTAssertTrue(d.contains("hello", languagePrefix: "en"))
        XCTAssertEqual(d.add("   ", to: [.english]), [])   // blank → no-op
    }

    func testPersistsAcrossInstances() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        UserDictionary(defaults: defaults).add("файл", to: [.ukrainian])
        let reloaded = UserDictionary(defaults: defaults)
        XCTAssertTrue(reloaded.contains("файл", languagePrefix: "uk"))
        XCTAssertEqual(reloaded.words(for: .ukrainian), ["файл"])
    }
}

// MARK: - Hotkey

final class HotkeyTests: XCTestCase {
    func testCodableRoundTrip() throws {
        let hk = Hotkey(keyCode: CGKeyCode(kVK_ANSI_Z),
                        modifiers: [.control, .option, .command],
                        display: "⌃⌥⌘Z")
        let data = try JSONEncoder().encode(hk)
        let decoded = try JSONDecoder().decode(Hotkey.self, from: data)

        XCTAssertEqual(decoded, hk)
        XCTAssertEqual(decoded.keyCode, CGKeyCode(kVK_ANSI_Z))
        XCTAssertEqual(decoded.modifiers, [.control, .option, .command])
        XCTAssertEqual(decoded.display, "⌃⌥⌘Z")
    }

    func testEquatable() {
        let a = Hotkey(keyCode: 1, modifiers: [.command], display: "x")
        let b = Hotkey(keyCode: 1, modifiers: [.command], display: "x")
        let c = Hotkey(keyCode: 2, modifiers: [.command], display: "x")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }
}

// MARK: - KeyboardLayoutManager (caching + selection, on a fake provider)

/// In-memory `InputSourceProviding` so the manager's cache/switching can be
/// tested without the live TIS APIs.
final class FakeInputSourceProvider: InputSourceProviding {
    var layouts: [KeyboardLayoutManager.InputSourceInfo]
    var current: String
    private(set) var fetchCount = 0
    private(set) var selectedIDs: [String] = []

    init(layouts: [KeyboardLayoutManager.InputSourceInfo], current: String = "") {
        self.layouts = layouts
        self.current = current
    }

    func selectableLayouts() -> [KeyboardLayoutManager.InputSourceInfo] {
        fetchCount += 1
        return layouts
    }
    func currentInputSourceID() -> String { current }
    func selectInputSource(id: String) {
        selectedIDs.append(id)
        current = id
    }
}

final class KeyboardLayoutManagerTests: XCTestCase {
    private func info(_ id: String, _ name: String, _ langs: [String]) -> KeyboardLayoutManager.InputSourceInfo {
        KeyboardLayoutManager.InputSourceInfo(id: id, name: name, languages: langs)
    }

    private func prefs() throws -> LayoutPreferences {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        return LayoutPreferences(defaults: defaults)
    }

    func testLayoutListIsCachedUntilInvalidated() throws {
        let provider = FakeInputSourceProvider(layouts: [info("US", "U.S.", ["en"])])
        let m = KeyboardLayoutManager(preferences: try prefs(), provider: provider)

        _ = m.listSelectableKeyboardLayouts()
        _ = m.listSelectableKeyboardLayouts()
        XCTAssertEqual(provider.fetchCount, 1)                       // second call served from cache

        provider.layouts = [info("US", "U.S.", ["en"]), info("UA", "Ukrainian", ["uk"])]
        XCTAssertEqual(m.listSelectableKeyboardLayouts().count, 1)   // still cached

        m.invalidateCaches()
        XCTAssertEqual(m.listSelectableKeyboardLayouts().count, 2)   // refetched after invalidation
        XCTAssertEqual(provider.fetchCount, 2)
    }

    func testInputSourceInfoAndIsLanguageShareOneFetch() throws {
        let provider = FakeInputSourceProvider(layouts: [info("US", "U.S.", ["en"]),
                                                         info("UA", "Ukrainian", ["uk"])])
        let m = KeyboardLayoutManager(preferences: try prefs(), provider: provider)

        XCTAssertEqual(m.inputSourceInfo(for: "UA")?.name, "Ukrainian")
        XCTAssertNil(m.inputSourceInfo(for: "missing"))
        XCTAssertTrue(m.isLanguage(id: "UA", hasPrefix: "uk"))
        XCTAssertFalse(m.isLanguage(id: "UA", hasPrefix: "en"))
        XCTAssertFalse(m.isLanguage(id: "missing", hasPrefix: "uk"))
        XCTAssertEqual(provider.fetchCount, 1)                       // all reads share one fetch
    }

    func testToggleLayoutAlternatesBetweenPrimaryAndSecondary() throws {
        let preferences = try prefs()
        preferences.primaryID = "US"
        preferences.secondaryID = "UA"
        let provider = FakeInputSourceProvider(
            layouts: [info("US", "U.S.", ["en"]), info("UA", "Ukrainian", ["uk"])],
            current: "US")
        let m = KeyboardLayoutManager(preferences: preferences, provider: provider)

        m.toggleLayout()
        XCTAssertEqual(provider.selectedIDs.last, "UA")             // primary → secondary
        m.toggleLayout()
        XCTAssertEqual(provider.selectedIDs.last, "US")             // secondary → primary
    }

    // MARK: selectPrimary / selectSecondary (pure)

    func testSelectPrimaryPrefersCurrentThenUSThenABC() {
        let us = info("com.apple.keylayout.US", "U.S.", ["en"])
        let abc = info("com.apple.keylayout.ABC", "ABC", ["en"])
        let ua = info("com.apple.keylayout.Ukrainian-PC", "Ukrainian-PC", ["uk"])

        XCTAssertEqual(KeyboardLayoutManager.selectPrimary(current: "anything", available: [us]), "anything")
        XCTAssertEqual(KeyboardLayoutManager.selectPrimary(current: "", available: [abc, us, ua]), us.id)
        XCTAssertEqual(KeyboardLayoutManager.selectPrimary(current: "", available: [abc, ua]), abc.id)
        XCTAssertEqual(KeyboardLayoutManager.selectPrimary(current: "", available: [ua]), ua.id)
        XCTAssertEqual(KeyboardLayoutManager.selectPrimary(current: "", available: []), "com.apple.keylayout.US")
    }

    func testSelectSecondaryPicksOppositeLanguage() {
        let us = info("US", "U.S.", ["en"])
        let ua = info("UA", "Ukrainian", ["uk"])
        let fr = info("FR", "French", ["fr"])

        XCTAssertEqual(KeyboardLayoutManager.selectSecondary(primary: "US", available: [us, ua]), "UA")
        XCTAssertEqual(KeyboardLayoutManager.selectSecondary(primary: "UA", available: [ua, us]), "US")
        // No opposite-language layout → fall back to any other available one.
        XCTAssertEqual(KeyboardLayoutManager.selectSecondary(primary: "US", available: [us, fr]), "FR")
        // Nothing else available → returns the primary itself.
        XCTAssertEqual(KeyboardLayoutManager.selectSecondary(primary: "US", available: [us]), "US")
    }
}

// MARK: - LayoutPreferences

final class LayoutPreferencesTests: XCTestCase {
    private func freshDefaults() throws -> (defaults: UserDefaults, name: String) {
        let name = UUID().uuidString
        return (try XCTUnwrap(UserDefaults(suiteName: name)), name)
    }

    func testDefaultHotkeysWhenNothingStored() throws {
        let (defaults, name) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = LayoutPreferences(defaults: defaults)

        XCTAssertEqual(prefs.toggleHotkey,
                       Hotkey(keyCode: CGKeyCode(kVK_ANSI_0), modifiers: [.control, .option, .command], display: "⌃⌥⌘0"))
        XCTAssertEqual(prefs.convertHotkey,
                       Hotkey(keyCode: CGKeyCode(kVK_Space), modifiers: [.control, .option, .command], display: "⌃⌥⌘Space"))
        XCTAssertEqual(prefs.forceCorrectHotkey,
                       Hotkey(keyCode: CGKeyCode(kVK_ANSI_F), modifiers: [.control, .option, .command], display: "⌃⌥⌘F"))
        XCTAssertEqual(prefs.undoCorrectionHotkey,
                       Hotkey(keyCode: CGKeyCode(kVK_ANSI_Z), modifiers: [.control, .option, .command], display: "⌃⌥⌘Z"))
        XCTAssertEqual(prefs.convertSelectionHotkey,
                       Hotkey(keyCode: CGKeyCode(kVK_ANSI_S), modifiers: [.control, .option, .command], display: "⌃⌥⌘S"))
        let all = [prefs.toggleHotkey, prefs.convertHotkey, prefs.forceCorrectHotkey,
                   prefs.undoCorrectionHotkey, prefs.convertSelectionHotkey]
        XCTAssertEqual(Set(all.map { "\($0.keyCode)-\($0.modifiers.rawValue)" }).count, all.count, "default hotkeys collide")
    }

    func testHotkeyPersistsAndRoundTrips() throws {
        let (defaults, name) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = LayoutPreferences(defaults: defaults)

        let custom = Hotkey(keyCode: CGKeyCode(kVK_ANSI_K), modifiers: [.command], display: "⌘K")
        prefs.toggleHotkey = custom

        XCTAssertEqual(prefs.toggleHotkey, custom)
        // A fresh instance over the same store reads back the persisted value.
        XCTAssertEqual(LayoutPreferences(defaults: defaults).toggleHotkey, custom)
    }

    func testLayoutIDsPersist() throws {
        let (defaults, name) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = LayoutPreferences(defaults: defaults)

        prefs.primaryID = "com.apple.keylayout.US"
        prefs.secondaryID = "com.apple.keylayout.Ukrainian-PC"

        XCTAssertEqual(prefs.primaryID, "com.apple.keylayout.US")
        XCTAssertEqual(prefs.secondaryID, "com.apple.keylayout.Ukrainian-PC")
        XCTAssertEqual(LayoutPreferences(defaults: defaults).primaryID, "com.apple.keylayout.US")
    }
}
