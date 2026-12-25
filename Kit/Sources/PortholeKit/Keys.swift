/// Key codes on the wire are Windows virtual keys for a US layout, whatever the computer runs.
public enum Key {
    public static let backspace: UInt8 = 0x08, tab: UInt8 = 0x09, enter: UInt8 = 0x0D, escape: UInt8 = 0x1B, space: UInt8 = 0x20
    public static let left: UInt8 = 0x25, up: UInt8 = 0x26, right: UInt8 = 0x27, down: UInt8 = 0x28

    /// The virtual key for a USB HID keyboard usage, which is how the headset reports a hardware keyboard.
    public static func virtual(usage: Int) -> UInt8? {
        switch usage {
        case 0x04...0x1D: UInt8(0x41 + usage - 0x04) // A to Z
        case 0x1E...0x26: UInt8(0x31 + usage - 0x1E) // 1 to 9
        case 0x27: 0x30
        case 0x3A...0x45: UInt8(0x70 + usage - 0x3A) // F1 to F12
        case 0x59...0x61: UInt8(0x61 + usage - 0x59) // Keypad 1 to 9
        case 0x68...0x73: UInt8(0x7C + usage - 0x68) // F13 to F24
        default: others[usage]
        }
    }

    private static let others: [Int: UInt8] = [
        0x28: enter, 0x29: escape, 0x2A: backspace, 0x2B: tab, 0x2C: space,
        0x2D: 0xBD, 0x2E: 0xBB, 0x2F: 0xDB, 0x30: 0xDD, 0x31: 0xDC, 0x33: 0xBA, 0x34: 0xDE, 0x35: 0xC0, 0x36: 0xBC, 0x37: 0xBE, 0x38: 0xBF,
        0x39: 0x14, 0x46: 0x2C, 0x47: 0x91, 0x48: 0x13, 0x49: 0x2D, 0x4A: 0x24, 0x4B: 0x21, 0x4C: 0x2E, 0x4D: 0x23, 0x4E: 0x22,
        0x4F: right, 0x50: left, 0x51: down, 0x52: up,
        0x53: 0x90, 0x54: 0x6F, 0x55: 0x6A, 0x56: 0x6D, 0x57: 0x6B, 0x58: enter, 0x62: 0x60, 0x63: 0x6E, 0x64: 0xE2, 0x65: 0x5D,
        0xE0: 0xA2, 0xE1: 0xA0, 0xE2: 0xA4, 0xE3: 0x5B, 0xE4: 0xA3, 0xE5: 0xA1, 0xE6: 0xA5, 0xE7: 0x5C,
    ]

    /// The key that types a character, for shortcuts and for computers without the helper.
    public static func stroke(for character: Character) -> (key: UInt8, shift: Bool)? {
        if character == "\n" { return (enter, false) }
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case 0x61...0x7A: return (ascii - 0x20, false)
        case 0x41...0x5A: return (ascii, true)
        case 0x30...0x39: return (ascii, false)
        case 0x20: return (space, false)
        case 0x09: return (tab, false)
        default:
            if let at = ")!@#$%^&*(".firstIndex(of: character) {
                return (0x30 + UInt8(")!@#$%^&*(".distance(from: ")!@#$%^&*(".startIndex, to: at)), true)
            }
            let plain = Array("-=[]\\;'`,./"), shifted = Array("_+{}|:\"~<>?")
            let keys: [UInt8] = [0xBD, 0xBB, 0xDB, 0xDD, 0xDC, 0xBA, 0xDE, 0xC0, 0xBC, 0xBE, 0xBF]
            if let at = plain.firstIndex(of: character) { return (keys[at], false) }
            if let at = shifted.firstIndex(of: character) { return (keys[at], true) }
            return nil
        }
    }
}

extension Modifiers {
    /// The keys to hold for these modifiers.
    public var keys: [UInt8] {
        [(Modifiers.super, 0x5B), (.control, 0xA2), (.alt, 0xA4), (.shift, 0xA0)].filter { contains($0.0) }.map { $0.1 }
    }
}
