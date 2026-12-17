import Foundation

class KeyboardHID {
    private var mods: UInt8 = 0
    private var keys = [UInt8]()
    private var buf: [UInt8] = [0,0,0,0,0,0,0,0]
    func keyDown(_ h: UInt8) -> [UInt8] {
        if let m = modBit(h) { mods |= m }
        else if !keys.contains(h) && keys.count < 6 { keys.append(h) }
        return report()
    }
    func keyUp(_ h: UInt8) -> [UInt8] {
        if let m = modBit(h) { mods &= ~m }
        else { keys.removeAll { $0 == h } }
        return report()
    }
    func releaseAll() -> [UInt8] { mods = 0; keys.removeAll(); return report() }
    private func report() -> [UInt8] {
        buf[0] = mods; buf[1] = 0
        for i in 0..<6 { buf[2+i] = i < keys.count ? keys[i] : 0 }
        return buf
    }
    private func modBit(_ h: UInt8) -> UInt8? {
        switch h {
        case 0xE0: return 0x01; case 0xE1: return 0x02
        case 0xE2: return 0x04; case 0xE3: return 0x08
        case 0xE4: return 0x10; case 0xE5: return 0x20
        case 0xE6: return 0x40; case 0xE7: return 0x80
        default: return nil
        }
    }
}

class MouseHID {
    var buttons: UInt8 = 0
    private var absReport: [UInt8] = [0x02, 0, 0, 0, 0, 0, 0]
    private var relReport: [UInt8] = [0x01, 0, 0, 0, 0]
    func buttonDown(_ b: Int) { buttons |= bit(b) }
    func buttonUp(_ b: Int) { buttons &= ~bit(b) }
    func build(nx: Double, ny: Double, scroll: Int = 0) -> [UInt8] {
        let x = UInt16(clamping: Int(max(0,min(1,nx))*4095))
        let y = UInt16(clamping: Int(max(0,min(1,ny))*4095))
        absReport[1] = buttons
        absReport[2] = UInt8(x&0xFF); absReport[3] = UInt8(x>>8)
        absReport[4] = UInt8(y&0xFF); absReport[5] = UInt8(y>>8)
        absReport[6] = UInt8(bitPattern: Int8(clamping: max(-127,min(127,scroll))))
        return absReport
    }
    func buildRelative(dx: Int, dy: Int, scroll: Int = 0) -> [UInt8] {
        relReport[1] = buttons
        relReport[2] = UInt8(bitPattern: Int8(clamping: dx))
        relReport[3] = UInt8(bitPattern: Int8(clamping: dy))
        relReport[4] = UInt8(bitPattern: Int8(clamping: scroll))
        return relReport
    }
    func reset() -> [UInt8] { buttons = 0; return build(nx:0,ny:0) }
    private func bit(_ b: Int) -> UInt8 {
        switch b {
        case 0: return 0x01; case 1: return 0x02; case 2: return 0x04
        case 3: return 0x08; case 4: return 0x10; default: return 0
        }
    }
}

// macOS virtual keycode → USB HID usage ID (flat array, index = keycode)
// Keycodes verified against Carbon/HIToolbox kVK constants
let macToHID: [UInt8] = {
    var t = [UInt8](repeating: 0, count: 128)
    // Letters – left hand
    t[0x00]=0x04; t[0x01]=0x16; t[0x02]=0x07; t[0x03]=0x09; t[0x04]=0x0B // a s d f h
    t[0x05]=0x0A; t[0x06]=0x1D; t[0x07]=0x1B; t[0x08]=0x06; t[0x09]=0x19 // g z x c v
    t[0x0B]=0x05; t[0x0C]=0x14; t[0x0D]=0x1A; t[0x0E]=0x08; t[0x0F]=0x15 // b q w e r
    t[0x10]=0x1C; t[0x11]=0x17                                             // y t
    // Letters – right hand
    t[0x20]=0x18; t[0x22]=0x0C; t[0x1F]=0x12; t[0x23]=0x13               // u i o p
    t[0x26]=0x0D; t[0x28]=0x0E; t[0x25]=0x0F                               // j k l
    t[0x2D]=0x11; t[0x2E]=0x10                                             // n m
    // Numbers
    t[0x12]=0x1E; t[0x13]=0x1F; t[0x14]=0x20; t[0x15]=0x21               // 1 2 3 4
    t[0x17]=0x22; t[0x16]=0x23                                             // 5 6
    t[0x1A]=0x24; t[0x1C]=0x25; t[0x19]=0x26; t[0x1D]=0x27               // 7 8 9 0
    // Punctuation
    t[0x1B]=0x2D; t[0x18]=0x2E                                             // - =
    t[0x21]=0x2F; t[0x1E]=0x30; t[0x2A]=0x31                               // [ ] backslash
    t[0x29]=0x33; t[0x27]=0x34; t[0x32]=0x35                               // ; ' `
    t[0x2B]=0x36; t[0x2F]=0x37; t[0x2C]=0x38                               // , . /
    // Special keys
    t[0x24]=0x28; t[0x30]=0x2B; t[0x31]=0x2C; t[0x33]=0x2A               // Return Tab Space Backspace
    t[0x35]=0x29; t[0x39]=0x39                                             // Escape CapsLock
    // Modifiers
    t[0x37]=0xE3; t[0x36]=0xE7; t[0x38]=0xE1; t[0x3C]=0xE5               // LCmd RCmd LShift RShift
    t[0x3A]=0xE2; t[0x3D]=0xE6; t[0x3B]=0xE0; t[0x3E]=0xE4               // LOpt ROpt LCtrl RCtrl
    // Function keys
    t[0x7A]=0x3A; t[0x78]=0x3B; t[0x63]=0x3C; t[0x76]=0x3D               // F1-F4
    t[0x60]=0x3E; t[0x61]=0x3F; t[0x62]=0x40; t[0x64]=0x41               // F5-F8
    t[0x65]=0x42; t[0x6D]=0x43; t[0x67]=0x44; t[0x6F]=0x45               // F9-F12
    t[0x69]=0x68; t[0x6B]=0x69; t[0x71]=0x6A; t[0x6A]=0x6B               // F13-F16
    t[0x40]=0x6C; t[0x4F]=0x6D; t[0x50]=0x6E; t[0x5A]=0x6F               // F17-F20
    t[0x0A]=0x64                                                        // ISO Section (non-US \)
    t[0x47]=0x53                                                        // KP Clear
    // Navigation
    t[0x72]=0x49; t[0x73]=0x4A; t[0x74]=0x4B; t[0x75]=0x4C               // Insert Home PgUp FwdDel
    t[0x77]=0x4D; t[0x79]=0x4E                                             // End PgDn
    // Arrow keys
    t[0x7B]=0x50; t[0x7C]=0x4F; t[0x7D]=0x51; t[0x7E]=0x52               // ← → ↓ ↑
    // Keypad
    t[0x52]=0x62; t[0x53]=0x59; t[0x54]=0x5A; t[0x55]=0x5B               // KP 0 1 2 3
    t[0x56]=0x5C; t[0x57]=0x5D; t[0x58]=0x5E; t[0x59]=0x5F               // KP 4 5 6 7
    t[0x5B]=0x60; t[0x5C]=0x61; t[0x41]=0x63                               // KP 8 9 .
    t[0x4B]=0x54; t[0x43]=0x55; t[0x4E]=0x56; t[0x45]=0x57               // KP / * - +
    t[0x4C]=0x58; t[0x51]=0x67                                             // KP Enter KP =
    return t
}()

func hidForKey(_ keyCode: UInt16) -> UInt8? {
    let k = Int(keyCode)
    guard k < macToHID.count else { return nil }
    let h = macToHID[k]
    return h != 0 ? h : nil
}

// Swap CTRL ↔ GUI (Cmd/Win) HID codes when the user has opted into "use client
// system keys" — pressing Mac CMD then sends Ctrl to the remote, which is what
// most Windows/Linux apps expect for cut/copy/paste/save shortcuts.
func remapModifierForClientKeys(_ h: UInt8) -> UInt8 {
    guard Config.useClientSystemKeys else { return h }
    switch h {
    case 0xE0: return 0xE3   // L_Ctrl  → L_GUI
    case 0xE3: return 0xE0   // L_GUI   → L_Ctrl
    case 0xE4: return 0xE7   // R_Ctrl  → R_GUI
    case 0xE7: return 0xE4   // R_GUI   → R_Ctrl
    default:   return h
    }
}

// ASCII character → (HID keycode, needsShift) for paste-as-typing
let asciiToHID: [Character: (UInt8, Bool)] = [
    "a":(0x04,false), "b":(0x05,false), "c":(0x06,false), "d":(0x07,false),
    "e":(0x08,false), "f":(0x09,false), "g":(0x0A,false), "h":(0x0B,false),
    "i":(0x0C,false), "j":(0x0D,false), "k":(0x0E,false), "l":(0x0F,false),
    "m":(0x10,false), "n":(0x11,false), "o":(0x12,false), "p":(0x13,false),
    "q":(0x14,false), "r":(0x15,false), "s":(0x16,false), "t":(0x17,false),
    "u":(0x18,false), "v":(0x19,false), "w":(0x1A,false), "x":(0x1B,false),
    "y":(0x1C,false), "z":(0x1D,false),
    "A":(0x04,true), "B":(0x05,true), "C":(0x06,true), "D":(0x07,true),
    "E":(0x08,true), "F":(0x09,true), "G":(0x0A,true), "H":(0x0B,true),
    "I":(0x0C,true), "J":(0x0D,true), "K":(0x0E,true), "L":(0x0F,true),
    "M":(0x10,true), "N":(0x11,true), "O":(0x12,true), "P":(0x13,true),
    "Q":(0x14,true), "R":(0x15,true), "S":(0x16,true), "T":(0x17,true),
    "U":(0x18,true), "V":(0x19,true), "W":(0x1A,true), "X":(0x1B,true),
    "Y":(0x1C,true), "Z":(0x1D,true),
    "1":(0x1E,false), "2":(0x1F,false), "3":(0x20,false), "4":(0x21,false),
    "5":(0x22,false), "6":(0x23,false), "7":(0x24,false), "8":(0x25,false),
    "9":(0x26,false), "0":(0x27,false),
    "!":(0x1E,true), "@":(0x1F,true), "#":(0x20,true), "$":(0x21,true),
    "%":(0x22,true), "^":(0x23,true), "&":(0x24,true), "*":(0x25,true),
    "(":(0x26,true), ")":(0x27,true),
    " ":(0x2C,false),
    "-":(0x2D,false), "=":(0x2E,false), "[":(0x2F,false), "]":(0x30,false),
    "\\":(0x31,false), ";":(0x33,false), "'":(0x34,false), "`":(0x35,false),
    ",":(0x36,false), ".":(0x37,false), "/":(0x38,false),
    "_":(0x2D,true), "+":(0x2E,true), "{":(0x2F,true), "}":(0x30,true),
    "|":(0x31,true), ":":(0x33,true), "\"":(0x34,true), "~":(0x35,true),
    "<":(0x36,true), ">":(0x37,true), "?":(0x38,true),
]
