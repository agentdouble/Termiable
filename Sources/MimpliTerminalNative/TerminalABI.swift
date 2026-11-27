import TerminalCore

public typealias BytesCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32) -> Void
public typealias CellCallback = @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, UInt32, UInt32, UInt32, UnsafePointer<UInt8>?, Int32) -> Void

private func terminal(_ handle: UnsafeMutableRawPointer) -> Terminal {
    Unmanaged<Terminal>.fromOpaque(handle).takeUnretainedValue()
}

private func send(_ text: String, to callback: BytesCallback, context: UnsafeMutableRawPointer?) {
    var text = text
    text.withUTF8 { bytes in
        callback(context, bytes.baseAddress, Int32(bytes.count))
    }
}

@_cdecl("mimpli_terminal_create")
public func create(_ columns: Int32, _ rows: Int32, _ history: Int32) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(Terminal(columns: Int(columns), rows: Int(rows), historyLimit: Int(history))).toOpaque()
}

@_cdecl("mimpli_terminal_destroy")
public func destroy(_ handle: UnsafeMutableRawPointer) {
    Unmanaged<Terminal>.fromOpaque(handle).release()
}

@_cdecl("mimpli_terminal_resize")
public func resize(_ handle: UnsafeMutableRawPointer, _ columns: Int32, _ rows: Int32) {
    terminal(handle).resize(columns: Int(columns), rows: Int(rows))
}

@_cdecl("mimpli_terminal_feed")
public func feed(_ handle: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>?, _ length: Int32,
                 _ callback: BytesCallback, _ context: UnsafeMutableRawPointer?) {
    guard let bytes, length > 0 else { return }
    let reply = terminal(handle).feed(UnsafeBufferPointer(start: bytes, count: Int(length)))
    guard !reply.isEmpty else { return }
    reply.withUnsafeBufferPointer { callback(context, $0.baseAddress, Int32($0.count)) }
}

@_cdecl("mimpli_terminal_state")
public func state(_ handle: UnsafeMutableRawPointer, _ values: UnsafeMutablePointer<Int32>) {
    let terminal = terminal(handle)
    values[0] = Int32(terminal.columns)
    values[1] = Int32(terminal.rows)
    values[2] = Int32(terminal.cursorColumn)
    values[3] = Int32(terminal.cursorRow)
    values[4] = Int32(terminal.historyCount)
    values[5] = Int32(terminal.mouseTrackingMode.rawValue)
    var modes: Int32 = 0
    if terminal.cursorVisible { modes |= 1 }
    if terminal.applicationCursor { modes |= 2 }
    if terminal.bracketedPaste { modes |= 4 }
    if terminal.sgrMouseReporting { modes |= 8 }
    if terminal.alternateScroll { modes |= 16 }
    if terminal.isAlternateScreen { modes |= 32 }
    if terminal.focusReporting { modes |= 64 }
    if terminal.synchronizedOutput { modes |= 128 }
    values[6] = modes
    let damage = terminal.consumeDamage()
    values[7] = damage.map { Int32($0.lowerBound) } ?? -1
    values[8] = damage.map { Int32($0.upperBound) } ?? -1
}

private func color(_ value: TerminalColor?) -> UInt32 {
    switch value {
    case .none: return 0
    case .indexed(let index): return UInt32(index) + 1
    case .rgb(let r, let g, let b): return 0x01000000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
    }
}

@_cdecl("mimpli_terminal_row")
public func row(_ handle: UnsafeMutableRawPointer, _ row: Int32, _ scrollback: Int32,
                _ callback: CellCallback, _ context: UnsafeMutableRawPointer?) {
    for (column, cell) in terminal(handle).line(at: Int(row), scrollback: Int(scrollback)).enumerated() {
        let style = cell.style
        var flags: UInt32 = 0
        if style.bold { flags |= 1 }
        if style.dim { flags |= 2 }
        if style.inverse { flags |= 4 }
        if style.underline { flags |= 8 }
        if style.italic { flags |= 16 }
        if style.strikethrough { flags |= 32 }
        if style.hidden { flags |= 64 }
        if style.overline { flags |= 128 }
        let foreground = color(style.foreground)
        let background = color(style.background)
        if cell.width == 1 && cell.text.isEmpty && flags == 0 && foreground == 0 && background == 0 { continue }
        var text = cell.text
        text.withUTF8 { bytes in
            callback(context, Int32(column), Int32(cell.width), foreground, background, flags,
                     bytes.baseAddress, Int32(bytes.count))
        }
    }
}

@_cdecl("mimpli_terminal_metadata")
public func metadata(_ handle: UnsafeMutableRawPointer, _ field: Int32,
                     _ callback: BytesCallback, _ context: UnsafeMutableRawPointer?) {
    let terminal = terminal(handle)
    switch field {
    case 0: send(terminal.title, to: callback, context: context)
    case 1: send(terminal.programStatus?.application ?? "", to: callback, context: context)
    case 2: send(terminal.programStatus?.state.rawValue ?? "", to: callback, context: context)
    case 3: send(terminal.workingDirectory, to: callback, context: context)
    case 4: send(terminal.terminalDevice, to: callback, context: context)
    default: break
    }
}

@_cdecl("mimpli_terminal_text")
public func text(_ handle: UnsafeMutableRawPointer, _ lines: Int32,
                 _ callback: BytesCallback, _ context: UnsafeMutableRawPointer?) {
    send(terminal(handle).text(lastLines: Int(lines)), to: callback, context: context)
}

@_cdecl("mimpli_terminal_link")
public func link(_ handle: UnsafeMutableRawPointer, _ row: Int32, _ column: Int32, _ scrollback: Int32,
                 _ callback: BytesCallback, _ context: UnsafeMutableRawPointer?) {
    guard let target = terminal(handle).hyperlinks(at: Int(row), scrollback: Int(scrollback))[Int(column)] else { return }
    send(target, to: callback, context: context)
}

@_cdecl("mimpli_terminal_link_text")
public func linkText(_ handle: UnsafeMutableRawPointer, _ row: Int32, _ column: Int32, _ scrollback: Int32,
                     _ callback: BytesCallback, _ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let result = terminal(handle).linkText(at: Int(row), column: Int(column), scrollback: Int(scrollback))
    else { return -1 }
    send(result.text, to: callback, context: context)
    return Int32(result.offset)
}
