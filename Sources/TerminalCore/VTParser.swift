enum VTEvent {
    case text(Unicode.Scalar)
    case control(UInt8)
    case escape(UInt8)
    case characterSet(Int, UInt8)
    case command(UInt8, [Int?], privateMode: Bool)
    case title(String)
    case workingDirectory(String)
    case terminalDevice(String)
    case hyperlink(String?)
    case programStatusQuery(terminatedByBell: Bool)
    case programStatus(TerminalProgramStatus.Update)
}

struct VTParser {
    private enum State { case ground, escape, designation, csi, ignoredCSI, osc, string, stringEscape }
    private var state = State.ground
    private var inOSC = false
    private var designation: UInt8 = 0
    private var payload: [UInt8] = []
    private var truncatedOSC = false
    private var utf8: [UInt8] = []
    private var utf8Length = 0

    var acceptsPlainASCII: Bool { state == .ground && utf8.isEmpty }

    mutating func accept(_ byte: UInt8, emit: (VTEvent) -> Void) {
        if state == .ground {
            if !utf8.isEmpty {
                if byte & 0xc0 == 0x80 {
                    utf8.append(byte)
                    if utf8.count == utf8Length {
                        emitUTF8(emit)
                        utf8.removeAll(keepingCapacity: true)
                    }
                    return
                }
                emit(.text("\u{fffd}"))
                utf8.removeAll(keepingCapacity: true)
            }
            switch byte {
            case 0x1b: state = .escape
            case 0x00...0x1f: emit(.control(byte))
            case 0x20...0x7e: emit(.text(Unicode.Scalar(byte)))
            case 0x7f: break
            case 0xc2...0xdf: beginUTF8(byte, length: 2)
            case 0xe0...0xef: beginUTF8(byte, length: 3)
            case 0xf0...0xf4: beginUTF8(byte, length: 4)
            default: emit(.text("\u{fffd}"))
            }
            return
        }
        if byte == 0x18 || byte == 0x1a {
            state = .ground
            return
        }
        switch state {
        case .escape:
            payload.removeAll(keepingCapacity: true)
            truncatedOSC = false
            switch byte {
            case 0x1b: break
            case 0x5b: state = .csi
            case 0x5d: state = .osc; inOSC = true
            case 0x50, 0x58, 0x5e, 0x5f: state = .string; inOSC = false
            case 0x20...0x2f: designation = byte; state = .designation
            default: state = .ground; emit(.escape(byte))
            }
        case .designation:
            if byte == 0x1b { state = .escape }
            else if byte >= 0x30 {
                state = .ground
                if designation == 0x28 || designation == 0x29 {
                    emit(.characterSet(Int(designation - 0x28), byte))
                }
            }
        case .csi:
            switch byte {
            case 0x1b: state = .escape
            case 0x00...0x1f: emit(.control(byte))
            case 0x40...0x7e:
                state = .ground
                let privateMode = payload.first == 0x3f
                let bytes = privateMode ? payload.dropFirst() : payload[...]
                guard let params = Self.parameters(in: bytes) else { return }
                emit(.command(byte, params, privateMode: privateMode))
            default:
                if payload.count < 128 { payload.append(byte) }
                else { state = .ignoredCSI }
            }
        case .ignoredCSI:
            if byte == 0x1b { state = .escape }
            else if (0x40...0x7e).contains(byte) { state = .ground }
        case .osc, .string:
            if byte == 0x1b { state = .stringEscape }
            else if state == .osc && byte == 0x07 { endString(terminatedByBell: true, emit: emit) }
            else if state == .osc {
                if payload.count < 1024 || (payload.count < 8192 && payload[0] == 0x38 && payload[1] == 0x3b) {
                    payload.append(byte)
                } else { truncatedOSC = true }
            }
        case .stringEscape:
            if byte == 0x5c { endString(terminatedByBell: false, emit: emit) }
            else {
                state = .escape
                accept(byte, emit: emit)
            }
        case .ground: break
        }
    }

    private mutating func beginUTF8(_ byte: UInt8, length: Int) {
        utf8.append(byte)
        utf8Length = length
    }

    private func emitUTF8(_ emit: (VTEvent) -> Void) {
        let mask = UInt8(0x7f) >> utf8Length
        var value = UInt32(utf8[0] & mask)
        for byte in utf8.dropFirst() { value = (value << 6) | UInt32(byte & 0x3f) }
        let minimum: UInt32 = utf8Length == 2 ? 0x80 : (utf8Length == 3 ? 0x800 : 0x10000)
        if value >= minimum, let scalar = Unicode.Scalar(value) {
            emit(.text(scalar))
        } else {
            // Keep Swift's replacement behavior for malformed sequences.
            for scalar in String(decoding: utf8, as: UTF8.self).unicodeScalars { emit(.text(scalar)) }
        }
    }

    private static func parameters(in bytes: ArraySlice<UInt8>) -> [Int?]? {
        guard !bytes.isEmpty else { return [] }
        var result: [Int?] = []
        var value: Int? = 0
        var hasDigits = false
        for byte in bytes {
            switch byte {
            case 0x30...0x39:
                let digit = Int(byte - 0x30)
                if let current = value, current <= (Int.max - digit) / 10 {
                    value = current * 10 + digit
                } else {
                    value = nil
                }
                hasDigits = true
            case 0x3b:
                result.append(hasDigits ? value : nil)
                value = 0
                hasDigits = false
            default:
                return nil
            }
        }
        result.append(hasDigits ? value : nil)
        return result
    }

    private mutating func endString(terminatedByBell: Bool, emit: (VTEvent) -> Void) {
        state = .ground
        guard inOSC, let separator = payload.firstIndex(of: 0x3b) else { return }
        let command = String(decoding: payload[..<separator], as: UTF8.self)
        let value = String(decoding: payload[(separator + 1)...], as: UTF8.self)
        switch command {
        case "0", "2":
            emit(.title(String(value.unicodeScalars.filter { $0.properties.generalCategory != .control })))
        case "7" where !truncatedOSC && value.hasPrefix("file://") &&
                    !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }):
            emit(.workingDirectory(value))
        case "7502" where !truncatedOSC && value.hasPrefix("/dev/pts/"):
            let number = value.dropFirst(9)
            guard (1...8).contains(number.utf8.count), number.utf8.allSatisfy({ (48...57).contains($0) })
            else { return }
            emit(.terminalDevice(value))
        case "8":
            guard let separator = value.firstIndex(of: ";") else { return }
            let target = value[value.index(after: separator)...]
            emit(.hyperlink(truncatedOSC || target.isEmpty ? nil : String(target)))
        case "7501":
            if value == "?" {
                emit(.programStatusQuery(terminatedByBell: terminatedByBell))
            } else if let update = TerminalProgramStatus.Update(value) {
                emit(.programStatus(update))
            }
        case "777" where value.hasPrefix("termia;"):
            // Claude Code hooks can emit OSC 777 through the terminalSequence field.
            if let update = TerminalProgramStatus.Update(String(value.dropFirst("termia;".count))) {
                emit(.programStatus(update))
            }
        default: break
        }
    }
}
