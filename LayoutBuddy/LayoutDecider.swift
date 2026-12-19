import Foundation

/// Decides whether a just-typed word was typed in the wrong keyboard layout.
/// Pure and in-process (lexicon lookups + character-trigram scores), so it is
/// cheap enough to run inside the event tap and fully unit-testable.
struct LayoutDecider {
    typealias Script = KeyboardLayoutConverter.Script

    enum Decision: Equatable {
        /// Leave the word as typed.
        case keep
        /// The word was clearly typed in the wrong layout; replace it.
        case convert(String)
        /// Both readings are plausible: leave it, but let the hotkey fix it.
        case ambiguous(String)
        /// Right layout, but Shift was held a letter too long ("ПЕрших"):
        /// replace with this spelling and keep the layout.
        case fixCase(String)

        /// Whether acting on it edits the word right away.
        var replacesWord: Bool {
            switch self {
            case .convert, .fixCase: return true
            case .keep, .ambiguous: return false
            }
        }
    }

    var english: LanguageModel = .english
    var ukrainian: LanguageModel = .ukrainian
    /// The user's own word lists, which count as known words.
    var isUserWord: (String, Script) -> Bool = { _, _ in false }
    /// The user's always-convert list: a word typed in the wrong layout that
    /// converts into one of these is converted, whatever the statistics say.
    var isAlwaysConverted: (String) -> Bool = { _ in false }
    /// Whether to fix two capitals at the start of a word (a Settings toggle).
    var fixesTwoInitialCapitals: () -> Bool = { true }
    /// How much more language-like (mean log-probability per letter) the
    /// converted word must be before an unknown word is converted. Calibrated
    /// with `ReplayCorpusTests`: at 1.0, 0.02% of correctly typed unseen words
    /// get changed and ~6% of mistyped ones are missed; 0.5 starts changing
    /// jargon like "lgtm".
    var minimumGain: Double = 1.0

    /// Keys that type punctuation on the Latin layout but frequent letters
    /// (х ї ж б ю) on the Ukrainian one. Inside a Latin word they can't be
    /// English, so the word converts outright. The backtick and backslash
    /// (ґ and the apostrophe on Ukrainian-PC) also belong to the word but are
    /// left to the usual checks: they turn up in code and Markdown.
    private static func isUkrainianLetterKey(_ c: Character) -> Bool {
        "[];,.".contains(c) && KeyboardLayoutConverter.isLatinLetterKey(c)
    }
    private static let trailingPunctuation = Set<Character>(".,;")
    private static let contractionSuffixes: Set<String> = ["'s", "'t", "'re", "'ve", "'ll", "'d", "'m"]
    private static let singleLetterWords: [Script: Set<String>] = [
        .latin: ["a", "i"],
        .cyrillic: ["а", "б", "в", "є", "ж", "з", "і", "й", "о", "у", "я"],
    ]

    /// Decides a whole typed token. Trailing "." "," ";" are ambiguous on the
    /// Latin layout: punctuation, or the letters ю б ж typed in the wrong
    /// layout ("lzre." is "дякую"). Prefer the letter reading when it yields a
    /// known word; otherwise treat them as punctuation and decide the core.
    func decide(token: String, typedIn source: Script) -> (core: String, trailing: String, decision: Decision) {
        // A word the user keeps as typed (e.g. learned from an undo) is judged whole.
        if isUserWord(token, source) { return (token, "", decide(token, typedIn: source)) }
        let core = String(token.reversed().drop(while: Self.trailingPunctuation.contains).reversed())
        let trailing = String(token.dropFirst(core.count))
        if !trailing.isEmpty, !core.isEmpty, source == .latin {
            let whole = decide(token, typedIn: source)
            if case .convert(let converted) = whole, knows(converted, in: .cyrillic) {
                return (token, "", whole)
            }
        }
        return (core, trailing, decide(core, typedIn: source))
    }

    /// "<jylfhtyrj" is "Бондаренко": Shift with a key that is punctuation on
    /// the Latin layout types a capital letter on the Ukrainian one
    /// (< > { } : " ~ are Б Ю Х Ї Ж Є Ґ). Typed right before a word that
    /// was typed in the wrong layout, it is that capital, not punctuation.
    /// Nil when that reading doesn't apply: the key then stays as typed
    /// ("\"hello" keeps its quote).
    func decide(token: String, afterShiftedKey key: Character, typedIn source: Script) -> (core: String, trailing: String, decision: Decision)? {
        guard source == .latin, !key.isLetter, let first = token.first, first.isLetter, first.isLowercase,
              case let capital = KeyboardLayoutConverter.convert(String(key), from: .latin, to: .cyrillic),
              capital.count == 1, let letter = capital.first, letter.isLetter, letter.isUppercase else { return nil }
        let whole = String(key) + token
        // Undone before: the key was meant as typed.
        if isUserWord(whole, source) { return (whole, "", .keep) }
        let (core, trailing, decision) = decide(token: token, typedIn: source)
        switch decision {
        case .convert(let converted):
            return (String(key) + core, trailing, .convert(capital + converted))
        case .ambiguous(let converted) where knows(capital + converted, in: .cyrillic):
            return (String(key) + core, trailing, .convert(capital + converted))
        case .keep, .ambiguous, .fixCase:
            let converted = KeyboardLayoutConverter.convert(core, from: .latin, to: .cyrillic)
            guard converted != core, knows(capital + converted, in: .cyrillic) else { return nil }
            return (String(key) + core, trailing, .convert(capital + converted))
        }
    }

    /// - Parameters:
    ///   - word: the typed word, trailing punctuation already removed.
    ///   - source: the script it was typed in.
    func decide(_ word: String, typedIn source: Script) -> Decision {
        // "ПЕрших" / "GHbdsn": decide on the intended spelling. If the layout
        // was right, only the capitals need fixing — whether or not the word
        // is in our word lists, which miss plenty of forms ("ЛІтер"). Names
        // spelled that way on purpose ("OAuth", "CMake", "MBps") and the
        // user's own words (learned from an undo) stay as typed.
        if fixesTwoInitialCapitals(), !isUserWord(word, source), !Self.isMeantWithTwoCapitals(word),
           let fixed = Self.fixingTwoInitialCapitals(word) {
            if case .convert(let converted) = layoutDecision(fixed, typedIn: source) { return .convert(converted) }
            return .fixCase(fixed)
        }
        return layoutDecision(word, typedIn: source)
    }

    /// Names whose first two capitals are their real spelling. The trailing
    /// punctuation is already removed; a plural or possessive is matched too.
    static let meantWithTwoCapitals: Set<String> = [
        "OAuth", "CMake", "VMware", "IPython", "IPsec", "DBus", "MBps", "GBps", "KBps", "TBps",
        "JUnit", "NUnit", "XUnit", "JRuby", "CLion",
    ]

    static func isMeantWithTwoCapitals(_ word: String) -> Bool {
        if meantWithTwoCapitals.contains(word) { return true }
        for suffix in ["s", "'s", "’s"] where word.hasSuffix(suffix) {
            if meantWithTwoCapitals.contains(String(word.dropLast(suffix.count))) { return true }
        }
        return false
    }

    /// "ПЕрших" → "Перших": the first two letters capital and at least two
    /// lowercase letters after them, so "IDs", "PCs" and "URLs" stay as typed.
    static func fixingTwoInitialCapitals(_ word: String) -> String? {
        let chars = Array(word)
        guard chars.count >= 4, chars[0].isLetter, chars[0].isUppercase, chars[1].isLetter, chars[1].isUppercase else { return nil }
        let rest = chars.dropFirst(2)
        guard !rest.contains(where: \.isUppercase), rest.filter(\.isLowercase).count >= 2 else { return nil }
        return String(chars[0]) + chars[1].lowercased() + String(rest)
    }

    private func layoutDecision(_ word: String, typedIn source: Script) -> Decision {
        let target: Script = source == .latin ? .cyrillic : .latin
        let converted = KeyboardLayoutConverter.convert(word, from: source, to: target)
        guard !word.isEmpty, !converted.isEmpty, converted != word else { return .keep }

        // The user's always-convert list ("сдфгву" → "claude"), unless they
        // undid it and the typed word was learned as meant.
        if !isUserWord(word, source), Self.isOnList(converted, isAlwaysConverted) { return .convert(converted) }

        // getValue, iPhone, McDonald: identifiers and brands, not layout slips.
        if hasInnerCapital(word) { return .keep }

        // The user's own words win over every rule below.
        if isUserWord(word, source) { return knows(converted, in: target) ? .ambiguous(converted) : .keep }

        if source == .latin, word.contains(where: Self.isUkrainianLetterKey) {
            // Punctuation inside a Latin word rules out English — but domains,
            // file names and code ("gmail.com", "e.g", "arr[i]") aren't
            // Ukrainian either. Convert only to something that reads as one.
            guard converted.unicodeScalars.allSatisfy(Self.isCyrillicLetterOrApostrophe) else { return .keep }
            if knows(converted, in: target) { return .convert(converted) }
            return gain(word, from: source, to: converted, in: target) >= minimumGain ? .convert(converted) : .keep
        }

        switch (knows(word, in: source), knows(converted, in: target)) {
        case (true, true):
            return .ambiguous(converted)
        case (true, false):
            return .keep
        case (false, true):
            // A lone capital ("Plan B") is too often a label to change silently.
            if word.count == 1, word.first?.isUppercase == true { return .ambiguous(converted) }
            // An unknown but natural-looking word that happens to convert into
            // a rare lexicon entry ("legs" → "дупі") is a coincidence, not a slip.
            if word.count > 1, gain(word, from: source, to: converted, in: target) < 0 { return .ambiguous(converted) }
            return .convert(converted)
        case (false, false):
            // Too short, or an acronym: letter statistics aren't reliable here.
            guard word.count >= 3, !isAllCaps(word) else { return .keep }
            // Three letters carry little evidence ("лук" ⇄ "ker"): demand more.
            let required = word.count == 3 ? 2 * minimumGain : minimumGain
            return gain(word, from: source, to: converted, in: target) >= required ? .convert(converted) : .keep
        }
    }

    /// Per-letter log-probability advantage of the converted reading.
    func gain(_ word: String, from source: Script, to converted: String, in target: Script) -> Double {
        model(for: target).characterScore(of: converted) - model(for: source).characterScore(of: word)
    }

    // MARK: - Helpers

    /// `converted` is on the list, alone or followed by punctuation keys
    /// typed with it ("сдфгвую" → "claude.").
    private static func isOnList(_ converted: String, _ contains: (String) -> Bool) -> Bool {
        if contains(converted) { return true }
        let core = String(converted.reversed().drop(while: { !$0.isLetter && !$0.isNumber }).reversed())
        return !core.isEmpty && core != converted && contains(core)
    }

    private func model(for script: Script) -> LanguageModel {
        script == .latin ? english : ukrainian
    }

    private func knows(_ word: String, in script: Script) -> Bool {
        if isUserWord(word, script) { return true }
        let lower = word.lowercased()
        if lower.count == 1 { return Self.singleLetterWords[script]?.contains(lower) ?? false }
        let model = model(for: script)
        if model.contains(lower) { return true }
        // The lexicon splits "don't" into "don" + "'t".
        if script == .latin, let apostrophe = lower.firstIndex(of: "'") {
            return Self.contractionSuffixes.contains(String(lower[apostrophe...]))
                && model.contains(String(lower[..<apostrophe]))
        }
        return false
    }

    private func hasInnerCapital(_ word: String) -> Bool {
        word.dropFirst().contains(where: \.isUppercase) && !isAllCaps(word)
    }

    private func isAllCaps(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    private static func isCyrillicLetterOrApostrophe(_ s: UnicodeScalar) -> Bool {
        (0x0400...0x04FF).contains(s.value) || "ʼ’'".unicodeScalars.contains(s)
    }
}
