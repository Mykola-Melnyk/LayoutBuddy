import Foundation

/// Maps text typed on one keyboard layout to the characters the same physical
/// keys would produce on another layout — used to repair text that was typed
/// with the wrong layout active.
enum KeyboardLayoutConverter {

    /// A keyboard layout we can convert between, identified by its
    /// spell-checker / input-source language prefix.
    enum Script {
        case latin      // "en"
        case cyrillic   // "uk"

        init?(languagePrefix: String) {
            switch languagePrefix {
            case "en": self = .latin
            case "uk": self = .cyrillic
            default:   return nil
            }
        }

        var languagePrefix: String { self == .latin ? "en" : "uk" }
    }

    /// Which character each physical key types in the Latin and in the
    /// Cyrillic layout — both shift levels — as two lookup tables.
    struct KeyMap {
        let latinToCyrillic: [Character: Character]
        let cyrillicToLatin: [Character: Character]
        /// Latin punctuation keys that type a Ukrainian letter (or the word
        /// apostrophe) in the Cyrillic layout — `[ ] ; ' , . \` and the
        /// backtick on Ukrainian-PC. Typed in the Latin layout, they belong to
        /// the word.
        /// Only the unshifted level counts: shifted ones (`" : < > { }`) are
        /// far too common as real punctuation around English words.
        let latinLetterKeys: Set<Character>

        /// - Parameters:
        ///   - pairs: (Latin, Cyrillic) characters of the same key and shift
        ///     level; the first pair for a character wins.
        ///   - unshiftedCount: how many leading pairs are the unshifted level.
        init(pairs: [(latin: Character, cyrillic: Character)], unshiftedCount: Int) {
            var toCyrillic: [Character: Character] = [:], toLatin: [Character: Character] = [:]
            var letterKeys = Set<Character>()
            for (i, pair) in pairs.enumerated() where pair.latin != pair.cyrillic {
                if toCyrillic[pair.latin] == nil { toCyrillic[pair.latin] = pair.cyrillic }
                if toLatin[pair.cyrillic] == nil { toLatin[pair.cyrillic] = pair.latin }
                if i < unshiftedCount, !pair.latin.isLetter,
                   pair.cyrillic.isLetter || KeyMap.apostrophes.contains(pair.cyrillic) {
                    letterKeys.insert(pair.latin)
                }
            }
            // The typographic apostrophe inside Ukrainian words ("п’ять") goes
            // back to whichever key types the layout's own apostrophe.
            if let apostropheKey = KeyMap.apostrophes.lazy.compactMap({ toLatin[$0] }).first {
                for a in KeyMap.apostrophes where toLatin[a] == nil { toLatin[a] = apostropheKey }
            }
            latinToCyrillic = toCyrillic
            cyrillicToLatin = toLatin
            latinLetterKeys = letterKeys
        }

        static let apostrophes: [Character] = ["ʼ", "’"]

        /// macOS "Ukrainian-PC" next to "ABC", as read from the installed
        /// layouts (`ґ` on `` ` ``, the apostrophe `ʼ` on `\`).
        static let ukrainianPC: KeyMap = {
            let latin = Array("qwertyuiop[]asdfghjkl;'zxcvbnm,./`\\")
            let cyrillic = Array("йцукенгшщзхїфівапролджєячсмитьбю.ґʼ")
            let shiftedLatin = Array("QWERTYUIOP{}ASDFGHJKL:\"ZXCVBNM<>?~|@#$^&")
            let shiftedCyrillic = Array("ЙЦУКЕНГШЩЗХЇФІВАПРОЛДЖЄЯЧСМИТЬБЮ,Ґ₴\"№;:?")
            return KeyMap(pairs: Array(zip(latin, cyrillic)) + Array(zip(shiftedLatin, shiftedCyrillic)),
                          unshiftedCount: latin.count)
        }()
    }

    /// The map in use: Ukrainian-PC until the app reads the user's own
    /// layouts (`KeyMapBuilder`). Read and replaced on the main thread only.
    static var current = KeyMap.ukrainianPC

    /// Converts each character to the one the same key types in the other
    /// layout; characters the map doesn't know are kept.
    static func convert(_ word: String, from source: Script, to destination: Script) -> String {
        guard source != destination else { return word }
        let table = source == .latin ? current.latinToCyrillic : current.cyrillicToLatin
        return String(word.map { table[$0] ?? $0 })
    }

    /// Convenience overload for call sites that thread spell-checker language
    /// codes ("en"/"uk"). Returns the word unchanged for unsupported pairs.
    static func convert(_ word: String, from sourceLanguage: String, to destinationLanguage: String) -> String {
        guard let from = Script(languagePrefix: sourceLanguage),
              let to = Script(languagePrefix: destinationLanguage) else { return word }
        return convert(word, from: from, to: to)
    }

    /// Flips a whole selection typed in the wrong layout. The script with more
    /// letters is taken as the one it was typed in, and every character —
    /// punctuation too — becomes what its key types in the other layout, so
    /// flipping twice gives the original back. Nil when there are no letters.
    static func flipLayout(of text: String) -> (text: String, from: Script, to: Script)? {
        var latin = 0, cyrillic = 0
        for s in text.unicodeScalars {
            if (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value) { latin += 1 }
            else if (0x0400...0x04FF).contains(s.value) { cyrillic += 1 }
        }
        guard latin + cyrillic > 0 else { return nil }
        let from: Script = cyrillic > latin ? .cyrillic : .latin
        let to: Script = from == .latin ? .cyrillic : .latin
        return (convert(text, from: from, to: to), from, to)
    }

    /// Whether a Latin punctuation key types a Ukrainian letter (see `KeyMap`).
    static func isLatinLetterKey(_ character: Character) -> Bool {
        current.latinLetterKeys.contains(character)
    }
}
