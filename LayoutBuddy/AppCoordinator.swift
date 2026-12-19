import Cocoa
import Carbon              // TIS* APIs + kVK_* keycodes
import ApplicationServices // Accessibility (AX) APIs
import SwiftUI
import os                  // os_log — diagnostics that survive Release builds


// MARK: - Helpers

private let lbLetters = CharacterSet.letters

private extension CGEvent {
    /// Returns the first unicode scalar from this keyboard event, if any.
    var firstUnicodeScalar: UnicodeScalar? {
        var length: Int = 0
        self.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        guard length > 0 else { return nil }
        var buffer = [UniChar](repeating: 0, count: length)
        self.keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &buffer)
        if let u = buffer.first { return UnicodeScalar(u) }
        return nil
    }
}

@inline(__always)
private func isWordBoundaryOrPunctuation(_ s: UnicodeScalar) -> Bool {
    // treat any non-letter as a boundary (space, ., !, ?, enter, etc.)
    return !lbLetters.contains(s)
}


final class AppCoordinator: NSObject {

    // MARK: - State

    private let preferences: LayoutPreferences
    private let layoutManager: KeyboardLayoutManager
    private let menuBar: MenuBarController
    private let permissions = PermissionsManager()
    private var conversionOn = true
    
    // Diagnostics: traces every decision via os_log, in any build, without a
    // rebuild. The log includes the words you type, so leave it off normally.
    //   defaults write ~/Library/Preferences/mmelnyk.LayoutBuddy.plist Diagnostics -bool YES   (… NO to stop)
    // (The plain domain form can hit a stale sandbox container from old builds.)
    //   log stream --predicate 'subsystem == "mmelnyk.LayoutBuddy"' --style compact
    private var enableDiagnostics: Bool { UserDefaults.standard.bool(forKey: "Diagnostics") }
    private let diagLogger = Logger(subsystem: "mmelnyk.LayoutBuddy", category: "diag")

    @inline(__always)
    private func dlog(_ msg: @autoclosure () -> String) {
        guard enableDiagnostics else { return }
        let line = msg()
        diagLogger.log("\(line, privacy: .public)")
    }


    // Global key listener
    private let eventTapController = EventTapController()
    private let syntheticEventUserData: Int64 = 0x4C42_5359_4E54 // "LBSYNT"
    private var isSynthesizing = false {
        didSet {
            if !isSynthesizing {
                isHoldingKeyForEdit = false
                pumpQueuedKeys()
            }
        }
    }
    /// Return is held back while the word before it is corrected
    /// (`holdKeyForEdit`); the hold ends with that edit.
    private var isHoldingKeyForEdit = false
    private var keyHoldGeneration = 0
    /// Tags held keys we post back, so they are buffered like typing but
    /// recognised as ours when they return through the tap.
    private let replayEventUserData: Int64 = 0x4C42_5250_4C59 // "LBRPLY"
    /// A held key has been posted back and hasn't come through the tap yet.
    private var replayInFlight = false
    private var replayGeneration = 0
    /// A key held back while we synthesize. Hardware keys are replayed by key
    /// code, so they come out in the layout we switched to (a "z" pressed
    /// mid-correction becomes "я" like the keys after it). Keys other apps
    /// synthesized carry their own text, read when they arrive.
    private struct QueuedKey {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
        let text: [UniChar]?
    }
    private var queuedEvents: [QueuedKey] = []
    private let queuedEventsLock = NSLock()
    // When running unit tests, avoid posting real keyboard events to the session.
    private let isRunningUnitTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    private struct PasteboardSnapshot {
        private let items: [[NSPasteboard.PasteboardType: Data]]

        init(from pasteboard: NSPasteboard) {
            self.items = pasteboard.pasteboardItems?.map { item in
                var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) {
                        dataByType[type] = data
                    }
                }
                return dataByType
            } ?? []
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            let restoredItems = items.map { dataByType -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in dataByType {
                    item.setData(data, forType: type)
                }
                return item
            }
            if !restoredItems.isEmpty {
                pasteboard.writeObjects(restoredItems)
            }
        }
    }

    // Simulation support for unit tests
    private static var _testSimulationMode = false
    private var testSimulationMode: Bool { AppCoordinator._testSimulationMode }

    // Captured document text during tests
    var testDocumentText: String = ""
    /// Tests: the selection "Convert selected text" works on.
    var testSelectedText: String = ""
    /// Tests: pretend the live layout is (or isn't) Latin, instead of
    /// depending on whichever layout the Mac happens to have selected.
    var testLatinLayoutOverride: Bool?

    // Word tracking
    private var wordParser = WordParser()
    private var inEmail = false
    /// What was typed since the last whitespace (or since we lost track), as
    /// it went into the text: an address typed on the Ukrainian layout is
    /// several "words" to the buffer, so it is checked as a whole when it ends.
    private var run = ""
    /// Something in `run` was edited, so it no longer matches the text.
    private var runEdited = false
    /// True when we didn't see where the current word started (see
    /// `loseTrackOfText`); cleared once we watch a boundary being typed.
    private var textBeforeWordUnknown = false

    // Wrong-layout detection (in-process; cheap enough for the event tap)
    private let decider: LayoutDecider

    // Ambiguity “fix later” stack
    private struct AmbiguousCandidate {
        let element: AXUIElement?          // nil when AX was unavailable
        let pid: pid_t                     // frontmost app pid when blind
        let range: CFRange?                // nil when blind
        let original: String
        let converted: String
        let before: String
        let after: String
        let when: CFAbsoluteTime
        let targetLangPrefix: String       // "en" or "uk"
        let keystrokeOnly: Bool            // true when saved blindly
        var wordsAhead: Int = 0            // words typed after this one
        var charsAfter: Int = 0            // chars between the word and the caret when saved
        var typedMark: Int? = nil          // `typedChars` when saved; nil: keystrokes can't reach it
        var caretMoved = false             // the caret may have moved other than by typing since
    }
    private var ambiguityStack: [AmbiguousCandidate] = []
    private let ambiguityMax = 5
    /// How many words back a pending fix (ambiguous word, undo) may still be
    /// applied. Accessibility edits find the word exactly, so a few words are
    /// fine. Keystroke edits only reach the word just typed: stepping back by
    /// words with ⌥← drifted (punctuation, line wraps) and sent the caret
    /// across the text, and Word's word selection takes the space after it.
    private let maxWordsBackAX = 5
    private let maxWordsBackKeystrokes = 0

    private func isReachable(wordsAhead: Int, keystrokeOnly: Bool) -> Bool {
        wordsAhead <= (keystrokeOnly ? maxWordsBackKeystrokes : maxWordsBackAX)
    }

    /// Characters the user has typed into the app (our own synthetic keys
    /// excluded). Keystroke edits compare it with a record's `typedMark` to
    /// know exactly how far the caret has moved past the word since — a space
    /// after a comma, a second Return or digits end no word but move it too.
    private var typedChars = 0
    /// Keystroke edits reach back over at most this many characters typed
    /// after a word was saved (beyond its own boundary).
    private let maxCharsSinceForKeystrokes = 3

    /// How many characters lie between a saved word and the caret, or nil when
    /// keystrokes can't reach it reliably.
    private func keystrokeStepsBack(wordsAhead: Int, charsAfter: Int, typedMark: Int?) -> Int? {
        guard isReachable(wordsAhead: wordsAhead, keystrokeOnly: true), let mark = typedMark else { return nil }
        let since = typedChars - mark
        guard since >= 0, since <= maxCharsSinceForKeystrokes else { return nil }
        return charsAfter + since
    }

    /// Counts a character the user typed and forgets keystroke-only fixes
    /// that it moved out of reach.
    private func noteTypedCharacters(_ delta: Int) {
        typedChars += delta
        ambiguityStack.removeAll {
            $0.keystrokeOnly && keystrokeStepsBack(wordsAhead: $0.wordsAhead, charsAfter: $0.charsAfter, typedMark: $0.typedMark) == nil
        }
        if let undo = lastCorrectionUndo, undo.keystrokeOnly,
           keystrokeStepsBack(wordsAhead: undo.wordsAhead, charsAfter: undo.charsAfter, typedMark: undo.typedMark) == nil {
            lastCorrectionUndo = nil
        }
    }
    private let contextRadius = 8

    // Synthetic-keystroke choreography relies on giving the target app time to
    // commit edits and switch layouts. These are the (empirically tuned) delays;
    // centralised here so they are documented and tunable in one place rather
    // than sprinkled as bare literals through the async flow.
    private enum Timing {
        /// Let the system commit the most recent real keystroke before we edit.
        static let commitDelay = 0.05
        /// Poll interval while waiting for a layout switch to take effect.
        static let layoutSettle = 0.05
        /// Wait for ⌘C to populate the pasteboard before reading it.
        static let clipboardPoll = 0.03
        static let clipboardSettle = 0.15       // quiet time after ⌘C's write
        static let clipboardMaxWait = 1.0       // give up waiting for ⌘C
        static let clipboardGuard = 0.6         // undo late re-writes for this long
        /// Delay before keystroke-navigation-based replacement.
        static let navReplace = 0.1
        /// Delay before the convert hotkey acts, so the boundary key lands first.
        static let convertHotkey = 0.1
        /// Re-check delay when saving a tie candidate after a boundary.
        static let captureTie = 0.05
        /// Second look at a field whose app updates its accessibility text late.
        static let fieldCatchUp = 0.15
        /// Gap after each synthetic key event, in microseconds.
        static let syntheticKeyGap: useconds_t = 5_000
    }

    private struct CorrectionUndo {
        let element: AXUIElement?
        let pid: pid_t
        var range: CFRange?
        var original: String
        var corrected: String
        let before: String
        let after: String
        let restoreLangPrefix: String
        let keystrokeOnly: Bool
        var wordsAhead: Int = 0
        /// Characters between the corrected word and the caret when it was
        /// saved (its boundary and trailing punctuation).
        var charsAfter: Int = 0
        /// `typedChars` when saved. Keystroke edits step back over
        /// `charsAfter` plus everything typed since; nil when that's unknown.
        var typedMark: Int? = nil
        /// Set for automatic corrections: undoing one means the word was meant
        /// as typed, so it goes into the user's dictionary for its language.
        var learnOnUndo: LearnedWord? = nil
    }
    private struct LearnedWord {
        let word: String
        let language: UserDictionary.Language
    }
    private var lastCorrectionUndo: CorrectionUndo?

    /// Fields whose AX text writes reported success but didn't change the
    /// text (Word, Chromium web pages). Some apply them later, on top of our
    /// keystroke fallback (Word ended up with "привіт  "), so for these we
    /// stop writing via AX and go straight to keystrokes. Kept per process
    /// and per kind of field: Chrome ignores writes to its web pages but not
    /// to its own Save sheet, which then went unconverted.
    private var axWritesIgnored: Set<AXWriteScope> = []

    struct AXWriteScope: Hashable {
        let pid: pid_t
        /// A field inside web content (a browser page, an Electron app).
        let isWebContent: Bool
    }

    private func axWriteScope(_ el: AXUIElement) -> AXWriteScope {
        var names: CFArray?
        AXUIElementCopyAttributeNames(el, &names)
        return AXWriteScope(pid: axPID(el), isWebContent: Self.isWebContent(attributeNames: names as? [String] ?? []))
    }

    /// Chromium and WebKit expose these on elements of a web page only.
    static func isWebContent(attributeNames: [String]) -> Bool {
        attributeNames.contains("AXEditableAncestor") || attributeNames.contains("AXDOMIdentifier")
    }

    private func axWritable(_ el: AXUIElement) -> Bool {
        axWritesIgnored.isEmpty || !axWritesIgnored.contains(axWriteScope(el))
    }

    // MARK: - App lifecycle

    let userDictionary: UserDictionary

    init(preferences: LayoutPreferences = LayoutPreferences(),
         userDictionary: UserDictionary = .shared) {
        self.preferences = preferences
        self.userDictionary = userDictionary
        self.decider = LayoutDecider(
            isUserWord: { [userDictionary] word, script in
                userDictionary.contains(word, languagePrefix: script.languagePrefix)
            },
            isAlwaysConverted: { [userDictionary] word in userDictionary.alwaysConverts(word) },
            fixesTwoInitialCapitals: {
                UserDefaults.standard.object(forKey: LayoutPreferences.fixTwoInitialCapitalsKey) as? Bool ?? true
            })
        self.layoutManager = KeyboardLayoutManager(preferences: preferences)
        self.menuBar = MenuBarController(layoutManager: layoutManager, preferences: preferences)
        super.init()

        eventTapController.delegate = self

        menuBar.onSetAsPrimary = { [weak self] id in
            guard let self else { return }
            self.preferences.primaryID = id
            if self.preferences.secondaryID == self.preferences.primaryID {
                self.preferences.secondaryID = self.preferences.autoDetectSecondaryID()
            }
            self.refreshKeyMap()
            self.playSwitchSound()
            self.menuBar.rebuildMenu()
            self.menuBar.updateStatusTitleAndColor()
        }

        menuBar.onSetAsSecondary = { [weak self] id in
            guard let self else { return }
            self.preferences.secondaryID = id
            self.refreshKeyMap()
            self.playSwitchSound()
            self.menuBar.rebuildMenu()
            self.menuBar.updateStatusTitleAndColor()
        }

        menuBar.onQuit = {
            NSApplication.shared.terminate(nil)
        }

        menuBar.onToggleConversion = { [weak self] in
            self?.toggleConversion()
        }

        menuBar.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        menuBar.onOpenPermissions = { [weak self] in
            self?.presentOnboarding()
        }

        menuBar.onForceCorrectLastWord = { [weak self] in
            self?.forceCorrectLastWord()
        }

        menuBar.onCorrectLastAmbiguousWord = { [weak self] in
            self?.correctLastAmbiguousWord()
        }

        menuBar.onUndoLastCorrection = { [weak self] in
            self?.undoLastCorrection()
        }

        menuBar.onConvertSelection = { [weak self] in
            self?.convertSelection()
        }

        menuBar.setConversion(on: conversionOn)
    }

    func start() {
        NSApp.setActivationPolicy(.accessory)
        menuBar.updateStatusTitleAndColor()
        if !eventTapController.start() {
            dlog("[EVENT TAP] failed to start; check Input Monitoring and Accessibility permissions")
        }
        // We start mid-session: the caret may already sit inside a word.
        textBeforeWordUnknown = true
        // Switching apps moves focus to a field whose text we haven't seen.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            self?.loseTrackOfText("app switch")
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.requestAccessibilityTree(of: app)
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication { requestAccessibilityTree(of: app) }
        refreshKeyMap()
        // Right-click → Services → "Add to LayoutBuddy: …" on selected text.
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // Walk the user through granting Accessibility + Input Monitoring on
        // first launch (or whenever a permission is missing).
        permissions.refresh()
        if !permissions.allGranted {
            presentOnboarding()
        }
    }

    func stop() {
        eventTapController.stop()
    }

    // MARK: - Services (right-click → Services → Add to LayoutBuddy: …)

    @objc func addWordToEnglish(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        addSelectedWord(from: pboard, to: [.english])
    }

    @objc func addWordToUkrainian(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        addSelectedWord(from: pboard, to: [.ukrainian])
    }

    @objc func addWordToBoth(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        addSelectedWord(from: pboard, to: [.english, .ukrainian])
    }

    /// Right-click → Services → "LayoutBuddy: Convert Layout": the app hands us
    /// the selection and puts back what we return — no keystrokes involved.
    @objc func convertLayoutService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        guard let text = pboard.string(forType: .string),
              let flip = KeyboardLayoutConverter.flipLayout(of: text) else { return }
        pboard.clearContents()
        pboard.setString(flip.text, forType: .string)
        dlog("[SELECTION] service: \(text) → \(flip.text)")
        switchLayoutAfterSelection(to: flip.to)
    }

    private func addSelectedWord(from pboard: NSPasteboard, to languages: Set<UserDictionary.Language>) {
        guard let text = pboard.string(forType: .string) else { return }
        // The selection may include surrounding whitespace; take its first word.
        let word = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first.map(String.init) ?? text
        let added = userDictionary.add(word, to: languages)
        if !added.isEmpty { playSwitchSound() }
    }

    /// Electron and Chromium apps (Slack, VS Code, Claude, Chrome) only build
    /// their accessibility tree when an assistive app asks for it. Without it
    /// every correction there falls back to deleting and retyping with
    /// synthetic keys; with it they get the same precise edit as TextEdit.
    /// `AXManualAccessibility` is the switch those apps expose for exactly
    /// this; apps that don't know the attribute just reject it.
    private func requestAccessibilityTree(of app: NSRunningApplication) {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        let result = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        dlog("[AX] AXManualAccessibility for \(app.bundleIdentifier ?? "?"): \(result == .success ? "on" : "unsupported (\(result.rawValue))")")
    }

    /// Reads the conversion table from the user's chosen layouts, so it
    /// follows the keys they actually type on (`ґ`, the apostrophe and the
    /// shifted punctuation differ between "Ukrainian" and "Ukrainian-PC").
    private func refreshKeyMap() {
        guard let latin = layoutID(forLanguagePrefix: "en"), let cyrillic = layoutID(forLanguagePrefix: "uk"),
              let map = KeyMapBuilder.keyMap(latinLayoutID: latin, cyrillicLayoutID: cyrillic) else {
            return dlog("[KEYMAP] keeping the built-in Ukrainian-PC table")
        }
        KeyboardLayoutConverter.current = map
        dlog("[KEYMAP] \(latin) ⇄ \(cyrillic): \(map.latinToCyrillic.count) keys, letter keys \(String(map.latinLetterKeys.sorted()))")
    }

    // MARK: - Onboarding / permissions

    private var onboardingWindow: NSWindow?

    private func presentOnboarding() {
        let show: () -> Void = { [self] in
            permissions.refresh()
            if let window = onboardingWindow {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                return
            }

            let view = OnboardingView(permissions: permissions) { [weak self] in
                self?.finishOnboarding()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "LayoutBuddy"
            window.styleMask = [.titled, .closable]
            window.center()
            window.isReleasedWhenClosed = false

            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.onboardingWindow = nil
            }

            onboardingWindow = window
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }

        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
    }

    private func finishOnboarding() {
        permissions.refresh()
        // Input Monitoring may now be granted — (re)try starting the event tap.
        _ = eventTapController.start()
        onboardingWindow?.close()
    }

    // MARK: - Settings

    private var settingsWindow: NSWindow?

    private func openSettingsWindow() {
        let show: () -> Void = { [self] in
            if let window = settingsWindow {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                return
            }

            eventTapController.stop()

            let controller = NSHostingController(rootView: SettingsView(dictionary: userDictionary))
            let window = NSWindow(contentViewController: controller)
            window.title = "Settings"
            window.center()
            window.setFrameAutosaveName("Settings")
            window.isReleasedWhenClosed = false

            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.settingsWindow = nil
                self?.eventTapController.start()
            }

            settingsWindow = window
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }

        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
    }

    // MARK: - Toggle

    @objc private func toggleLayout() {
        layoutManager.toggleLayout()
        playSwitchSound()
        menuBar.updateStatusTitleAndColor()
    }

    private func toggleConversion() {
        conversionOn.toggle()
        wordParser.clear()
        menuBar.setConversion(on: conversionOn)
        playSwitchSound()
    }

    // MARK: - Feedback

    private func playSwitchSound() {
        let shouldPlay = UserDefaults.standard.object(forKey: "PlaySoundAtLayoutConversion") as? Bool ?? true
        guard shouldPlay else { return }
        let work = { NSSound.beep() }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Holds Return back until the word before it is corrected. Chat apps
    /// send the message on Return, so an edit made after it came too late:
    /// "ghbdsn⏎" went out unconverted in Telegram. The key is replayed once
    /// the edit is done, and counted as typed then.
    private func holdKeyForEdit(_ event: CGEvent) {
        noteTypedCharacters(-1)
        // It is the oldest key not yet in the text: keys typed after it wait behind it.
        enqueueQueuedEvent(event, atFront: true)
        isSynthesizing = true
        isHoldingKeyForEdit = true
        keyHoldGeneration += 1
        let generation = keyHoldGeneration
        // Never keep the keyboard waiting on an edit that didn't finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard self.isHoldingKeyForEdit, generation == self.keyHoldGeneration else { return }
            self.dlog("[QUEUE] edit before a held key didn't finish; letting it go")
            self.releaseHeldKey()
        }
    }

    /// Ends a hold from `holdKeyForEdit`, replaying the held key.
    private func releaseHeldKey() {
        guard isHoldingKeyForEdit else { return }
        isSynthesizing = false
    }

    private var hasQueuedKeys: Bool {
        queuedEventsLock.lock(); defer { queuedEventsLock.unlock() }
        return !queuedEvents.isEmpty
    }

    private func enqueueQueuedEvent(_ event: CGEvent, atFront: Bool = false) {
        var text: [UniChar]? = nil
        let fromHardware = event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
        if !fromHardware {
            var length = 0
            event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
            var chars = [UniChar](repeating: 0, count: length)
            if length > 0 {
                event.keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &chars)
            }
            text = chars
        }
        let key = QueuedKey(keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                            flags: event.flags, text: text)
        dlog("[QUEUE] held keyCode=\(key.keyCode) text=\(text.map { String(utf16CodeUnits: $0, count: $0.count).debugDescription } ?? "by layout")")
        queuedEventsLock.lock()
        if atFront { queuedEvents.insert(key, at: 0) } else { queuedEvents.append(key) }
        queuedEventsLock.unlock()
    }

    /// Posts the oldest held key back through the HID tap — it then passes
    /// our own tap and is buffered like normal typing — unless we're still
    /// synthesizing or an earlier held key hasn't come back yet.
    private func pumpQueuedKeys() {
        // In tests, just drop queued events without posting to the system.
        if isRunningUnitTests || testSimulationMode {
            queuedEventsLock.lock(); queuedEvents.removeAll(); queuedEventsLock.unlock()
            return
        }
        guard !isSynthesizing, !replayInFlight else { return }
        queuedEventsLock.lock()
        let key = queuedEvents.isEmpty ? nil : queuedEvents.removeFirst()
        queuedEventsLock.unlock()
        guard let key else { return }

        dlog("[QUEUE] replaying keyCode=\(key.keyCode)")
        replayInFlight = true
        replayGeneration += 1
        let generation = replayGeneration
        // Never let a key that doesn't come back (tap paused, say) block the
        // keyboard: give up waiting for it after half a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard self.replayInFlight, generation == self.replayGeneration else { return }
            self.dlog("[QUEUE] replayed key didn't come back; continuing")
            self.replayInFlight = false
            self.pumpQueuedKeys()
        }
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: keyDown) else { continue }
            e.flags = key.flags
            if var text = key.text, !text.isEmpty {
                e.keyboardSetUnicodeString(stringLength: text.count, unicodeString: &text)
            }
            e.setIntegerValueField(.eventSourceUserData, value: replayEventUserData)
            e.post(tap: .cghidEventTap)
        }
    }

    private func isReplayedEvent(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == replayEventUserData
    }

    // MARK: - Key handling

    private func handleKeyEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        if isSyntheticEvent(event) {
            return Unmanaged.passUnretained(event)
        }

        // A click can put the caret anywhere, or in another field entirely —
        // except a click on our own menu, whose actions need the pending state.
        if isMouseDown(event.type) {
            if !isClickOnOwnWindow(event) { loseTrackOfText("click on \(clickedWindowOwner(event))") }
            return Unmanaged.passUnretained(event)
        }

        // Held keys go back out one at a time, oldest first, and newer keys
        // wait behind them, so nothing overtakes a key pressed earlier.
        let replayed = isReplayedEvent(event)
        if replayed {
            replayInFlight = false
            if isSynthesizing {
                enqueueQueuedEvent(event, atFront: true)
                return nil
            }
        } else if isSynthesizing || replayInFlight || hasQueuedKeys {
            enqueueQueuedEvent(event)
            return nil
        }
        defer { if replayed { pumpQueuedKeys() } }
        guard event.type == .keyDown else { return Unmanaged.passUnretained(event) }

        let nsFlags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let filtered: NSEvent.ModifierFlags = nsFlags.intersection([.command, .control, .option, .shift])
        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let hasCmd  = filtered.contains(.command)
        let hasCtrl = filtered.contains(.control)
        let hasAlt  = filtered.contains(.option)

        // Our hotkeys edit the text too; other shortcuts lose track below.
        if hasCmd || hasCtrl || hasAlt { runEdited = true }

        let toggleHK = preferences.toggleHotkey
        if keyCode == toggleHK.keyCode && filtered == toggleHK.modifiers {
            if isRunningUnitTests || testSimulationMode {
                toggleConversion()
            } else {
                DispatchQueue.main.async { self.toggleConversion() }
            }
            return nil
        }

        let convertHK = preferences.convertHotkey
        if keyCode == convertHK.keyCode && filtered == convertHK.modifiers {
            dlog("[HOTKEY] pressed — stack=\(ambiguityStack.count)")
            let work = { [self] in self.correctLastAmbiguousWord() }
            if isRunningUnitTests || testSimulationMode {
                work()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + Timing.convertHotkey, execute: work)
            }
            return nil
        }

        // Force-correct last word hotkey
        let forceHK = preferences.forceCorrectHotkey
        if keyCode == forceHK.keyCode && filtered == forceHK.modifiers {
            dlog("[HOTKEY] force-correct pressed")
            let work = { [self] in self.forceCorrectLastWord() }
            if isRunningUnitTests || testSimulationMode { work() }
            else { DispatchQueue.main.async(execute: work) }
            return nil
        }

        let selectionHK = preferences.convertSelectionHotkey
        if keyCode == selectionHK.keyCode && filtered == selectionHK.modifiers {
            dlog("[HOTKEY] convert selection pressed")
            let work = { [self] in self.convertSelection() }
            if isRunningUnitTests || testSimulationMode { work() }
            else { DispatchQueue.main.async(execute: work) }
            return nil
        }

        let undoHK = preferences.undoCorrectionHotkey
        if keyCode == undoHK.keyCode && filtered == undoHK.modifiers {
            dlog("[HOTKEY] undo pressed — undo stored=\(lastCorrectionUndo != nil)")
            let work = { [self] in self.undoLastCorrection() }
            if isRunningUnitTests || testSimulationMode { work() }
            else { DispatchQueue.main.async(execute: work) }
            return nil
        }

        if isCaretNavigationKey(keyCode) {
            loseTrackOfText("caret key")
            return Unmanaged.passUnretained(event)
        }

        // Any ⌘/⌃/⌥ combo can change the text in ways we never see — paste,
        // undo, ⌥⌫ delete-word, ⌥-accented letters — so stop trusting the buffer.
        if hasCmd || hasCtrl || hasAlt {
            loseTrackOfText("shortcut keyCode=\(keyCode) mods=\(describe(filtered))")
            return Unmanaged.passUnretained(event)
        }

        if !conversionOn { return Unmanaged.passUnretained(event) }

        if keyCode == CGKeyCode(kVK_ForwardDelete) {
            loseTrackOfText("forward delete")
            return Unmanaged.passUnretained(event)
        }

        // Backspace edits the current word buffer without triggering processing
        if keyCode == CGKeyCode(kVK_Delete) {
            if wordParser.buffer.isEmpty {
                // Deleting into text we didn't watch being typed: the next
                // letters may extend a word whose start we never saw.
                loseTrackOfText("backspace into older text")
            } else {
                wordParser.removeLast()
                noteTypedCharacters(-1)
                if !run.isEmpty { run.removeLast() }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let scalar = event.firstUnicodeScalar else {
            return Unmanaged.passUnretained(event)
        }

        dlog("[KEY] decoded scalar=\(scalar) buffer=\(wordParser.buffer)")
        let currentIsLatin = testLatinLayoutOverride ?? isLayoutLatin(layoutManager.currentInputSourceID())
        let isWordLetter = wordParser.isLatinLetter(scalar) || wordParser.isCyrillicLetter(scalar)
            || (currentIsLatin && wordParser.isMappedLatinPunctuation(scalar))
        // Count what lands in the text. A letter is counted once the word it
        // may end (script change) has been dealt with, as it comes after it.
        if !isWordLetter, Self.insertsText(scalar) { noteTypedCharacters(1) }

        let isWhitespace = CharacterSet.whitespacesAndNewlines.contains(scalar)
        if inEmail {
            if isWhitespace {
                inEmail = false
                textBeforeWordUnknown = false
                bumpWordsAhead()
                startRun()
            } else if Self.insertsText(scalar) {
                run.unicodeScalars.append(scalar)
            }
            return Unmanaged.passUnretained(event)
        }

        if scalar == UnicodeScalar(64) { // '@' — the address counts as one word, when it ends
            wordParser.clear()
            inEmail = true
            run.unicodeScalars.append(scalar)
            return Unmanaged.passUnretained(event)
        }

        if isWordLetter {
            dlog("[KEY] letters case buffer=\(wordParser.buffer) scalar=\(scalar)")
            if let first = wordParser.buffer.unicodeScalars.first {
                let firstIsLatin = wordParser.isLatinLetter(first) || wordParser.isMappedLatinPunctuation(first)
                let newIsLatin = wordParser.isLatinLetter(scalar) || (currentIsLatin && wordParser.isMappedLatinPunctuation(scalar))
                dlog("[KEY] script decision firstLatin=\(firstIsLatin) newLatin=\(newIsLatin) buffer=\(wordParser.buffer)")
                if firstIsLatin != newIsLatin {
                    dlog("[KEY] script mismatch before process buffer=\(wordParser.buffer) scalar=\(scalar)")
                    _ = processBufferedWordIfNeeded()
                    dlog("[KEY] script mismatch after process buffer=\(wordParser.buffer)")
                    bumpWordsAhead()
                }
            }
            dlog("[KEY] after script block buffer=\(wordParser.buffer)")
            noteTypedCharacters(1)
            wordParser.append(character: scalar)
            run.unicodeScalars.append(scalar)
            return Unmanaged.passUnretained(event)
        }

        if isWordBoundaryOrPunctuation(scalar) {
            let isReturn = keyCode == CGKeyCode(kVK_Return) || keyCode == CGKeyCode(kVK_ANSI_KeypadEnter)
            let isTab    = keyCode == CGKeyCode(kVK_Tab)
            let isEsc    = keyCode == CGKeyCode(kVK_Escape)
            let specialBoundary = isReturn || isTab || isEsc

            // Keep the boundary's character as read now. Reading it later from
            // a copy of the hardware event (after the layout switch) gave the
            // previous letter instead ("привітnяк" in Chromium).
            let boundary: UnicodeScalar? = specialBoundary ? nil : scalar
            dlog("[KEY] boundary before process buffer=\(wordParser.buffer) scalar=\(scalar)")
            let endsWord = !wordParser.buffer.isEmpty
            let replaced: Bool
            if isWhitespace, !runEdited, let email = Self.emailTypedOnUkrainianLayout(run) {
                replaced = convertTypedEmail(run, to: email, keepFollowingBoundary: specialBoundary,
                                             boundary: boundary, holding: isReturn ? event : nil)
            } else if !isWhitespace, !runEdited, Self.emailTypedOnUkrainianLayout(run) != nil {
                // Punctuation right after such an address ("…пьфшдюсщь."): the
                // domain is no word of its own; the address goes as a whole.
                wordParser.clear()
                replaced = false
            } else {
                replaced = processBufferedWordIfNeeded(keepFollowingBoundary: specialBoundary, boundary: boundary,
                                                       holding: isReturn ? event : nil)
            }
            if isWhitespace { startRun() }
            else if Self.insertsText(scalar) { run.unicodeScalars.append(scalar) }
            dlog("[KEY] boundary after process buffer=\(wordParser.buffer)")
            // We watched this boundary land, so the next word's start is known.
            textBeforeWordUnknown = false
            // Count words, not boundary characters: "word, " is one word.
            if endsWord { bumpWordsAhead() }

            if specialBoundary {
                // A held Return comes back once the word before it is corrected.
                return isReturn && replaced ? nil : Unmanaged.passUnretained(event)
            }

            if !replaced {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }

        let endsWord = !wordParser.buffer.isEmpty
        wordParser.clear()
        textBeforeWordUnknown = false
        if endsWord { bumpWordsAhead() }
        return Unmanaged.passUnretained(event)
    }

    /// Whether a key's character goes into the text: printable characters,
    /// Return and Tab — not Escape or the function-key range.
    private static func insertsText(_ scalar: UnicodeScalar) -> Bool {
        if scalar == "\r" || scalar == "\n" || scalar == "\t" { return true }
        return scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// "⌃⌥⇧⌘"-style text for diagnostics.
    private func describe(_ mods: NSEvent.ModifierFlags) -> String {
        [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { mods.contains($0.0) }.map(\.1).joined()
    }

    private func isMouseDown(_ type: CGEventType) -> Bool {
        type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
    }

    /// True for clicks on LayoutBuddy's own status item, menu or windows.
    private func isClickOnOwnWindow(_ event: CGEvent) -> Bool {
        // Our menu-bar icon: the window under it may be the system's.
        if menuBar.statusItemContains(quartzPoint: event.location) { return true }
        let number = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
        // The menu bar itself reports no window. A click there only opens a
        // menu; choosing an item in another app's menu is a click on that
        // menu's window, which still loses track.
        if number <= 0, Self.isInMenuBar(event.location) { return true }
        guard number > 0,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]],
              let pid = info.first?[kCGWindowOwnerPID as String] as? pid_t else { return false }
        return pid == ProcessInfo.processInfo.processIdentifier
    }

    /// Whether a global point (Quartz coordinates, top-left origin) is in the
    /// menu bar strip at the top of a screen.
    private static func isInMenuBar(_ point: CGPoint) -> Bool {
        guard let primaryHeight = NSScreen.screens.first?.frame.maxY else { return false }
        let barHeight = max(NSStatusBar.system.thickness, 24)
        return NSScreen.screens.contains { screen in
            let top = primaryHeight - screen.frame.maxY
            return point.x >= screen.frame.minX && point.x < screen.frame.maxX
                && point.y >= top && point.y < top + barHeight + 8
        }
    }

    /// For the diagnostics log: which app owns the window that was clicked.
    private func clickedWindowOwner(_ event: CGEvent) -> String {
        guard enableDiagnostics else { return "?" }
        let number = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
        guard number > 0,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]],
              let owner = info.first?[kCGWindowOwnerName as String] as? String else { return "window \(number)" }
        return owner
    }

    private func isCaretNavigationKey(_ keyCode: CGKeyCode) -> Bool {
        switch Int(keyCode) {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
            return true
        default:
            return false
        }
    }

    /// Called whenever the text around the caret may have changed without us
    /// seeing it (click, caret keys, shortcuts, app switch…). Drops the buffer
    /// and anything that relies on blind keystroke navigation, and holds off
    /// converting until we've watched a boundary being typed — so a fragment of
    /// an existing word is never "corrected". This replaces asking the focused
    /// app over Accessibility on every keystroke, which stalled the event tap.
    private func loseTrackOfText(_ reason: String) {
        dlog("[TRACK] lost (\(reason)); dropped buffer=\(wordParser.buffer)")
        wordParser.clear()
        inEmail = false
        startRun()
        textBeforeWordUnknown = true
        ambiguityStack.removeAll { $0.keystrokeOnly }
        for i in ambiguityStack.indices { ambiguityStack[i].caretMoved = true }
        if lastCorrectionUndo?.keystrokeOnly == true {
            lastCorrectionUndo = nil
        }
    }

    // After each word boundary, everything on the stack moves one word “further back”.
    // Done synchronously (the tap runs on the main thread): deferring it raced
    // with corrections that record their undo asynchronously, so the boundary
    // ending the corrected word could be counted as a word typed after it —
    // and undo then reverted an older occurrence of the same word.
    private func bumpWordsAhead() {
        let bump = {
            for i in self.ambiguityStack.indices {
                self.ambiguityStack[i].wordsAhead += 1
            }
            if self.lastCorrectionUndo != nil {
                self.lastCorrectionUndo?.wordsAhead += 1
            }
            // Forget fixes that are now too far back to reach safely.
            self.ambiguityStack.removeAll { !self.isReachable(wordsAhead: $0.wordsAhead, keystrokeOnly: $0.keystrokeOnly) }
            if let undo = self.lastCorrectionUndo,
               !self.isReachable(wordsAhead: undo.wordsAhead, keystrokeOnly: undo.keystrokeOnly) {
                self.lastCorrectionUndo = nil
            }
        }
        if Thread.isMainThread { bump() } else { DispatchQueue.main.async(execute: bump) }
    }

    // MARK: - Process a completed word

    // MARK: - E-mail addresses typed on the Ukrainian layout

    private func startRun() {
        run = ""
        runEdited = false
    }

    /// Top-level domains an address typed on the wrong layout may end with:
    /// a Ukrainian word glued to a quote must not pass for an address.
    private static let emailTopLevelDomains: Set<String> = [
        "com", "net", "org", "edu", "gov", "mil", "int", "info", "biz", "name", "pro",
        "io", "co", "me", "ai", "app", "dev", "tech", "online", "site", "xyz", "email", "cloud",
        "ua", "uk", "us", "ca", "au", "nz", "eu", "de", "fr", "it", "es", "pt", "nl", "be",
        "ch", "at", "pl", "cz", "sk", "hu", "ro", "bg", "md", "lt", "lv", "ee", "fi", "se",
        "no", "dk", "ie", "gr", "tr", "il", "ge", "am", "az", "kz", "jp", "cn", "kr", "in",
        "br", "mx", "ar", "tv", "cc", "ly", "gg", "to", "fm",
    ]

    /// The address in `typed` when it was typed on the Ukrainian layout —
    /// "ькютшсрщдфіюч\"пьфшдюсщь", the quote being the key that types "@" —
    /// read on the Latin one: "mr.nicholas.x@gmail.com". After it, the
    /// Latin "." key ("ю") is converted, punctuation typed as such (the
    /// Ukrainian "." or ",") is kept. Nil when that reading isn't an address.
    static func emailTypedOnUkrainianLayout(_ typed: String) -> String? {
        var body = Substring(typed), tail = ""
        while let last = body.last, !(last.isLetter || last.isNumber) {
            tail.insert(last, at: tail.startIndex)
            body = body.dropLast()
        }
        guard body.filter({ $0 == "\"" }).count == 1,
              body.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) else { return nil }
        let latin = KeyboardLayoutConverter.convert(String(body), from: .cyrillic, to: .latin) + tail
        var address = Substring(latin)
        while let last = address.last, !(last.isASCII && (last.isLetter || last.isNumber)) { address = address.dropLast() }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let local = parts[0], labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        let localChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._%+-")
        let labelChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard let first = local.first, first.isASCII, first.isLetter || first.isNumber,
              local.unicodeScalars.allSatisfy(localChars.contains),
              labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                                  && $0.unicodeScalars.allSatisfy(labelChars.contains) }),
              let tld = labels.last, emailTopLevelDomains.contains(tld.lowercased()) else { return nil }
        return latin
    }

    /// Replaces an address typed on the Ukrainian layout (`run`) with its
    /// Latin reading, as one edit, and switches to the Latin layout.
    private func convertTypedEmail(_ typed: String, to email: String, keepFollowingBoundary: Bool,
                                   boundary: UnicodeScalar?, holding key: CGEvent?) -> Bool {
        dlog("[EMAIL] typed on the Ukrainian layout: \(typed) → \(email)")
        wordParser.clear()
        // Its pieces were judged as words on the way: forget them.
        ambiguityStack.removeAll { typed.contains($0.original) }
        var keepFollowing = keepFollowingBoundary, newBoundary = boundary
        if let key {
            holdKeyForEdit(key)
            keepFollowing = false
            newBoundary = nil
        }
        replaceLastWord(original: typed, with: email, restoreLangPrefix: "uk", targetLangPrefix: "en",
                        keepFollowingBoundary: keepFollowing, boundary: newBoundary,
                        deleteCountOverride: typed.count, typedMark: typedChars)
        playSwitchSound(); menuBar.updateStatusTitleAndColor()
        return true
    }

    /// - Parameter key: Return, to hold back while the word is corrected
    ///   (`holdKeyForEdit`). The result is then true when it was held.
    private func processBufferedWordIfNeeded(keepFollowingBoundary: Bool = false, boundary: UnicodeScalar? = nil,
                                             holding key: CGEvent? = nil) -> Bool {
        guard !wordParser.buffer.isEmpty else { return false }
        dlog("[PROC] entry buffer=\(wordParser.buffer)")
        defer { wordParser.clear() }

        // Decide the source language from what was actually TYPED (the buffer's
        // script), NOT the live keyboard layout. The layout can drift between
        // typing the word and hitting the boundary — and especially right after
        // an undo — so `currentInputSourceID()` may report ABC/English while the
        // buffer holds Cyrillic (or vice-versa), which misclassifies the word
        // and silently skips conversion. The buffer is ground truth.
        let firstLetter = wordParser.buffer.unicodeScalars.first {
            wordParser.isLatinLetter($0) || wordParser.isCyrillicLetter($0)
        }
        let source: KeyboardLayoutConverter.Script =
            (firstLetter.map { wordParser.isCyrillicLetter($0) } ?? false) ? .cyrillic : .latin

        // The buffer may be the tail of a longer word we didn't see typed
        // (after a click, shortcut…). Let the boundary through and check the
        // field once, off the event tap, before deciding anything.
        // A punctuation key is converted with the word only if it was typed
        // in the word's layout (not after switching layouts by hand).
        let layoutIsLatin = testLatinLayoutOverride ?? isLayoutLatin(layoutManager.currentInputSourceID())
        let boundaryInSourceLayout = layoutIsLatin == (source == .latin)
        if textBeforeWordUnknown {
            textBeforeWordUnknown = false
            if let key { holdKeyForEdit(key) }
            processIfWholeWordLater(wordParser.buffer, typedIn: source, boundary: boundary,
                                    boundaryInSourceLayout: boundaryInSourceLayout,
                                    keyHeld: key != nil, typedMark: typedChars)
            return key != nil
        }

        var (core, trailing, decision) = decider.decide(token: wordParser.buffer, typedIn: source)
        // A shifted key typed right after a space, before the word ("<jylfhtyrj"),
        // may be the word's capital letter ("Бондаренко").
        if layoutIsLatin, !runEdited, run.count == wordParser.buffer.count + 1, run.hasSuffix(wordParser.buffer),
           let first = run.first,
           let withCapital = decider.decide(token: wordParser.buffer, afterShiftedKey: first, typedIn: source) {
            (core, trailing, decision) = withCapital
        }
        if let key, decision.replacesWord {
            // The word is edited with nothing after it yet; Return follows.
            holdKeyForEdit(key)
            return act(on: decision, core: core, trailing: trailing, source: source,
                       keepFollowingBoundary: false, boundary: nil,
                       boundaryInSourceLayout: boundaryInSourceLayout, typedMark: typedChars)
        }
        return act(on: decision, core: core, trailing: trailing, source: source,
                   keepFollowingBoundary: keepFollowingBoundary, boundary: boundary,
                   boundaryInSourceLayout: boundaryInSourceLayout, typedMark: typedChars)
    }

    /// Carries out a decision for a just-finished word. Returns true when the
    /// word is being replaced (so the caller swallows a normal boundary).
    /// - Parameter typedMark: `typedChars` with the boundary counted.
    private func act(on decision: LayoutDecider.Decision,
                     core: String,
                     trailing: String,
                     source: KeyboardLayoutConverter.Script,
                     keepFollowingBoundary: Bool,
                     boundary: UnicodeScalar?,
                     boundaryInSourceLayout: Bool,
                     typedMark: Int) -> Bool {
        let curLangPrefix = source.languagePrefix
        let otherLangPrefix = oppositeLanguagePrefix(curLangPrefix)
        let typedBoundary = boundary != nil || keepFollowingBoundary
        dlog("[PROC] decision core=\(core) source=\(curLangPrefix) → \(decision)")

        switch decision {
        case .keep:
            return false
        case .fixCase(let fixed):
            // Same layout, so no layout switch and the boundary stays as typed.
            // Undoing it means the capitals were meant ("OAuth"): remember that.
            replaceLastWord(original: core, with: fixed, restoreLangPrefix: curLangPrefix, targetLangPrefix: curLangPrefix,
                            keepFollowingBoundary: keepFollowingBoundary,
                            boundary: keepFollowingBoundary ? nil : boundary,
                            deleteCountOverride: core.count, trailing: trailing, typedMark: typedMark,
                            learnOnUndo: UserDictionary.Language(rawValue: curLangPrefix).map { LearnedWord(word: core, language: $0) })
            playSwitchSound()
            return true
        case .ambiguous(let converted):
            // The boundary (and any trailing punctuation) follows the word.
            captureAmbiguityLater(original: core, converted: converted, targetLangPrefix: otherLangPrefix,
                                  charsAfter: trailing.count + (typedBoundary ? 1 : 0), typedMark: typedMark)
            return false
        case .convert(let converted):
            // The punctuation key that ended the word was typed in the wrong
            // layout too: "lzre.?" is "дякую," — Shift+/ is a comma there.
            var original = core, replacement = converted, trailingTyped = trailing
            var keepBoundary = keepFollowingBoundary
            var newBoundary = boundary
            var undoText: (original: String, corrected: String)? = nil
            if let typed = boundary, boundaryInSourceLayout {
                let mapped = convertedBoundary(typed, from: source)
                if mapped != typed {
                    let typedText = core + trailing + String(Character(typed))
                    let mappedText = converted + trailing + String(Character(mapped))
                    if keepFollowingBoundary {
                        // It's already in the field: make it part of the edit.
                        original = typedText
                        replacement = mappedText
                        trailingTyped = ""
                        keepBoundary = false
                    } else {
                        newBoundary = mapped
                        // Undo brings the typed key back too ("lzre?", not "lzre,").
                        undoText = (typedText, mappedText)
                    }
                }
                // An address typed on the Ukrainian layout: its "@" came out as
                // a quote and is "@" again now — the rest up to the next space
                // is the domain, typed in Latin, and must be left alone. Only
                // if nothing was typed since (the delayed check runs later).
                if mapped == "@", typedChars == typedMark {
                    inEmail = true
                    wordParser.clear()
                }
            }
            if keepFollowingBoundary { newBoundary = nil }
            replaceLastWord(original: original, with: replacement, restoreLangPrefix: curLangPrefix, targetLangPrefix: otherLangPrefix,
                            keepFollowingBoundary: keepBoundary, boundary: newBoundary,
                            deleteCountOverride: original.count, trailing: trailingTyped, typedMark: typedMark, undoText: undoText,
                            learnOnUndo: UserDictionary.Language(rawValue: curLangPrefix).map { LearnedWord(word: core, language: $0) })
            playSwitchSound(); menuBar.updateStatusTitleAndColor()
            return true
        }
    }

    /// The character the same key types in the other layout ("?" → ","),
    /// when that is punctuation too: a shifted punctuation key that types a
    /// letter there (":" → "Ж") is far more likely meant as typed.
    private func convertedBoundary(_ boundary: UnicodeScalar, from source: KeyboardLayoutConverter.Script) -> UnicodeScalar {
        let other: KeyboardLayoutConverter.Script = source == .latin ? .cyrillic : .latin
        let mapped = KeyboardLayoutConverter.convert(String(Character(boundary)), from: source, to: other)
        guard mapped.unicodeScalars.count == 1, let scalar = mapped.unicodeScalars.first,
              !CharacterSet.letters.contains(scalar) else { return boundary }
        return scalar
    }

    /// For a word whose start we didn't see: once the app has taken the
    /// boundary, read the field and decide only if the buffered text really is
    /// a whole word there. Without a readable field it stays untouched.
    private func processIfWholeWordLater(_ token: String, typedIn source: KeyboardLayoutConverter.Script,
                                         boundary: UnicodeScalar?, boundaryInSourceLayout: Bool,
                                         keyHeld: Bool = false, typedMark: Int) {
        if isRunningUnitTests || testSimulationMode {
            dlog("[PROC] skip: word start unknown")
            if keyHeld { releaseHeldKey() }
            return
        }
        // Some apps (Word, Telegram) show the last keys in their field a
        // little late: look once more before giving up on the word.
        func check(after delay: Double, retry: Bool) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                func skip(_ reason: String) {
                    self.dlog("[PROC] skip: \(reason)")
                    if keyHeld { self.releaseHeldKey() }
                }
                guard let el = self.axFocusedElement() else { return skip("word start unknown, no AX") }
                let target = AXTextTarget(element: el)
                guard let text = target.text,
                      let caret = Self.caretForWholeWordCheck(text: text as NSString, selection: target.selection),
                      WordReplacementPlanner.isWholeWord(token, beforeCaret: caret, in: text as NSString) else {
                    if retry { return check(after: Timing.fieldCatchUp, retry: false) }
                    return skip("\(token) is not a whole word in the field")
                }
                let (core, trailing, decision) = self.decider.decide(token: token, typedIn: source)
                // The boundary already went through to the app — unless it is
                // a held Return, which follows the edit.
                let replaced = self.act(on: decision, core: core, trailing: trailing, source: source,
                                        keepFollowingBoundary: !keyHeld, boundary: keyHeld ? nil : boundary,
                                        boundaryInSourceLayout: boundaryInSourceLayout, typedMark: typedMark)
                if keyHeld && !replaced { self.releaseHeldKey() }
            }
        }
        check(after: Timing.commitDelay, retry: true)
    }

    /// Where a word whose start we didn't see should end in the field: at
    /// the caret, or — for a field that reports its text but no caret, like
    /// Warp's terminal — at the end of the text, where typing goes. Nil while
    /// text is selected.
    static func caretForWholeWordCheck(text: NSString, selection: NSRange?) -> Int? {
        guard let selection else { return text.length }
        return selection.length == 0 ? selection.location : nil
    }

    private func oppositeLanguagePrefix(_ prefix: String) -> String {
        prefix == "en" ? "uk" : "en"
    }

    private func rememberBlindUndo(original: String,
                                   corrected: String,
                                   restoreLangPrefix: String,
                                   wordsAhead: Int = 0,
                                   charsAfter: Int = 0,
                                   typedMark: Int? = nil) {
        guard !original.isEmpty, !corrected.isEmpty else { return }
        lastCorrectionUndo = CorrectionUndo(
            element: nil,
            pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
            range: nil,
            original: original,
            corrected: corrected,
            before: "",
            after: "",
            restoreLangPrefix: restoreLangPrefix,
            keystrokeOnly: true,
            wordsAhead: wordsAhead,
            charsAfter: charsAfter,
            typedMark: typedMark
        )
    }

    private func rememberAXUndo(element: AXUIElement,
                                range: NSRange,
                                original: String,
                                corrected: String,
                                before: String,
                                after: String,
                                restoreLangPrefix: String) {
        guard !original.isEmpty, !corrected.isEmpty else { return }
        lastCorrectionUndo = CorrectionUndo(
            element: element,
            pid: axPID(element),
            range: CFRange(location: range.location, length: range.length),
            original: original,
            corrected: corrected,
            before: before,
            after: after,
            restoreLangPrefix: restoreLangPrefix,
            keystrokeOnly: false,
            wordsAhead: 0
        )
    }

    // MARK: - Convert selection

    /// Converts the selected text to the other layout ("Ghbdsn/" ⇄ "Привіт.")
    /// and leaves the result selected, so doing it again flips it back.
    private func convertSelection() {
        loseTrackOfText("convert selection")
        #if DEBUG
        if isRunningUnitTests || testSimulationMode {
            if let flip = KeyboardLayoutConverter.flipLayout(of: testSelectedText) { testSelectedText = flip.text }
            return
        }
        #endif
        afterModifiersReleased {
            if self.axConvertSelection() { return }
            self.convertSelectionByCopying()
        }
    }

    /// The precise path: read the selection, replace it, reselect the result.
    private func axConvertSelection() -> Bool {
        guard let el = axFocusedElement(), axWritable(el),
              let sel = axSelectedRange(el), sel.length > 0,
              let selected = axStringForRange(el, CFRange(location: sel.location, length: sel.length)),
              let flip = KeyboardLayoutConverter.flipLayout(of: selected) else { return false }
        let newRange = NSRange(location: sel.location, length: (flip.text as NSString).length)
        isSynthesizing = true
        _ = AXTextTarget(element: el).replace(sel, with: flip.text)
        let took = axEditTook {
            self.axStringForRange(el, CFRange(location: newRange.location, length: newRange.length)) == flip.text
        }
        if took { _ = axSetSelectedRange(el, newRange) }
        isSynthesizing = false
        guard took else { return false }
        dlog("[SELECTION] AX: \(selected) → \(flip.text)")
        if let full = axStringValue(el) {
            let (before, after) = axContext(around: newRange, in: full as NSString)
            rememberAXUndo(element: el, range: newRange, original: selected, corrected: flip.text,
                           before: before, after: after, restoreLangPrefix: flip.from.languagePrefix)
        }
        switchLayoutAfterSelection(to: flip.to)
        return true
    }

    /// Without Accessibility: copy the selection, then type the result over it.
    private func convertSelectionByCopying() {
        isSynthesizing = true
        copySelectionKeepingClipboard { copied in
            let selected = copied ?? ""
            guard let flip = KeyboardLayoutConverter.flipLayout(of: selected) else {
                self.isSynthesizing = false
                self.dlog("[SELECTION] nothing selected")
                return NSSound.beep()
            }
            self.dlog("[SELECTION] keystrokes: \(selected) → \(flip.text)")
            let targetID = self.layoutID(forLanguagePrefix: flip.to.languagePrefix) ?? self.otherLayoutID()
            self.ensureSwitch(to: targetID) {
                self.typeUnicode(flip.text)
                self.menuBar.updateStatusTitleAndColor()
                self.playSwitchSound()
                self.isSynthesizing = false
            }
        }
    }

    /// Copies the selection with ⌘C and hands over its text, then puts the
    /// user's clipboard back. Word writes the copy late, and sometimes twice
    /// (a second write ~100 ms after the first), so: wait for the first
    /// write, wait until the clipboard has been quiet for a while, read and
    /// restore — and for a short time afterwards, undo any further write of
    /// the same copy.
    private var clipboardCopyGeneration = 0

    private func copySelectionKeepingClipboard(_ done: @escaping (String?) -> Void) {
        let pb = NSPasteboard.general
        // A guard still watching for an earlier copy's late write stops here:
        // the clipboard is about to change on purpose.
        clipboardCopyGeneration += 1
        let generation = clipboardCopyGeneration
        let snapshot = PasteboardSnapshot(from: pb)
        pb.clearContents()
        var lastCount = pb.changeCount
        tapKeyWithFlags(CGKeyCode(kVK_ANSI_C), flags: .maskCommand)
        let poll = Timing.clipboardPoll
        let quietTicks = Int((Timing.clipboardSettle / poll).rounded())
        let maxTicks = Int((Timing.clipboardMaxWait / poll).rounded())
        let guardTicks = Int((Timing.clipboardGuard / poll).rounded())

        func finish() {
            let text = pb.string(forType: .string)
            snapshot.restore(to: pb)
            guardRestore(copied: text, restoredCount: pb.changeCount, ticksLeft: guardTicks)
            done(text)
        }
        // After restoring: a late write of the same copy is put back too.
        func guardRestore(copied: String?, restoredCount: Int, ticksLeft: Int) {
            // Nothing was copied: no late write to recognise.
            guard ticksLeft > 0, copied != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + poll) {
                guard generation == self.clipboardCopyGeneration else { return }
                var count = restoredCount
                if pb.changeCount != restoredCount {
                    guard pb.string(forType: .string) == copied else { return }   // the user copied something
                    self.dlog("[CLIPBOARD] late write of the copy undone")
                    snapshot.restore(to: pb)
                    count = pb.changeCount
                }
                guardRestore(copied: copied, restoredCount: count, ticksLeft: ticksLeft - 1)
            }
        }
        func wait(tick: Int, written: Bool, quiet: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + poll) {
                let changed = pb.changeCount != lastCount
                lastCount = pb.changeCount
                let nowWritten = written || changed
                let nowQuiet = changed ? 0 : quiet + 1
                if tick >= maxTicks || (nowWritten && nowQuiet >= quietTicks) { return finish() }
                wait(tick: tick + 1, written: nowWritten, quiet: nowQuiet)
            }
        }
        wait(tick: 0, written: false, quiet: 0)
    }

    /// Carry on typing in the language the selection was converted to.
    private func switchLayoutAfterSelection(to script: KeyboardLayoutConverter.Script) {
        let targetID = layoutID(forLanguagePrefix: script.languagePrefix) ?? otherLayoutID()
        ensureSwitch(to: targetID) { self.menuBar.updateStatusTitleAndColor() }
        playSwitchSound()
    }

    // MARK: - Ambiguity actions

    private func correctLastAmbiguousWord() {
        dlog("[AMBIG] convert requested — stack=\(ambiguityStack.count) blind=\(ambiguityStack.filter(\.keystrokeOnly).count)")
        if ambiguityStack.isEmpty {
            // Nothing ambiguous: flip back an automatic correction only if it
            // just happened. Reaching for an older one surprised people and,
            // done with keystrokes, sent the caret across the text.
            if let undo = lastCorrectionUndo, undo.wordsAhead <= 0 {
                undoLastCorrection()
                return
            }
            dlog("[HOTKEY] nothing to convert")
            NSSound.beep()
            return
        }
        applyMostRecentAmbiguityAndRestoreCaret()
    }

    private func undoLastCorrection() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.undoLastCorrection() }
            return
        }

        guard let undo = lastCorrectionUndo else {
            dlog("[UNDO] nothing to undo")
            NSSound.beep()
            return
        }
        lastCorrectionUndo = nil

        #if DEBUG
        if isRunningUnitTests || testSimulationMode {
            if testSimulateUndoOnTestText(undo) { learn(from: undo) } else { NSSound.beep() }
            return
        }
        #endif

        // Prefer an exact-string AX replacement in the focused field (robust for
        // punctuation and blind undos); then the stored-range AX path; then keys.
        // Matching by text only identifies the word right before the caret.
        if undo.wordsAhead <= 0, axUndoByText(undo) {
            learn(from: undo)
            return dlog("[UNDO] AX by text: \(undo.corrected) → \(undo.original)")
        }
        if !undo.keystrokeOnly, applyAXUndo(undo) {
            learn(from: undo)
            return dlog("[UNDO] AX by range: \(undo.corrected) → \(undo.original)")
        }
        guard keystrokeStepsBack(wordsAhead: undo.wordsAhead, charsAfter: undo.charsAfter, typedMark: undo.typedMark) != nil else {
            dlog("[UNDO] \(undo.corrected) is out of reach for keystrokes (words ahead \(undo.wordsAhead))")
            NSSound.beep()
            return
        }
        dlog("[UNDO] keystrokes: \(undo.corrected) → \(undo.original) wordsAhead=\(undo.wordsAhead) charsAfter=\(undo.charsAfter)")
        fallbackNavigateAndUndo(undo)
        learn(from: undo)
    }

    /// Undoing an automatic correction says the word was meant as typed:
    /// remember it (visible in Settings → Dictionary) so it isn't converted
    /// again — with both readings known it becomes ambiguous and stays put.
    private func learn(from undo: CorrectionUndo) {
        guard let learned = undo.learnOnUndo else { return }
        let added = userDictionary.add(learned.word, to: [learned.language])
        dlog("[LEARN] \(learned.word) → \(learned.language.rawValue) dictionary\(added.isEmpty ? " (already there)" : "")")
    }

    private func forceCorrectLastWord() {
        // Determine current and target language prefixes
        let curID = layoutManager.currentInputSourceID()
        let curLangPrefix: String = isLayoutUkrainian(curID) ? "uk" : "en"
        let targetLangPrefix: String = (curLangPrefix == "en") ? "uk" : "en"

        // If we are in the middle of typing a word, we know the exact text from
        // the in-memory buffer — unless it may be the tail of a longer word, in
        // which case the document path below finds the whole word instead.
        if !wordParser.buffer.isEmpty && !textBeforeWordUnknown {
            let core = wordParser.buffer
            let converted = convert(core, from: curLangPrefix, to: targetLangPrefix)
            let cand = AmbiguousCandidate(
                element: nil,
                pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
                range: nil,
                original: core,
                converted: converted,
                before: "",
                after: "",
                when: CFAbsoluteTimeGetCurrent(),
                targetLangPrefix: targetLangPrefix,
                keystrokeOnly: true,
                wordsAhead: 0,
                charsAfter: 0,
                typedMark: typedChars
            )
            wordParser.clear()

            #if DEBUG
            if isRunningUnitTests || testSimulationMode {
                fallbackNavigateAndReplace(cand)   // simulates on the test document
                return
            }
            #endif

            // Prefer a precise AX edit; fall back to keystroke navigation.
            if axReplaceWordBeforeCaret(original: core, with: converted,
                                        restoreLangPrefix: curLangPrefix,
                                        boundaryToInsert: nil) {
                let switchTo = layoutID(forLanguagePrefix: targetLangPrefix) ?? otherLayoutID()
                ensureSwitch(to: switchTo) { self.menuBar.updateStatusTitleAndColor() }
                playSwitchSound()
                return
            }
            fallbackNavigateAndReplace(cand)
            return
        }

        #if DEBUG
        if isRunningUnitTests || testSimulationMode {
            if let r = lastWordRange(in: testDocumentText) {
                let word = String(testDocumentText[r])
                let converted = convert(word, from: curLangPrefix, to: targetLangPrefix)
                let original = String(testDocumentText[r])
                testDocumentText.replaceSubrange(r, with: converted)
                rememberBlindUndo(original: original, corrected: converted, restoreLangPrefix: curLangPrefix,
                                  typedMark: typedChars)
            }
            playSwitchSound(); menuBar.updateStatusTitleAndColor()
            return
        }
        #endif

        // Prefer a precise Accessibility edit of the last word in the document.
        if axCorrectLastWordInDocument(curLangPrefix: curLangPrefix, targetLangPrefix: targetLangPrefix) {
            let switchTo = layoutID(forLanguagePrefix: targetLangPrefix) ?? otherLayoutID()
            ensureSwitch(to: switchTo) { self.menuBar.updateStatusTitleAndColor() }
            playSwitchSound()
            return
        }

        // Fallback path without relying on Accessibility:
        // select the last word via Option navigation, copy it, convert, then replace selection.
        afterModifiersReleased {
            self.isSynthesizing = true
            self.optLeft()
            self.shiftOptRight()
            self.copySelectionKeepingClipboard { copied in
                let original = copied ?? ""
                guard !original.isEmpty else { self.isSynthesizing = false; self.playSwitchSound(); return }
                let converted = self.convert(original, from: curLangPrefix, to: targetLangPrefix)
                // Type over the current selection (deleting it first lets
                // Word's smart cut take the neighbouring space with it).
                let targetID = self.layoutID(forLanguagePrefix: targetLangPrefix) ?? self.otherLayoutID()
                self.ensureSwitch(to: targetID) {
                    self.typeUnicode(converted)
                    self.rememberBlindUndo(original: original, corrected: converted, restoreLangPrefix: curLangPrefix)
                    // Restore caret position after trailing boundary (e.g., space)
                    self.optRight()
                    self.menuBar.updateStatusTitleAndColor()
                    self.playSwitchSound()
                    self.isSynthesizing = false
                }
            }
        }
    }

    // MARK: - Immediate auto-fix (simulate keys)

    private enum SpecialKey { case leftArrow, rightArrow }

    private func replaceLastWord(original oldWord: String,
                                 with newWord: String,
                                 restoreLangPrefix: String,
                                 targetLangPrefix: String,
                                  keepFollowingBoundary: Bool,
                                 boundary: UnicodeScalar? = nil,
                                 deleteCountOverride: Int? = nil,
                                 trailing: String = "",
                                 typedMark: Int? = nil,
                                 undoText: (original: String, corrected: String)? = nil,
                                 learnOnUndo: LearnedWord? = nil) {
        let deleteCount = deleteCountOverride ?? wordParser.buffer.count
        runEdited = true   // what was typed since the last space is no longer all as typed
        let initialUndoWordsAhead = (keepFollowingBoundary || boundary != nil) ? -1 : 0
        let typedBoundary = boundary != nil || keepFollowingBoundary
        /// Completes the undo record the edit just saved.
        func finishUndo(charsAfter: Int) {
            guard lastCorrectionUndo != nil else { return }
            lastCorrectionUndo?.learnOnUndo = learnOnUndo
            lastCorrectionUndo?.typedMark = typedMark
            lastCorrectionUndo?.charsAfter = charsAfter
            if let undoText {
                // The converted punctuation is part of what undo restores.
                lastCorrectionUndo?.original = undoText.original
                lastCorrectionUndo?.corrected = undoText.corrected
                lastCorrectionUndo?.charsAfter = 0
                lastCorrectionUndo?.range = nil
            }
        }
        #if DEBUG
        if isRunningUnitTests || testSimulationMode {
            let removeCount = min(deleteCount + trailing.count, testDocumentText.count)
            for _ in 0..<removeCount { testDocumentText.removeLast() }
            testDocumentText += newWord + trailing
            if let s = boundary {
                testDocumentText.unicodeScalars.append(s)
            }
            rememberBlindUndo(original: oldWord, corrected: newWord, restoreLangPrefix: restoreLangPrefix, wordsAhead: initialUndoWordsAhead)
            finishUndo(charsAfter: trailing.count + (typedBoundary ? 1 : 0))
            releaseHeldKey()
            return
        }
        #endif

        DispatchQueue.main.async {
            self.dlog("[REPLACE] start app=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") synth=\(self.isSynthesizing) curID=\(self.layoutManager.currentInputSourceID()) buffer=\(self.wordParser.buffer)")

            // Prefer a precise Accessibility edit. A normal boundary (space,
            // punctuation) was swallowed from the event stream, so bake it back
            // in; a special boundary (return/tab) was let through and is handled
            // by the app itself, so there is nothing to reinsert.
            let boundaryToInsert: UnicodeScalar? = keepFollowingBoundary ? nil : boundary
            // Edit the word together with punctuation kept after it ("j[jxt,"),
            // so a swallowed boundary is put back after that punctuation, not
            // between it and the word ("охоче ,").
            if self.axReplaceWordBeforeCaret(original: oldWord + trailing, with: newWord + trailing,
                                             restoreLangPrefix: restoreLangPrefix,
                                             boundaryToInsert: boundaryToInsert) {
                self.dlog("[REPLACE] AX edit applied: \(oldWord + trailing) → \(newWord + trailing)")
                finishUndo(charsAfter: typedBoundary ? 1 : 0)   // trailing is part of the record
                self.releaseHeldKey()   // a held Return goes out after the edit
                // The text edit needed no layout switch; switch only so the user
                // continues typing in the target layout (UX).
                let switchTo = self.layoutID(forLanguagePrefix: targetLangPrefix) ?? self.otherLayoutID()
                self.ensureSwitch(to: switchTo) { self.menuBar.updateStatusTitleAndColor() }
                return
            }

            // The app may not have inserted the last keystrokes yet. Hold the
            // user's new keys, give it a moment, and try the precise edit again.
            self.isSynthesizing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Timing.commitDelay) {
                if self.axReplaceWordBeforeCaret(original: oldWord + trailing, with: newWord + trailing,
                                                 restoreLangPrefix: restoreLangPrefix,
                                                 boundaryToInsert: boundaryToInsert) {
                    self.dlog("[REPLACE] AX edit applied on retry: \(oldWord) → \(newWord)")
                    finishUndo(charsAfter: typedBoundary ? 1 : 0)
                    self.isSynthesizing = false
                    let switchTo = self.layoutID(forLanguagePrefix: targetLangPrefix) ?? self.otherLayoutID()
                    self.ensureSwitch(to: switchTo) { self.menuBar.updateStatusTitleAndColor() }
                    return
                }

                // Fallback: synthetic-keystroke choreography for fields without AX.
                self.dlog("[REPLACE] AX edit unavailable or not applied; using keystroke fallback")
                if keepFollowingBoundary { self.tapKey(.leftArrow) } // keep trailing boundary (space, etc.)
                // Trailing punctuation typed after the word ("ghbdsn,") is still
                // in the field: delete it with the word and retype it after.
                self.sendBackspace(times: deleteCount + trailing.count)

                let switchTo = self.layoutID(forLanguagePrefix: targetLangPrefix) ?? self.otherLayoutID()
                // Re-type the swallowed boundary along with the word.
                let boundaryText = boundary.map { String($0) } ?? ""
                self.ensureSwitch(to: switchTo) {
                    self.typeUnicode(newWord + trailing + boundaryText)
                    // The boundary was already counted as a word by now, so no
                    // -1 here; the undo steps over the boundary and trailing
                    // punctuation that follow the word.
                    self.rememberBlindUndo(original: oldWord, corrected: newWord, restoreLangPrefix: restoreLangPrefix)
                    finishUndo(charsAfter: trailing.count + (typedBoundary ? 1 : 0))
                    if keepFollowingBoundary { self.tapKey(.rightArrow) }
                    self.menuBar.updateStatusTitleAndColor()
                    self.isSynthesizing = false
                }
            }
        }
    }

    private func sendBackspace(times: Int) {
        if isRunningUnitTests { return }
        #if DEBUG
        if testSimulationMode { return }
        #endif
        guard times > 0 else { return }
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let vk = CGKeyCode(kVK_Delete)
        for _ in 0..<times {
            postSynthetic(withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true)))
            postSynthetic(withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false)))
        }
    }

    private func typeUnicode(_ text: String) {
        if isRunningUnitTests { return }
        #if DEBUG
        if testSimulationMode { return }
        #endif
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        for scalar in text.unicodeScalars {
            var u = UniChar(scalar.value)
            let down = withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true))
            down?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
            postSynthetic(down)
            let up = withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false))
            up?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
            postSynthetic(up)
        }
    }

    private func tapKey(_ key: SpecialKey) {
        if isRunningUnitTests { return }
        #if DEBUG
        if testSimulationMode { return }
        #endif
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let code: CGKeyCode = (key == .leftArrow) ? CGKeyCode(kVK_LeftArrow) : CGKeyCode(kVK_RightArrow)
        postSynthetic(withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)))
        postSynthetic(withoutModifiers(CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)))
    }

    private func tapKeyWithFlags(_ key: CGKeyCode, flags: CGEventFlags) {
        if isRunningUnitTests { return }
        #if DEBUG
        if testSimulationMode { return }
        #endif
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        down?.flags = flags
        postSynthetic(down)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        up?.flags = flags
        postSynthetic(up)
    }

    /// Events from the HID-state source inherit whatever modifiers are held
    /// right now — usually the hotkey's ⌃⌥⌘ — and apps then read our
    /// Backspace and letters as shortcuts. Plain keys get no modifiers.
    private func withoutModifiers(_ event: CGEvent?) -> CGEvent? {
        event?.flags = []
        return event
    }

    /// Runs `work` once the user lets go of the hotkey's modifiers (or after
    /// ~1.5 s). Some apps check the live modifier state rather than the event's
    /// own flags, so keystroke edits wait until no modifier is held.
    private func afterModifiersReleased(_ work: @escaping () -> Void, attempts: Int = 75) {
        let held = CGEventSource.flagsState(.hidSystemState)
            .intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if held.isEmpty || attempts == 0 { return work() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            self.afterModifiersReleased(work, attempts: attempts - 1)
        }
    }

    private func markSynthetic(_ event: CGEvent?) -> CGEvent? {
        event?.setIntegerValueField(.eventSourceUserData, value: syntheticEventUserData)
        return event
    }

    private func postSynthetic(_ event: CGEvent?) {
        guard let event = markSynthetic(event) else { return }
        // The session tap, not the annotated one: annotated events went to
        // Chrome's window but never reached its Save sheet in front of it.
        // Our own tap sees them and lets them through (they're tagged).
        event.post(tap: .cgSessionEventTap)
        // Some apps drop key events that arrive in a burst: Telegram lost
        // whole words and spaces with no gap, and was clean from ~5 ms.
        usleep(Timing.syntheticKeyGap)
    }

    private func isSyntheticEvent(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == syntheticEventUserData
    }

    private func optLeft()       { tapKeyWithFlags(CGKeyCode(kVK_LeftArrow),  flags: .maskAlternate) }
    private func optRight()      { tapKeyWithFlags(CGKeyCode(kVK_RightArrow), flags: .maskAlternate) }
    private func shiftOptRight() { tapKeyWithFlags(CGKeyCode(kVK_RightArrow), flags: [.maskAlternate, .maskShift]) }

    // Ensure layout really switched before typing
    // Bumped on every ensureSwitch so a newer switch supersedes older retry
    // loops. Without this, an in-flight correction's "switch to Ukrainian" loop
    // keeps firing and overrides a subsequent undo's "switch to English",
    // leaving the wrong layout active — after which the next word converts as a
    // no-op and the app appears to "stop correcting".
    private var switchGeneration = 0

    private func ensureSwitch(to targetID: String, attempts: Int = 12, done: @escaping () -> Void) {
        switchGeneration += 1
        let generation = switchGeneration
        func attempt(_ n: Int) {
            guard generation == self.switchGeneration else { done(); return }  // superseded
            self.layoutManager.switchLayout(to: targetID)
            DispatchQueue.main.asyncAfter(deadline: .now() + Timing.layoutSettle) {
                guard generation == self.switchGeneration else { done(); return }
                if self.layoutManager.currentInputSourceID() == targetID || n >= attempts { done() }
                else { attempt(n + 1) }
            }
        }
        attempt(1)
    }

    private func otherLayoutID() -> String {
        let cur = layoutManager.currentInputSourceID()
        return (cur == preferences.primaryID) ? preferences.secondaryID : preferences.primaryID
    }

    private func layoutID(forLanguagePrefix prefix: String) -> String? {
        if prefix == "uk" {
            if isLayoutUkrainian(preferences.primaryID) { return preferences.primaryID }
            if isLayoutUkrainian(preferences.secondaryID) { return preferences.secondaryID }
            return nil
        } else {
            if isLayoutLatin(preferences.primaryID) { return preferences.primaryID }
            if isLayoutLatin(preferences.secondaryID) { return preferences.secondaryID }
            return nil
        }
    }

    // A given input-source id always maps to the same script, so memoize the
    // (otherwise string-heavy) classification. No invalidation needed: the
    // answer for an id never changes.
    private var ukrainianClassification: [String: Bool] = [:]
    private var latinClassification: [String: Bool] = [:]

    private func isLayoutUkrainian(_ id: String) -> Bool {
        if let cached = ukrainianClassification[id] { return cached }
        let result = computeIsLayoutUkrainian(id)
        ukrainianClassification[id] = result
        return result
    }

    private func computeIsLayoutUkrainian(_ id: String) -> Bool {
        if layoutManager.isLanguage(id: id, hasPrefix: "uk") { return true }
        let name = layoutManager.inputSourceInfo(for: id)?.name.lowercased() ?? ""
        return name.contains("ukrainian") || name.contains("україн")
    }

    private func isLayoutLatin(_ id: String) -> Bool {
        if let cached = latinClassification[id] { return cached }
        let result = computeIsLayoutLatin(id)
        latinClassification[id] = result
        return result
    }

    private func computeIsLayoutLatin(_ id: String) -> Bool {
        let langs = layoutManager.inputSourceInfo(for: id)?.languages ?? []
        if langs.contains(where: { $0.hasPrefix("en") }) { return true }
        if langs.contains(where: { $0.localizedCaseInsensitiveContains("latn") }) { return true }
        if langs.contains(where: { $0.hasPrefix("mul") }) { return true } // ABC often mul-Latn
        let name = layoutManager.inputSourceInfo(for: id)?.name.lowercased() ?? ""
        if name.contains("abc") || name.contains("u.s.") || name == "us" { return true }
        let idLower = id.lowercased()
        if idLower.contains("com.apple.keylayout.abc") || idLower.contains("com.apple.keylayout.us") { return true }
        return false
    }

    // MARK: - EN ⇄ UK keyboard-position mapping

    func convert(_ word: String, from src: String, to dst: String) -> String {
        KeyboardLayoutConverter.convert(word, from: src, to: dst)
    }

    // MARK: - Accessibility helpers & tie capture

    private func axFocusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()

        func copyAXElement(_ el: AXUIElement, _ attr: CFString) -> AXUIElement? {
            var ref: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, attr, &ref)
            guard err == .success, let val = ref, CFGetTypeID(val) == AXUIElementGetTypeID() else { return nil }
            return (val as! AXUIElement)
        }

        if let direct = copyAXElement(sys, kAXFocusedUIElementAttribute as CFString) { return direct }

        if let appEl = copyAXElement(sys, kAXFocusedApplicationAttribute as CFString),
           let el = copyAXElement(appEl, kAXFocusedUIElementAttribute as CFString) { return el }

        if let app = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            if let el = copyAXElement(appEl, kAXFocusedUIElementAttribute as CFString) { return el }
            if let winEl = copyAXElement(appEl, kAXFocusedWindowAttribute as CFString),
               let el = copyAXElement(winEl, kAXFocusedUIElementAttribute as CFString) { return el }
        }
        return nil
    }

    private func axPID(_ el: AXUIElement) -> pid_t {
        var pid: pid_t = 0; AXUIElementGetPid(el, &pid); return pid
    }

    // The raw AX value/selected-range marshalling lives in `AXTextTarget`; these
    // keep the existing element-based call sites (ambiguity/undo) working while
    // sharing a single implementation.
    private func axStringValue(_ el: AXUIElement) -> String? {
        AXTextTarget(element: el).text
    }

    private func axSelectedRange(_ el: AXUIElement) -> NSRange? {
        AXTextTarget(element: el).selection
    }

    private func axStringForRange(_ el: AXUIElement, _ range: CFRange) -> String? {
        var r = range
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var ref: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            el,
            kAXStringForRangeParameterizedAttribute as CFString,
            param,
            &ref
        ) == .success, let s = ref as? String {
            return s
        }
        return nil
    }

    private func focusedTextBeforeCaret() -> String {
        #if DEBUG
        if testSimulationMode { return testDocumentText }
        #endif
        if let el = axFocusedElement(), let caret = axSelectedRange(el) {
            let range = CFRange(location: 0, length: caret.location)
            return axStringForRange(el, range) ?? ""
        }
        return ""
    }

    private func axSetSelectedRange(_ el: AXUIElement, _ range: NSRange) -> Bool {
        AXTextTarget(element: el).select(range)
    }


    /// Re-locates a previously captured range inside the element's *current*
    /// text (it may have shifted as the user kept typing). Tries the stored
    /// range first, then a context-anchored search (`before+expected+after`),
    /// then a backwards search for the bare expected string. Returns nil if it
    /// can no longer be found.
    private func relocateRange(_ initial: NSRange,
                               in ns: NSString,
                               expecting expected: String,
                               before: String,
                               after: String) -> NSRange? {
        if initial.location + initial.length <= ns.length,
           ns.substring(with: initial) == expected {
            return initial
        }
        let windowStart = max(0, initial.location - 128)
        let windowEnd   = min(ns.length, initial.location + initial.length + 128)
        let window = NSRange(location: windowStart, length: max(0, windowEnd - windowStart))

        let needle = before + expected + after
        var found = ns.range(of: needle, options: [], range: window)
        if found.location != NSNotFound {
            return NSRange(location: found.location + (before as NSString).length,
                           length: (expected as NSString).length)
        }
        found = ns.range(of: expected, options: [.backwards], range: window)
        guard found.location != NSNotFound else { return nil }
        return found
    }

    /// Computes where the caret should land after `replacedRange` is swapped
    /// for text of length `newLength`.
    private func adjustedCaret(_ caret: Int,
                               afterReplacing replacedRange: NSRange,
                               withLength newLength: Int) -> Int {
        WordReplacementPlanner.adjustedCaret(caret, afterReplacing: replacedRange, withLength: newLength)
    }

    /// Surrounding text (±`contextRadius`) used to re-anchor a range during undo.
    private func axContext(around range: NSRange, in ns: NSString) -> (before: String, after: String) {
        WordReplacementPlanner.context(around: range, in: ns, radius: contextRadius)
    }

    /// Writes a computed `Plan` to a text target and records a precise undo when
    /// the target is backed by an AX element. Returns false (touching nothing
    /// observable) if the plan is nil or the write fails, so callers can fall
    /// back to synthetic keystrokes. Drives either a live element or a fake, so
    /// the whole read→plan→write→caret cycle is unit-testable.
    @discardableResult
    private func apply(_ plan: WordReplacementPlanner.Plan?,
                       on target: TextTarget,
                       restoreLangPrefix: String) -> Bool {
        guard let plan else { return false }
        // Restore rather than clear: during a retry the caller is already
        // holding the user's keys and must keep holding them if this fails.
        let wasSynthesizing = isSynthesizing
        isSynthesizing = true
        guard let settled = settleBeforeEdit(plan, on: target) else {
            // The field changed in a way the plan can't follow: leave it to
            // the caller's fallback, with the caret where it was.
            _ = target.select(NSRange(location: plan.originalCaret, length: 0))
            isSynthesizing = wasSynthesizing
            return false
        }
        // Replace just the word's range (not the whole field) so the app doesn't
        // yank the caret to the start.
        let wrote = target.replace(settled.range, with: plan.replacement)
        let confirmed = axEditTook { target.text == settled.expected }
        if !confirmed, let el = target.axElement {
            let scope = axWriteScope(el)
            if axWritesIgnored.insert(scope).inserted { dlog("[AX] writes not applied by pid \(scope.pid)\(scope.isWebContent ? " in web content" : "") (reported \(wrote ? "success" : "failure")); using keystrokes there from now on") }
        }
        guard confirmed else {
            // The word may be left selected; put the caret back exactly where
            // it was, which is where the caller's keystroke fallback expects it.
            // (Collapsing to the end of the word instead put it before an
            // already-typed space, and the fallback then kept the word's last
            // letter: "привітn".) Then report failure.
            _ = target.select(NSRange(location: plan.originalCaret, length: 0))
            isSynthesizing = wasSynthesizing
            return false
        }
        _ = target.select(NSRange(location: plan.newCaret, length: 0))
        isSynthesizing = wasSynthesizing

        if let el = target.axElement {
            rememberAXUndo(element: el, range: plan.correctedRange,
                           original: plan.original, corrected: plan.converted,
                           before: plan.before, after: plan.after,
                           restoreLangPrefix: restoreLangPrefix)
        }
        return true
    }

    /// Selects the word to edit and returns its range and the text expected
    /// after the edit. Selecting it can make the app commit a pending
    /// autocorrection first: Telegram turned a selected "lzre" into "lore",
    /// dropped the selection and inserted the replacement after it
    /// ("loreдяку"). When the text changed only inside the word, the
    /// autocorrected word is what gets replaced; any other change returns nil.
    private func settleBeforeEdit(_ plan: WordReplacementPlanner.Plan,
                                  on target: TextTarget) -> (range: NSRange, expected: String)? {
        guard let before = target.text, target.select(plan.replacedRange),
              let now = target.text else { return nil }
        guard now != before else { return (plan.replacedRange, plan.newText) }
        let old = before as NSString, new = now as NSString
        let start = plan.replacedRange.location
        let tailLength = old.length - NSMaxRange(plan.replacedRange)
        let length = new.length - start - tailLength
        guard length > 0,
              new.substring(to: start) == old.substring(to: start),
              new.substring(from: new.length - tailLength) == old.substring(from: NSMaxRange(plan.replacedRange))
        else {
            dlog("[AX] field changed when selecting the word; not editing")
            return nil
        }
        let range = NSRange(location: start, length: length)
        dlog("[AX] the app changed the word when it was selected (autocorrect?): \(old.substring(with: plan.replacedRange).debugDescription) → \(new.substring(with: range).debugDescription)")
        guard target.select(range) else { return nil }
        return (range, new.replacingCharacters(in: range, with: plan.replacement))
    }

    /// Replaces a *known* word sitting immediately before the caret in `target`
    /// — no synthetic keystrokes and no layout-switch timing. Returns false when
    /// the target is unreadable, has an active selection, or the word can't be
    /// confidently located, so the caller can fall back to synthetic keystrokes.
    ///
    /// - Parameter boundaryToInsert: a boundary (space/punctuation) that was
    ///   swallowed and must be reinserted after the corrected word. Pass nil
    ///   when the boundary is still in the document or when correcting mid-word.
    @discardableResult
    func replaceWord(on target: TextTarget,
                     original: String,
                     converted: String,
                     boundaryToInsert: UnicodeScalar?,
                     restoreLangPrefix: String) -> Bool {
        guard let text = target.text,
              let sel = target.selection, sel.length == 0 else { return false }
        let plan = WordReplacementPlanner.planReplacement(
            fullText: text as NSString, caret: sel.location,
            original: original, converted: converted,
            boundaryToInsert: boundaryToInsert, contextRadius: contextRadius)
        return apply(plan, on: target, restoreLangPrefix: restoreLangPrefix)
    }

    /// Finds the last word at or before the caret in `target` and converts it in
    /// place. Used by force-correct when there is no in-memory buffer. Returns
    /// false if the target is unreadable or no convertible word is found.
    @discardableResult
    func correctLastWord(on target: TextTarget,
                         convert: (String) -> String,
                         restoreLangPrefix: String) -> Bool {
        guard let text = target.text,
              let sel = target.selection, sel.length == 0 else { return false }
        let plan = WordReplacementPlanner.planLastWord(
            fullText: text as NSString, caret: sel.location,
            convert: convert, contextRadius: contextRadius)
        return apply(plan, on: target, restoreLangPrefix: restoreLangPrefix)
    }

    /// Whether an AX edit actually changed the text, judged by reading it back.
    /// The setter's result can't be trusted either way: web/Electron shims
    /// report success without applying the edit, while Telegram applies it
    /// and reports a failure — and treating that as failed made the keystroke
    /// fallback correct the word a second time. Some apps apply it a moment
    /// later, so look once more after a short pause.
    private func axEditTook(_ applied: () -> Bool) -> Bool {
        if applied() { return true }
        usleep(30_000)
        return applied()
    }

    // AX entry points: resolve the focused element, then run the shared seam.
    @discardableResult
    private func axReplaceWordBeforeCaret(original: String,
                                          with converted: String,
                                          restoreLangPrefix: String,
                                          boundaryToInsert: UnicodeScalar?) -> Bool {
        guard let el = axFocusedElement(), axWritable(el) else { return false }
        return replaceWord(on: AXTextTarget(element: el),
                           original: original, converted: converted,
                           boundaryToInsert: boundaryToInsert,
                           restoreLangPrefix: restoreLangPrefix)
    }

    private func axCorrectLastWordInDocument(curLangPrefix: String, targetLangPrefix: String) -> Bool {
        guard let el = axFocusedElement(), axWritable(el) else { return false }
        return correctLastWord(on: AXTextTarget(element: el),
                               convert: { self.convert($0, from: curLangPrefix, to: targetLangPrefix) },
                               restoreLangPrefix: curLangPrefix)
    }

    // If AX fails at capture time, push a "blind" candidate so hotkey can still fix it.
    private func pushBlindAmbiguity(original: String, converted: String, targetLangPrefix: String, charsAfter: Int, typedMark: Int) {
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let cand = AmbiguousCandidate(
            element: nil, pid: pid, range: nil,
            original: original, converted: converted,
            before: "", after: "",
            when: CFAbsoluteTimeGetCurrent(),
            targetLangPrefix: targetLangPrefix,
            keystrokeOnly: true, wordsAhead: 0, charsAfter: charsAfter, typedMark: typedMark
        )
        ambiguityStack.append(cand)
        if ambiguityStack.count > ambiguityMax { _ = ambiguityStack.removeFirst() }
        dlog("[TIE] (blind) saved: “\(original)” → “\(converted)” — stack=\(ambiguityStack.count)")
    }

    // Save tie slightly after boundary so target app updates selection
    private func captureAmbiguityLater(original: String,
                                       converted: String,
                                       targetLangPrefix: String,
                                       charsAfter: Int,
                                       typedMark: Int,
                                       delay: Double = Timing.captureTie) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if self.isSynthesizing {
                self.captureAmbiguityLater(original: original,
                                           converted: converted,
                                           targetLangPrefix: targetLangPrefix,
                                           charsAfter: charsAfter,
                                           typedMark: typedMark,
                                           delay: delay)
            } else {
                self.captureAmbiguity(original: original,
                                      converted: converted,
                                      targetLangPrefix: targetLangPrefix,
                                      charsAfter: charsAfter,
                                      typedMark: typedMark)
            }
        }
    }

    /// Saves an ambiguous word with its place in the focused field. The word
    /// must sit right before the caret, past what was typed after it: the
    /// field's text can lag behind the keys (the Claude app), and searching
    /// back for the word then found an older copy of it on another line.
    private func captureAmbiguity(original: String, converted: String, targetLangPrefix: String, charsAfter: Int, typedMark: Int,
                                  attempt: Int = 1) {
        if let el = axFocusedElement(), let caret = axSelectedRange(el), caret.length == 0 {
            let coreLen = (original as NSString).length
            let typedSince = max(0, typedChars - typedMark)
            let expectedStart = caret.location - typedSince - charsAfter - coreLen
            // Look only right before the caret, allowing a character or two of
            // slack: the Claude app counts a line break differently in its
            // text than in its caret position.
            let readWord: (Int) -> String? = { start in
                start >= 0 ? self.axStringForRange(el, CFRange(location: start, length: coreLen)) : nil
            }
            if let wordStart = Self.wordStart(of: original, near: expectedStart, slack: 2, read: readWord) {
                let wordRange = CFRange(location: wordStart, length: coreLen)
                let beforeStart = max(0, wordStart - contextRadius)
                let before = axStringForRange(el, CFRange(location: beforeStart, length: wordStart - beforeStart)) ?? ""
                let after = axStringForRange(el, CFRange(location: wordStart + coreLen, length: contextRadius)) ?? ""
                let cand = AmbiguousCandidate(
                    element: el,
                    pid: axPID(el),
                    range: wordRange,
                    original: original,
                    converted: converted,
                    before: before,
                    after: after,
                    when: CFAbsoluteTimeGetCurrent(),
                    targetLangPrefix: targetLangPrefix,
                    keystrokeOnly: false,
                    wordsAhead: 0,
                    charsAfter: charsAfter,
                    typedMark: typedMark
                )
                ambiguityStack.append(cand)
                if ambiguityStack.count > ambiguityMax { _ = ambiguityStack.removeFirst() }
                dlog("[TIE] saved: “\(original)” → “\(converted)” at \(wordStart) — stack=\(ambiguityStack.count)")
                return
            }
            // The field hasn't caught up with the keys yet: look again shortly.
            // The Claude app can take a while to show a new line's text.
            if attempt < 12 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.captureAmbiguity(original: original, converted: converted, targetLangPrefix: targetLangPrefix,
                                          charsAfter: charsAfter, typedMark: typedMark, attempt: attempt + 1)
                }
                return
            }
            let lookStart = max(0, expectedStart - 4)
            let seen = axStringForRange(el, CFRange(location: lookStart, length: max(0, caret.location - lookStart))) ?? "nil"
            dlog("[TIE] “\(original)” not found before the caret at \(caret.location) (expected at \(expectedStart), text there “\(seen)”); saving it for keystrokes")
        }

        pushBlindAmbiguity(original: original, converted: converted, targetLangPrefix: targetLangPrefix, charsAfter: charsAfter, typedMark: typedMark)
    }

    // Apply most recent candidate; try AX (precise), else keystroke fallback
    private func applyMostRecentAmbiguityAndRestoreCaret() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.applyMostRecentAmbiguityAndRestoreCaret() }
            return
        }
        guard let cand = ambiguityStack.popLast() else { return }

        // If saved blindly, skip straight to keystroke fallback
        if cand.keystrokeOnly {
            fallbackNavigateAndReplace(cand)
            return
        }

        // Try AX path
        if let el = cand.element, axPID(el) == cand.pid, axWritable(el),
           let caretBefore = axSelectedRange(el),
           let full = axStringValue(el) {

            let ns = full as NSString
            guard let cr = cand.range else { fallbackNavigateAndReplace(cand); return }
            let initialRange = NSRange(location: cr.location, length: cr.length)
            guard let finalRange = relocateRange(initialRange, in: ns, expecting: cand.original,
                                                 before: cand.before, after: cand.after) else {
                fallbackNavigateAndReplace(cand); return
            }

            // Replace just the selected word (setting the whole value would
            // yank the caret to the start of the field). Some fields report
            // success yet keep the caret where it was (the Claude app): typing
            // over a selection that isn't there would add the word at the caret.
            let selected = axSetSelectedRange(el, finalRange) && axSelectedRange(el) == finalRange
            if !selected {
                let scope = axWriteScope(el)
                if axWritesIgnored.insert(scope).inserted {
                    dlog("[AX] selection not applied by pid \(scope.pid)\(scope.isWebContent ? " in web content" : ""); using keystrokes there from now on")
                }
                _ = axSetSelectedRange(el, caretBefore)
            }
            if selected {
                let convertedLen = (cand.converted as NSString).length
                let newCaret = adjustedCaret(caretBefore.location, afterReplacing: finalRange, withLength: convertedLen)
                isSynthesizing = true
                _ = AXTextTarget(element: el).replace(finalRange, with: cand.converted)
                let confirmed = axEditTook {
                    self.axStringForRange(el, CFRange(location: finalRange.location, length: convertedLen)) == cand.converted
                }
                if confirmed {
                    _ = axSetSelectedRange(el, NSRange(location: max(0, newCaret), length: 0))
                }
                isSynthesizing = false

                if confirmed {
                    let correctedRange = NSRange(location: finalRange.location, length: convertedLen)
                    rememberAXUndo(
                        element: el,
                        range: correctedRange,
                        original: cand.original,
                        corrected: cand.converted,
                        before: cand.before,
                        after: cand.after,
                        restoreLangPrefix: oppositeLanguagePrefix(cand.targetLangPrefix)
                    )
                    if let steps = keystrokeStepsBack(wordsAhead: 0, charsAfter: cand.charsAfter, typedMark: cand.typedMark) {
                        lastCorrectionUndo?.charsAfter = steps
                        lastCorrectionUndo?.typedMark = typedChars
                    }
                    playSwitchSound(); menuBar.updateStatusTitleAndColor()
                } else {
                    // The word is still selected — type over it (works where AX
                    // text mutation doesn't).
                    fallbackTypeOverSelection(el: el, text: cand.converted, restoreCaretTo: newCaret)
                }
                return
            }
        }

        // The field can be read but ignores edits (Claude, other Electron
        // apps): keystrokes do the edit, and the distance back to the word is
        // read from the field instead of counted from typing — so a word a
        // few words back is reached exactly, not only the one just typed.
        // Measured after a short wait: Chromium applies (and undoes) a
        // selection late, so right away the caret may not read as a caret.
        if cand.element != nil {
            fallbackNavigateAndReplace(cand, stepsBack: { [weak self] in
                guard let self else { return nil }
                // Counted from the keys typed since, if that's all that moved
                // the caret: exact even where the field's text and caret
                // count a line break differently (the Claude app).
                if !cand.caretMoved, let typed = self.typedStepsBack(cand) { return typed }
                return self.axStepsBackToWord(cand)
            })
            return
        }

        // AX path failed → keystroke fallback
        fallbackNavigateAndReplace(cand)
    }

    /// Characters typed between the end of a saved word and the caret.
    private func typedStepsBack(_ cand: AmbiguousCandidate) -> Int? {
        guard let mark = cand.typedMark else { return nil }
        let since = typedChars - mark
        guard since >= 0, cand.charsAfter + since <= 200 else { return nil }
        return cand.charsAfter + since
    }

    /// How many caret steps (characters as the arrow keys count them) lie
    /// between the end of a saved word and the caret, read from the focused
    /// field; nil unless that field is the word's own, the word is still
    /// there and the caret is a plain caret after it.
    private func axStepsBackToWord(_ cand: AmbiguousCandidate) -> Int? {
        guard let saved = cand.range else { dlog("[NAVREP] no saved range"); return nil }
        // The field that has focus now. Chromium (the Claude app) may hand out
        // a new object for the same field, so it needn't equal the saved one;
        // then the word must still be exactly where it was saved.
        guard let el = axFocusedElement(), axPID(el) == cand.pid else { dlog("[NAVREP] focus moved to another app"); return nil }
        let sameElement = cand.element.map { CFEqual($0, el) } ?? false
        guard let caret = axSelectedRange(el), caret.length == 0 else { dlog("[NAVREP] no plain caret in the field"); return nil }
        guard let full = axStringValue(el) else { dlog("[NAVREP] field text unreadable"); return nil }
        let ns = full as NSString
        let initial = NSRange(location: saved.location, length: saved.length)
        let word: NSRange?
        if sameElement {
            word = relocateRange(initial, in: ns, expecting: cand.original, before: cand.before, after: cand.after)
        } else {
            word = NSMaxRange(initial) <= ns.length && ns.substring(with: initial) == cand.original ? initial : nil
        }
        guard let word else { dlog("[NAVREP] word not found where it was saved (same element: \(sameElement))"); return nil }
        guard let steps = Self.caretSteps(from: NSMaxRange(word), to: caret.location, in: ns) else {
            dlog("[NAVREP] caret \(caret.location) not within reach after the word at \(word.location)")
            return nil
        }
        return steps
    }

    /// Where `word` starts, trying `expected` first and then up to `slack`
    /// positions to either side, nearest first; `read` gives the text of the
    /// word's length at a position.
    static func wordStart(of word: String, near expected: Int, slack: Int, read: (Int) -> String?) -> Int? {
        var candidates = [expected]
        if slack > 0 { for d in 1...slack { candidates += [expected - d, expected + d] } }
        return candidates.first { read($0) == word }
    }

    /// Arrow-key steps from `start` to `caret` (UTF-16 offsets): one per
    /// character, so an emoji or "é" counts once. Nil when the caret isn't
    /// after `start` or is too far away to walk back safely.
    static func caretSteps(from start: Int, to caret: Int, in text: NSString, limit: Int = 200) -> Int? {
        guard start <= caret, caret <= text.length else { return nil }
        let between = text.substring(with: NSRange(location: start, length: caret - start))
        // Fields count a line break differently in their text and in their
        // caret position (the Claude app): don't walk across one by the text.
        guard !between.contains(where: \.isNewline) else { return nil }
        let steps = between.count
        return steps <= limit ? steps : nil
    }

    /// Undo by locating the exact corrected string in the *currently* focused
    /// element and replacing it with the original. Works for blind undos too
    /// (no stored element/range), and matches the corrected text exactly — so a
    /// punctuation-leading correction like ",fu" is removed whole, not split
    /// into ",баг". Cleanly collapses the selection afterwards.
    private func axUndoByText(_ undo: CorrectionUndo) -> Bool {
        guard let el = axFocusedElement(), axWritable(el),
              let caret = axSelectedRange(el), caret.length == 0,
              let full = axStringValue(el) else { return false }
        // Stay in the field the correction happened in, when we know it.
        if undo.pid != 0, axPID(el) != undo.pid { return false }

        let ns = full as NSString
        let correctedLen = (undo.corrected as NSString).length
        guard correctedLen > 0, caret.location >= correctedLen, caret.location <= ns.length else { return false }

        // The (wordsAhead+1)-th last exact occurrence of the corrected text,
        // ending at or before the caret.
        var end = caret.location
        var range = NSRange(location: NSNotFound, length: 0)
        for _ in 0...max(0, undo.wordsAhead) {
            let found = ns.range(of: undo.corrected, options: .backwards, range: NSRange(location: 0, length: end))
            guard found.location != NSNotFound else { return false }
            range = found
            end = found.location
        }
        guard range.location != NSNotFound else { return false }

        let originalLen = (undo.original as NSString).length
        isSynthesizing = true
        _ = AXTextTarget(element: el).replace(range, with: undo.original)
        let confirmed = axEditTook {
            self.axStringForRange(el, CFRange(location: range.location, length: originalLen)) == undo.original
        }
        if confirmed {
            let newCaret = adjustedCaret(caret.location, afterReplacing: range, withLength: originalLen)
            _ = axSetSelectedRange(el, NSRange(location: max(0, newCaret), length: 0))
        } else {
            // Collapse any selection we created so it can't disrupt the next word.
            _ = axSetSelectedRange(el, NSRange(location: range.location + range.length, length: 0))
        }
        isSynthesizing = false

        guard confirmed else { return false }
        restoreLayoutAfterUndo(undo.restoreLangPrefix)
        return true
    }

    private func applyAXUndo(_ undo: CorrectionUndo) -> Bool {
        guard let el = undo.element, axPID(el) == undo.pid, axWritable(el),
              let caretBefore = axSelectedRange(el),
              let full = axStringValue(el),
              let cr = undo.range else {
            return false
        }

        let ns = full as NSString
        let initialRange = NSRange(location: cr.location, length: cr.length)
        guard let finalRange = relocateRange(initialRange, in: ns, expecting: undo.corrected,
                                             before: undo.before, after: undo.after) else {
            return false
        }

        guard axSetSelectedRange(el, finalRange) else { return false }
        // Replace just the selected word rather than rewriting the whole value,
        // which would yank the caret to the start of the field.
        let originalLen = (undo.original as NSString).length
        isSynthesizing = true
        _ = AXTextTarget(element: el).replace(finalRange, with: undo.original)
        let confirmed = axEditTook {
            self.axStringForRange(el, CFRange(location: finalRange.location, length: originalLen)) == undo.original
        }
        if confirmed {
            let newCaret = adjustedCaret(caretBefore.location, afterReplacing: finalRange, withLength: originalLen)
            _ = axSetSelectedRange(el, NSRange(location: max(0, newCaret), length: 0))
        }
        isSynthesizing = false

        guard confirmed else { return false }   // → keystroke fallback (fallbackNavigateAndUndo)
        restoreLayoutAfterUndo(undo.restoreLangPrefix)
        return true
    }

    private func fallbackTypeOverSelection(el: AXUIElement, text: String, restoreCaretTo pos: Int) {
        dlog("[FALLBACK typeover] start synth=\(isSynthesizing) curID=\(layoutManager.currentInputSourceID()) buffer=\(wordParser.buffer)")
        isSynthesizing = true
        typeUnicode(text)
        _ = axSetSelectedRange(el, NSRange(location: max(0, pos), length: 0))
        isSynthesizing = false
        dlog("[FALLBACK typeover] end synth=\(isSynthesizing) curID=\(layoutManager.currentInputSourceID()) buffer=\(wordParser.buffer)")
        playSwitchSound(); menuBar.updateStatusTitleAndColor()
    }

    private func restoreLayoutAfterUndo(_ languagePrefix: String) {
        let finish = {
            self.menuBar.updateStatusTitleAndColor()
            self.playSwitchSound()
        }

        guard let targetID = layoutID(forLanguagePrefix: languagePrefix) else {
            finish()
            return
        }
        ensureSwitch(to: targetID, done: finish)
    }

    private func fallbackNavigateAndUndo(_ undo: CorrectionUndo) {
        let cand = AmbiguousCandidate(
            element: nil,
            pid: undo.pid,
            range: nil,
            original: undo.corrected,
            converted: undo.original,
            before: undo.before,
            after: undo.after,
            when: CFAbsoluteTimeGetCurrent(),
            targetLangPrefix: undo.restoreLangPrefix,
            keystrokeOnly: true,
            wordsAhead: undo.wordsAhead,
            charsAfter: undo.charsAfter,
            typedMark: undo.typedMark
        )
        fallbackNavigateAndReplace(cand, recordUndo: false)
    }

    /// - Parameter stepsBack: the distance from the caret back to the end of
    ///   the word, when it is known better than from the keys typed since.
    private func fallbackNavigateAndReplace(_ cand: AmbiguousCandidate, recordUndo: Bool = true,
                                            stepsBack measuredSteps: (() -> Int?)? = nil) {
        #if DEBUG
        if isRunningUnitTests || testSimulationMode {
            if testSimulateAmbiguityOnTestText(cand), recordUndo {
                rememberBlindUndo(
                    original: cand.original,
                    corrected: cand.converted,
                    restoreLangPrefix: oppositeLanguagePrefix(cand.targetLangPrefix),
                    wordsAhead: cand.wordsAhead,
                    typedMark: typedChars
                )
            }
            return
        }
        #endif
        let steps: () -> Int? = measuredSteps ?? { [weak self] in
            self?.keystrokeStepsBack(wordsAhead: cand.wordsAhead, charsAfter: cand.charsAfter, typedMark: cand.typedMark)
        }
        // A field-measured distance is read once the caret has settled.
        guard measuredSteps != nil || steps() != nil else {
            dlog("[NAVREP] \(cand.original) is out of reach for keystrokes (words ahead \(cand.wordsAhead))")
            NSSound.beep()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.navReplace) { self.afterModifiersReleased {
            // Counted now: keys typed while we waited moved the caret too.
            guard let stepsBack = steps() else {
                self.dlog("[NAVREP] \(cand.original) went out of reach")
                // Keep it: pressing again retries this word rather than
                // reaching for an older one.
                if measuredSteps != nil, recordUndo { self.ambiguityStack.append(cand) }
                return NSSound.beep()
            }
            let mark = self.typedChars
            let curID = self.layoutManager.currentInputSourceID()
            let targetID = self.layoutID(forLanguagePrefix: cand.targetLangPrefix) ?? self.otherLayoutID()
            self.dlog("[NAVREP] start stepsBack=\(stepsBack) wordsAhead=\(cand.wordsAhead) synth=\(self.isSynthesizing) curID=\(curID) targetID=\(targetID) buffer=\(self.wordParser.buffer)")
            self.isSynthesizing = true

            // Counted from typing, only the word just typed is reachable (see
            // maxWordsBackKeystrokes); read from the field, a few words back.
            // Step back over what follows it, then erase it a character at a
            // time. Selecting it instead lets Word's smart cut / word selection
            // take the neighbouring space, and Pages mangled text typed over a
            // selection.
            for _ in 0..<stepsBack { self.tapKey(.leftArrow) }
            self.sendBackspace(times: cand.original.count)

            let typeIt = {
                self.dlog("[NAVREP] typing \(cand.converted) on \(self.layoutManager.currentInputSourceID())")
                self.typeUnicode(cand.converted)
                if recordUndo {
                    self.rememberBlindUndo(
                        original: cand.original,
                        corrected: cand.converted,
                        restoreLangPrefix: self.oppositeLanguagePrefix(cand.targetLangPrefix),
                        wordsAhead: cand.wordsAhead,
                        charsAfter: stepsBack,
                        typedMark: mark
                    )
                }
                // Return caret to where it was
                for _ in 0..<stepsBack { self.tapKey(.rightArrow) }
                self.playSwitchSound()
                self.menuBar.updateStatusTitleAndColor()
                self.isSynthesizing = false
            }
            // The word just typed sets the layout for what comes next. Words
            // typed after it were in the current layout: keep it. The text
            // goes in as Unicode, so it needs no switch — and switching away
            // and back left the Claude app on the other layout.
            if cand.wordsAhead > 0 {
                typeIt()
            } else {
                self.ensureSwitch(to: targetID, done: typeIt)
            }
        } }
    }
    // MARK: - Testing helpers
    /// Expose the internal word buffer for unit tests.
    func test_setWordBuffer(_ text: String) { wordParser.test_setBuffer(text) }
    func test_getWordBuffer() -> String { wordParser.test_getBuffer() }

}

extension AppCoordinator {
    /// Exposes the internal word buffer for testing.
    var testWordBuffer: String {
        get { wordParser.test_getBuffer() }
        set { wordParser.test_setBuffer(newValue) }
    }

    /// Wrapper to access the private `handleKeyEvent` in tests.
    func testHandleKeyEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        handleKeyEvent(event)
    }

    /// Allows tests to toggle synthesizing state.
    func testSetSynthesizing(_ value: Bool) { isSynthesizing = value }

    func testMarkSynthetic(_ event: CGEvent) {
        _ = markSynthetic(event)
    }

    /// Returns the number of events queued while synthesizing.
    func testQueuedEventsCount() -> Int {
        queuedEventsLock.lock(); defer { queuedEventsLock.unlock() }
        return queuedEvents.count
    }

    // Enable deterministic simulation mode for unit tests (no CGEvents posted).
    func testSetSimulationMode(_ on: Bool) { AppCoordinator._testSimulationMode = on }

    /// Expose conversion toggle state for tests.
    var testConversionOn: Bool { conversionOn }

    // Unicode-aware helper returning the range of the last word in `text`.
    // Supports Unicode letters including Cyrillic.
    private func lastWordRange(in text: some StringProtocol) -> Range<String.Index>? {
        guard !text.isEmpty else { return nil }
        let letters = CharacterSet.letters

        var end = text.endIndex
        var start = end

        // walk left skipping non-letters
        while start > text.startIndex {
            let p = text.index(before: start)
            if text[p].unicodeScalars.allSatisfy({ letters.contains($0) }) {
                break
            }
            start = p
        }
        end = start

        // walk left across letters
        while start > text.startIndex {
            let p = text.index(before: start)
            if text[p].unicodeScalars.allSatisfy({ letters.contains($0) }) {
                start = p
            } else {
                break
            }
        }

        return start < end ? start..<end : nil
    }

    // Simulate applying the ambiguity to the test text using Unicode-aware word bounds.
    private func testSimulateAmbiguityOnTestText(_ cand: AmbiguousCandidate) -> Bool {
        var searchEnd = testDocumentText.endIndex
        var targetRange: Range<String.Index>? = nil
        for _ in 0...cand.wordsAhead {
            guard let r = lastWordRange(in: testDocumentText[..<searchEnd]) else { return false }
            targetRange = r
            searchEnd = r.lowerBound
        }
        guard let range = targetRange else { return false }
        testDocumentText.replaceSubrange(range, with: cand.converted)
        return true
    }

    private func testSimulateUndoOnTestText(_ undo: CorrectionUndo) -> Bool {
        // Locate the (wordsAhead+1)-th last word to respect how far back the
        // correction is, then anchor on that word's END and extend left by the
        // corrected length. The corrected form may start with punctuation —
        // e.g. "баг" → ",fu" — which a plain word match would split, leaving the
        // original merely inserted (",fuбаг").
        var searchEnd = testDocumentText.endIndex
        var wordRange: Range<String.Index>? = nil
        for _ in 0...max(0, undo.wordsAhead) {
            guard let r = lastWordRange(in: testDocumentText[..<searchEnd]) else { return false }
            wordRange = r
            searchEnd = r.lowerBound
        }
        // It may also end with punctuation that came with the word ("дякую,").
        let tail = undo.corrected.reversed().prefix { !$0.isLetter }.count
        guard let wr = wordRange,
              let end = testDocumentText.index(wr.upperBound, offsetBy: tail, limitedBy: testDocumentText.endIndex),
              let start = testDocumentText.index(end, offsetBy: -undo.corrected.count,
                                                 limitedBy: testDocumentText.startIndex) else { return false }
        let range = start..<end
        guard String(testDocumentText[range]) == undo.corrected else { return false }
        testDocumentText.replaceSubrange(range, with: undo.original)
        return true
    }

    /// Seed an ambiguity candidate for tests.
    func testPushAmbiguity(original: String, converted: String, targetLangPrefix: String, wordsAhead: Int) {
        let cand = AmbiguousCandidate(
            element: nil, pid: 0, range: nil,
            original: original, converted: converted,
            before: "", after: "",
            when: CFAbsoluteTimeGetCurrent(),
            targetLangPrefix: targetLangPrefix,
            keystrokeOnly: true, wordsAhead: wordsAhead, typedMark: typedChars
        )
        ambiguityStack.append(cand)
    }

    /// Invoke hotkey application directly in tests.
    func testApplyMostRecentAmbiguityNow() {
        applyMostRecentAmbiguityAndRestoreCaret()
    }

    /// Apply the most recent ambiguity synchronously for deterministic tests.
    func testApplyMostRecentAmbiguitySynchronously() {
        guard !ambiguityStack.isEmpty else { return }
        let cand = ambiguityStack.removeLast()
        if isRunningUnitTests {
            if testSimulateAmbiguityOnTestText(cand) {
                rememberBlindUndo(
                    original: cand.original,
                    corrected: cand.converted,
                    restoreLangPrefix: oppositeLanguagePrefix(cand.targetLangPrefix),
                    wordsAhead: cand.wordsAhead,
                    typedMark: typedChars
                )
            }
            return
        }
        if testSimulationMode {
            if testSimulateAmbiguityOnTestText(cand) {
                rememberBlindUndo(
                    original: cand.original,
                    corrected: cand.converted,
                    restoreLangPrefix: oppositeLanguagePrefix(cand.targetLangPrefix),
                    wordsAhead: cand.wordsAhead,
                    typedMark: typedChars
                )
            }
            return
        }
        // Fallback to normal path
        fallbackNavigateAndReplace(cand)
    }

    func testUndoLastCorrectionSynchronously() {
        undoLastCorrection()
    }

    /// Seed a blind correction-undo for tests.
    func testRememberBlindUndo(original: String, corrected: String, restoreLangPrefix: String, wordsAhead: Int = 0) {
        rememberBlindUndo(original: original, corrected: corrected, restoreLangPrefix: restoreLangPrefix, wordsAhead: wordsAhead,
                          typedMark: typedChars)
    }

    func testCapturedText() -> String { testDocumentText }
}

// MARK: - EventTapControllerDelegate
extension AppCoordinator: EventTapControllerDelegate {
    func handle(event: CGEvent) -> Unmanaged<CGEvent>? {
        handleKeyEvent(event)
    }
}
