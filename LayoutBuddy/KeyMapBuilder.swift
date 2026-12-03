import Carbon
import Foundation

/// Reads a `KeyboardLayoutConverter.KeyMap` from the user's installed
/// layouts, so conversion follows the keys they actually type on — the stock
/// "Ukrainian" and "Ukrainian-PC" layouts put `ґ`, the apostrophe and most
/// shifted punctuation on different keys.
enum KeyMapBuilder {
    /// Virtual key codes of the character keys of an ANSI/ISO keyboard: the
    /// letter, digit and punctuation keys, without Return, Tab, Space and the
    /// ISO-only section key.
    private static let characterKeys: [UInt16] = Array(0...50).filter { ![10, 36, 48, 49].contains($0) }

    /// - Returns: nil when either layout can't be read (e.g. an input method
    ///   rather than a keyboard layout).
    static func keyMap(latinLayoutID: String, cyrillicLayoutID: String) -> KeyboardLayoutConverter.KeyMap? {
        guard let latin = layoutData(latinLayoutID), let cyrillic = layoutData(cyrillicLayoutID) else { return nil }
        var unshifted: [(latin: Character, cyrillic: Character)] = []
        var shifted: [(latin: Character, cyrillic: Character)] = []
        for code in characterKeys {
            if let l = character(latin, code, shift: false), let c = character(cyrillic, code, shift: false) {
                unshifted.append((l, c))
            }
            if let l = character(latin, code, shift: true), let c = character(cyrillic, code, shift: true) {
                shifted.append((l, c))
            }
        }
        return KeyboardLayoutConverter.KeyMap(pairs: unshifted + shifted, unshiftedCount: unshifted.count)
    }

    private static func layoutData(_ id: String) -> Data? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
              let source = sources.first,
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    }

    /// The single character `code` types in the layout, ignoring dead keys.
    private static func character(_ layoutData: Data, _ code: UInt16, shift: Bool) -> Character? {
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = layoutData.withUnsafeBytes { buffer -> OSStatus in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
            return UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown),
                                  shift ? UInt32(shiftKey >> 8) : 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                                  chars.count, &length, &chars)
        }
        guard status == noErr, length == 1 else { return nil }
        let string = String(utf16CodeUnits: chars, count: length)
        return string.count == 1 ? string.first : nil
    }
}
