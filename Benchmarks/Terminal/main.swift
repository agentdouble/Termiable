import Foundation
import TerminalCore

let sequenceInput = CommandLine.arguments.contains("--sequence")

func chunks(_ frame: String, bytes: Int) -> [Data] {
    let stream = Data(String(repeating: frame, count: bytes / frame.utf8.count + 1).utf8)
    return stride(from: 0, to: stream.count, by: 4_096).map {
        stream.subdata(in: $0..<min($0 + 4_096, stream.count))
    }
}

func run(_ label: String, data: [Data], terminals: [Terminal]) {
    let start = DispatchTime.now().uptimeNanoseconds
    for terminal in terminals {
        for chunk in data {
            if sequenceInput {
                terminal.feed(chunk)
            } else {
                _ = chunk.withUnsafeBytes { bytes in
                    terminal.feed(bytes.bindMemory(to: UInt8.self))
                }
            }
            _ = terminal.consumeDamage()
        }
    }
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    let mib = Double(data.reduce(0) { $0 + $1.count } * terminals.count) / 1_048_576
    // Read all history as a user scrolling back would, and keep a correctness checksum.
    var checksum = 0
    let scrollStart = DispatchTime.now().uptimeNanoseconds
    for terminal in terminals {
        checksum += terminal.cursorRow + terminal.cursorColumn
        for offset in stride(from: 0, through: terminal.historyCount, by: terminal.rows) {
            for row in 0..<terminal.rows {
                for cell in terminal.line(at: row, scrollback: offset) {
                    checksum += cell.text.utf8.count + cell.width
                }
            }
        }
    }
    let scrollMS = Double(DispatchTime.now().uptimeNanoseconds - scrollStart) / 1e6
    print("\(label): \(String(format: "%.2f", mib / seconds)) MiB/s; history scan \(String(format: "%.2f", scrollMS)) ms; checksum \(checksum)")
    withExtendedLifetime(terminals) {}
}

let log = "[14:27:58] compiling sources, resolving symbols and writing output package\r\n"
switch CommandLine.arguments.dropFirst().first(where: { $0 != "--sequence" }) {
case "memory":
    run("32 sessions", data: chunks(log, bytes: 260_000),
        terminals: (0..<32).map { _ in Terminal(columns: 100, rows: 35) })
case "short-memory":
    run("32 short-log sessions", data: chunks("build complete\r\n", bytes: 64_000),
        terminals: (0..<32).map { _ in Terminal(columns: 120, rows: 40) })
default:
    let frame = "\u{1b}[2J" + (1...36).map { row in
        "\u{1b}[\(row);2H\u{1b}[1;38;2;100;120;140mProcessing\u{1b}[0;48;5;237m step 1/3 \u{1b}[0m waiting for output"
    }.joined()
    for (label, data) in [
        ("logs", chunks(log, bytes: 12 * 1_048_576)),
        ("tui", chunks(frame, bytes: 10 * 1_048_576)),
        ("unicode", chunks("Résumé café — 東京 👩 e\u{301} │ résultat en cours\r\n", bytes: 6 * 1_048_576)),
    ] {
        run(label, data: data, terminals: [Terminal(columns: 120, rows: 40)])
    }
}
