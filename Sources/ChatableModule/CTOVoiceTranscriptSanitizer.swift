import Foundation

/// Post-transcription safety filter that detects and collapses pathological ASR repetition loops
/// (e.g. Whisper / SpeechAnalyzer repeating a short n-gram 3+ times in a row) while preserving
/// natural French and English phrasing, punctuation, casing, and legitimate double words.
public enum CTOVoiceTranscriptSanitizer {
    private static let maxNGramLength = 12
    private static let maxPasses = 4
    private static let wordTokenRegex: NSRegularExpression = {
        // Matches Unicode alphanumeric words including internal apostrophes (e.g. "c'est", "l'eau", "jeu1").
        try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*"#)
    }()
    private static let danglingTrailingSeparators = CharacterSet(charactersIn: " \t\r\n,·;:-–—")

    private struct WordSpan {
        let normalized: String
        let range: Range<String.Index>
    }

    public static func sanitize(_ text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return "" }
        for _ in 0..<maxPasses {
            let (updated, changed) = collapsePass(current)
            current = updated
            if !changed { break }
        }
        return current
    }

    public static func hasRepetitionLoop(_ text: String) -> Bool {
        let spans = wordSpans(in: text)
        guard spans.count >= 4 else { return false }
        let words = spans.map(\.normalized)
        for index in 0..<words.count {
            if findRepetitionLoop(in: words, at: index) != nil {
                return true
            }
        }
        return false
    }

    private static func wordSpans(in text: String) -> [WordSpan] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = wordTokenRegex.matches(in: text, range: nsRange)
        var spans: [WordSpan] = []
        spans.reserveCapacity(matches.count)
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let normalized = String(text[range])
                .precomposedStringWithCompatibilityMapping
                .lowercased()
                .replacingOccurrences(of: "’", with: "'")
            spans.append(WordSpan(normalized: normalized, range: range))
        }
        return spans
    }

    /// Returns `(ngramLength, repeatCount)` for the shortest pathological loop starting at `start`.
    /// Single-word repetitions require 4+ consecutive repeats so natural French ("oui oui", "très très",
    /// "nous nous", "toc toc toc") is untouched; multi-word n-grams (2...12 words) trigger at 3+.
    private static func findRepetitionLoop(in words: [String], at start: Int) -> (Int, Int)? {
        let remaining = words.count - start
        let maxN = min(maxNGramLength, remaining / 3)
        guard maxN >= 1 else { return nil }

        for n in 1...maxN {
            let threshold = n == 1 ? 4 : 3
            guard remaining >= n * threshold else { continue }
            let pattern = words[start..<(start + n)]
            var count = 1
            var pos = start + n
            while pos + n <= words.count && words[pos..<(pos + n)].elementsEqual(pattern) {
                count += 1
                pos += n
            }
            if count >= threshold {
                return (n, count)
            }
        }
        return nil
    }

    private static func collapsePass(_ text: String) -> (String, Bool) {
        let spans = wordSpans(in: text)
        guard spans.count >= 4 else { return (text, false) }
        let words = spans.map(\.normalized)

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        var index = 0
        var changed = false

        while index < spans.count {
            guard let (n, count) = findRepetitionLoop(in: words, at: index) else {
                index += 1
                continue
            }
            changed = true
            let keepEnd = spans[index + n - 1].range.upperBound
            output.append(contentsOf: text[cursor..<keepEnd])

            var skipEndIndex = index + n * count
            // Also strip an immediate trailing partial prefix of the repeated n-gram
            // (e.g. "Jeu1 · regraté le jeu1 · regraté le jeu1 · regraté le jeu1").
            if n >= 2 {
                var partial = 0
                while partial < n - 1,
                      skipEndIndex + partial < words.count,
                      words[skipEndIndex + partial] == words[index + partial] {
                    partial += 1
                }
                skipEndIndex += partial
            }

            cursor = spans[skipEndIndex - 1].range.upperBound
            index = skipEndIndex
        }

        guard changed else { return (text, false) }

        let tail = text[cursor...]
        if !tail.isEmpty && !tail.contains(where: { $0.isLetter || $0.isNumber }) {
            let trimmedTail = trimLeadingSeparators(String(tail))
            output.append(contentsOf: trimmedTail)
        } else {
            output.append(contentsOf: tail)
        }

        let collapsedSpaces = collapseHorizontalSpaces(output)
        return (collapsedSpaces.trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    private static func trimLeadingSeparators(_ value: String) -> String {
        var idx = value.startIndex
        while idx < value.endIndex,
              let scalar = value[idx].unicodeScalars.first,
              value[idx].unicodeScalars.count == 1,
              danglingTrailingSeparators.contains(scalar) {
            idx = value.index(after: idx)
        }
        return String(value[idx...])
    }

    private static func collapseHorizontalSpaces(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var previousWasSpace = false
        for ch in value {
            if ch == " " || ch == "\t" {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.append(ch)
                previousWasSpace = false
            }
        }
        return result
    }
}
