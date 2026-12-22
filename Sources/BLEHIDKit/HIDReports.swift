import Foundation

/// HID-over-GATT report identifiers. iOS 16 only supports relative pointer
/// reports (absolute pointer support arrived in iOS 18), so only the primary
/// keyboard + relative mouse + consumer reports are published.
///
/// Report map byte layout follows the Bluetooth HID Over GATT Profile
/// (HOGP) examples; the same descriptor structure is used by other
/// open-source iOS BLE HID bridges.
enum HIDReportID: UInt8 {
    case keyboard = 1
    case relativeMouse = 3
    case consumer = 4
}

enum HIDReportMap {
    static let primaryReports: [HIDReportID] = [.keyboard, .relativeMouse, .consumer]

    static func descriptor(for reports: [HIDReportID]) -> [UInt8] {
        reports.flatMap { id -> [UInt8] in
            switch id {
            case .keyboard: return keyboard
            case .relativeMouse: return relativeMouse
            case .consumer: return consumer
            }
        }
    }

    // 8-byte input: modifiers, reserved, 6 keycodes. 1-byte LED output.
    static let keyboard: [UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
        0x85, HIDReportID.keyboard.rawValue,
        0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,
        0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
        0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65,
        0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
        0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
        0x95, 0x01, 0x75, 0x03, 0x91, 0x01,
        0xC0,
    ]

    // 4-byte input: buttons, dX, dY, wheel (signed bytes in -127...127).
    static let relativeMouse: [UInt8] = [
        0x05, 0x01, 0x09, 0x02, 0xA1, 0x01,
        0x85, HIDReportID.relativeMouse.rawValue,
        0x09, 0x01, 0xA1, 0x00,
        0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01,
        0x95, 0x03, 0x75, 0x01, 0x81, 0x02,
        0x95, 0x01, 0x75, 0x05, 0x81, 0x01,
        0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x09, 0x38,
        0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x03, 0x81, 0x06,
        0xC0, 0xC0,
    ]

    // 2-byte input: one consumer usage (Home=0x0223, Volume=0xE9/0xEA).
    static let consumer: [UInt8] = [
        0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01,
        0x85, HIDReportID.consumer.rawValue,
        0x15, 0x00, 0x26, 0xFF, 0x03, 0x19, 0x00, 0x2A, 0xFF, 0x03,
        0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
        0xC0,
    ]

    static func reportLength(_ id: HIDReportID) -> Int {
        switch id {
        case .keyboard: return 8
        case .relativeMouse: return 4
        case .consumer: return 2
        }
    }
}

enum HIDReportPayload {
    static func keyboard(modifiers: UInt8, keys: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 8)
        out[0] = modifiers
        for (i, key) in keys.prefix(6).enumerated() {
            out[2 + i] = key
        }
        return out
    }

    static func relativeMouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int) -> [UInt8] {
        let x = max(-127, min(127, dx))
        let y = max(-127, min(127, dy))
        let w = max(-127, min(127, wheel))
        return [
            buttons,
            UInt8(bitPattern: Int8(x)),
            UInt8(bitPattern: Int8(y)),
            UInt8(bitPattern: Int8(w)),
        ]
    }

    static func consumer(_ usage: UInt16) -> [UInt8] {
        [UInt8(usage & 0xFF), UInt8(usage >> 8)]
    }
}
