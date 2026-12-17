import AppKit
import Foundation

// MARK: - Toolbar

extension NSToolbarItem.Identifier {
    static let video    = NSToolbarItem.Identifier("video")
    static let audio    = NSToolbarItem.Identifier("audio")
    static let audioMute = NSToolbarItem.Identifier("audioMute")
    static let serial   = NSToolbarItem.Identifier("serial")
    static let keyboard = NSToolbarItem.Identifier("keyboard")
    static let mouse    = NSToolbarItem.Identifier("mouse")
    static let screenshot = NSToolbarItem.Identifier("screenshot")
}

// MARK: - Helper Functions

func findSerialPorts() -> [String] {
    let fm = FileManager.default
    guard let devs = try? fm.contentsOfDirectory(atPath: "/dev") else { return [] }
    var seen = Set<String>()
    var ports = [String]()
    for prefix in ["cu.usbserial", "cu.usbmodem", "cu.usb"] {
        for d in devs where d.hasPrefix(prefix) {
            let path = "/dev/" + d
            if seen.insert(path).inserted { ports.append(path) }
        }
    }
    return ports
}
