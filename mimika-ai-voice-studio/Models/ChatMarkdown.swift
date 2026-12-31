//
//  ChatMarkdown.swift
//  mimika-ai-voice-studio
//
//  Splits an assistant reply into prose, code and table segments.

import Foundation

// MARK: - Chat Markdown

/// Rendered section of one assistant response.
nonisolated enum ChatMarkdownSegment: Equatable, Sendable {
    case prose(String)
    case code(language: String?, content: String)
    /// GFM pipe table. `rows` excludes the header and the `---` separator.
    ///
    /// Foundation's `AttributedString(markdown:)` has no table support at all — it handles inline styling only — so a pipe table used to render as literal `| Shift | Role |` text. Segmenting it here lets the view draw a real grid.
    case table(header: [String], rows: [[String]])
}

/// Streaming-safe fenced-code segmentation shared by chat display and reuse.
nonisolated enum ChatMarkdownParser {
    static func parse(_ source: String) -> [ChatMarkdownSegment] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(
            separator: "\n",
            omittingEmptySubsequences: false
        )
        var segments: [ChatMarkdownSegment] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var codeLanguage: String?
        var isInsideCodeFence = false

        func flushProse() {
            let prose = proseLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .newlines)
            if !prose.isEmpty {
                segments.append(.prose(prose))
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let code = codeLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .newlines)
            segments.append(.code(language: codeLanguage, content: code))
            codeLines.removeAll(keepingCapacity: true)
            codeLanguage = nil
        }

        for lineSubstring in lines {
            let line = String(lineSubstring)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if isInsideCodeFence {
                    flushCode()
                    isInsideCodeFence = false
                } else {
                    flushProse()
                    let language = String(trimmed.dropFirst(3))
                        .trimmingCharacters(in: .whitespaces)
                    codeLanguage = language.isEmpty ? nil : language
                    isInsideCodeFence = true
                }
                continue
            }

            if isInsideCodeFence {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }

        if isInsideCodeFence {
            flushCode()
        } else {
            flushProse()
        }

        return segments.flatMap(splitTables)
    }

    // MARK: - Tables

    /// Split a prose segment into prose / table / prose runs.
    ///
    /// Runs after fence handling so a pipe table inside a code fence stays code.
    private static func splitTables(_ segment: ChatMarkdownSegment) -> [ChatMarkdownSegment] {
        guard case let .prose(text) = segment else { return [segment] }
        let lines = text.components(separatedBy: "\n")
        var out: [ChatMarkdownSegment] = []
        var prose: [String] = []
        var index = 0

        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { out.append(.prose(joined)) }
            prose.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            // A table is a pipe row followed by a |---|---| separator.
            if index + 1 < lines.count,
               isPipeRow(lines[index]),
               isSeparatorRow(lines[index + 1]) {
                let header = cells(in: lines[index])
                var rows: [[String]] = []
                var cursor = index + 2
                while cursor < lines.count, isPipeRow(lines[cursor]) {
                    var row = cells(in: lines[cursor])
                    // Ragged rows are common in model output — pad/trim to header.
                    if row.count < header.count {
                        row += Array(repeating: "", count: header.count - row.count)
                    } else if row.count > header.count {
                        row = Array(row.prefix(header.count))
                    }
                    rows.append(row)
                    cursor += 1
                }
                flushProse()
                out.append(.table(header: header, rows: rows))
                index = cursor
                continue
            }
            prose.append(lines[index])
            index += 1
        }
        flushProse()
        return out
    }

    private static func isPipeRow(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("|") && t.count > 1
    }

    /// `| --- | :--: |` — dashes with optional alignment colons.
    private static func isSeparatorRow(_ line: String) -> Bool {
        guard isPipeRow(line) else { return false }
        let parts = cells(in: line)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { cell in
            let c = cell.trimmingCharacters(in: .whitespaces)
            return !c.isEmpty
                && c.allSatisfy { $0 == "-" || $0 == ":" }
                && c.contains("-")
        }
    }

    /// Cells of a pipe row, without the leading/trailing delimiters.
    private static func cells(in line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
