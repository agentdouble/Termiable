struct CSIParameters {
    var values: [Int?]
    var subparameters: [Int: [Int?]]

    var hasSubparameters: Bool { !subparameters.isEmpty }
}

enum VTEvent {
    case text(Unicode.Scalar)
    case control(UInt8)
    case escape(UInt8)
    case characterSet(Int, UInt8)
    case command(UInt8, CSIParameters, prefix: UInt8, intermediate: UInt8)
    case title(String)
    case workingDirectory(String)
    case terminalDevice(String)
    case hyperlink(String?)
    case colorQuery(Int, terminatedByBell: Bool)
    case clipboardWrite(String)
    case xtgettcap([String])
    case programStatusQuery(terminatedByBell: Bool)
    case programStatus(TerminalProgramStatus.Update)
    case chatableOpen(String)
}

struct VTParser {
    private enum State { case ground, escape, designation, csi, ignoredCSI, osc, dcs, string, stringEscape }
    private var state = State.ground
    private var stringKind = State.string
    private var designation: UInt8 = 0
    private var payload: [UInt8] = []
    private var truncatedString = false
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
            truncatedString = false
            switch byte {
            case 0x1b: break
            case 0x5b: state = .csi
            case 0x5d: state = .osc; stringKind = .osc
            case 0x50: state = .dcs; stringKind = .dcs
            case 0x58, 0x5e, 0x5f: state = .string; stringKind = .string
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
                guard let parsed = Self.parseCSI(payload) else { return }
                emit(.command(byte, parsed.parameters, prefix: parsed.prefix, intermediate: parsed.intermediate))
            default:
                if payload.count < 128 { payload.append(byte) }
                else { state = .ignoredCSI }
            }
        case .ignoredCSI:
            if byte == 0x1b { state = .escape }
            else if (0x40...0x7e).contains(byte) { state = .ground }
        case .osc:
            if byte == 0x1b { state = .stringEscape }
            else if byte == 0x07 { endString(terminatedByBell: true, emit: emit) }
            else {
                let limit = oscLimit
                if payload.count < limit { payload.append(byte) }
                else { truncatedString = true }
            }
        case .dcs:
            if byte == 0x1b { state = .stringEscape }
            else if payload.count < 4096 {
                // Only buffer DCS payloads that start with XTGETTCAP (`+q`).
                if payload.isEmpty {
                    if byte == 0x2b { payload.append(byte) }
                    else { state = .string; stringKind = .string }
                } else if payload.count == 1 {
                    if byte == 0x71 { payload.append(byte) }
                    else { payload.removeAll(keepingCapacity: true); state = .string; stringKind = .string }
                } else {
                    payload.append(byte)
                }
            } else {
                truncatedString = true
            }
        case .string:
            if byte == 0x1b { state = .stringEscape }
        case .stringEscape:
            if byte == 0x5c { endString(terminatedByBell: false, emit: emit) }
            else {
                state = .escape
                accept(byte, emit: emit)
            }
        case .ground: break
        }
    }

    private var oscLimit: Int {
        if payload.count >= 2 && payload[0] == 0x38 && payload[1] == 0x3b { return 8_192 }
        if payload.count >= 3 && payload[0] == 0x35 && payload[1] == 0x32 && payload[2] == 0x3b { return 131_072 }
        if payload.count >= 5 && payload[0] == 0x37 && payload[1] == 0x35 && payload[2] == 0x30
            && payload[3] == 0x33 && payload[4] == 0x3b { return 16_389 }
        return 1_024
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

    private static func parseCSI(_ bytes: [UInt8]) -> (prefix: UInt8, parameters: CSIParameters, intermediate: UInt8)? {
        guard !bytes.isEmpty else {
            return (0, CSIParameters(values: [], subparameters: [:]), 0)
        }
        var index = 0
        var prefix: UInt8 = 0
        if (0x3c...0x3f).contains(bytes[0]) {
            prefix = bytes[0]
            index = 1
        }
        // Split optional trailing intermediate byte(s) (`0x20...0x2f`).
        var end = bytes.count
        var intermediate: UInt8 = 0
        var intermediateCount = 0
        while end > index && (0x20...0x2f).contains(bytes[end - 1]) {
            intermediate = bytes[end - 1]
            intermediateCount += 1
            end -= 1
        }
        guard intermediateCount <= 1 else { return nil }
        let paramSlice = bytes[index..<end]
        guard let params = parameters(in: paramSlice) else { return nil }
        return (prefix, params, intermediate)
    }

    private static func parameters(in bytes: ArraySlice<UInt8>) -> CSIParameters? {
        guard !bytes.isEmpty else { return CSIParameters(values: [], subparameters: [:]) }
        var values: [Int?] = []
        var subparameters: [Int: [Int?]] = [:]
        var currentSubs: [Int?]? = nil
        var value: Int? = 0
        var hasDigits = false

        func flushNumber() -> Int? {
            let number = hasDigits ? value : nil
            value = 0
            hasDigits = false
            return number
        }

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
            case 0x3a:
                let number = flushNumber()
                if currentSubs == nil {
                    values.append(number)
                    currentSubs = []
                } else {
                    currentSubs!.append(number)
                }
            case 0x3b:
                let number = flushNumber()
                if var subs = currentSubs {
                    subs.append(number)
                    subparameters[values.count - 1] = subs
                    currentSubs = nil
                } else {
                    values.append(number)
                }
            default:
                return nil
            }
        }
        let number = flushNumber()
        if var subs = currentSubs {
            subs.append(number)
            subparameters[values.count - 1] = subs
        } else {
            values.append(number)
        }
        return CSIParameters(values: values, subparameters: subparameters)
    }

    private mutating func endString(terminatedByBell: Bool, emit: (VTEvent) -> Void) {
        state = .ground
        if stringKind == .dcs {
            guard !truncatedString, payload.count > 2, payload[0] == 0x2b, payload[1] == 0x71 else { return }
            let query = String(decoding: payload[2...], as: UTF8.self)
            let names = query.split(separator: ";").map(String.init)
            if !names.isEmpty { emit(.xtgettcap(names)) }
            return
        }
        guard stringKind == .osc, let separator = payload.firstIndex(of: 0x3b) else { return }
        let command = String(decoding: payload[..<separator], as: UTF8.self)
        let value = String(decoding: payload[(separator + 1)...], as: UTF8.self)
        switch command {
        case "0", "2":
            emit(.title(String(value.unicodeScalars.filter { $0.properties.generalCategory != .control })))
        case "7" where !truncatedString && value.hasPrefix("file://") &&
                    !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }):
            emit(.workingDirectory(value))
        case "7502" where !truncatedString && value.hasPrefix("/dev/pts/"):
            let number = value.dropFirst(9)
            guard (1...8).contains(number.utf8.count), number.utf8.allSatisfy({ (48...57).contains($0) })
            else { return }
            emit(.terminalDevice(value))
        case "7503" where !truncatedString && !value.isEmpty && value.utf8.count <= 16_384:
            if let decoded = Base64Codec.decodeUTF8(value), !decoded.isEmpty {
                emit(.chatableOpen(decoded))
            }
        case "8":
            guard let separator = value.firstIndex(of: ";") else { return }
            let target = value[value.index(after: separator)...]
            emit(.hyperlink(truncatedString || target.isEmpty ? nil : String(target)))
        case "10", "11", "12":
            if value == "?", let code = Int(command) {
                emit(.colorQuery(code, terminatedByBell: terminatedByBell))
            }
        case "52" where !truncatedString:
            guard let separator = value.firstIndex(of: ";") else { return }
            let target = value[..<separator]
            let data = String(value[value.index(after: separator)...])
            // Reject read queries (`?`) for security; accept clipboard writes targeting `c` or default.
            guard data != "?", target.isEmpty || target.contains("c") else { return }
            if let decoded = Base64Codec.decodeUTF8(data) {
                emit(.clipboardWrite(decoded))
            }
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
