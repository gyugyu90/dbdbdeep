import Foundation

enum SQLSyntaxHighlighter {
    enum Style: Equatable, Sendable { case keyword, number, string, comment }

    struct Token: Equatable, Sendable {
        let range: NSRange
        let style: Style
    }

    enum State: Equatable, Sendable {
        case code, string, quotedIdentifier, blockComment

        var closingDelimiter: String? {
            switch self {
            case .code: nil
            case .string: "'"
            case .quotedIdentifier: "\""
            case .blockComment: "*/"
            }
        }
    }

    struct Line: Equatable, Sendable {
        let endState: State
        let tokens: [Token]
    }

    struct Edit: Sendable {
        var range: NSRange
        var changeInLength: Int

        func appending(_ edit: Edit) -> Edit {
            let start = min(range.location, edit.range.location)
            let end = NSMaxRange(range)
            let shiftedEnd = end <= edit.range.location ? end : end + edit.changeInLength
            return Edit(
                range: NSRange(location: start, length: max(shiftedEnd, NSMaxRange(edit.range)) - start),
                changeInLength: changeInLength + edit.changeInLength
            )
        }

        func shifting(_ previous: NSRange) -> NSRange {
            let oldEnd = NSMaxRange(range) - changeInLength
            let start: Int
            if previous.location <= range.location { start = previous.location }
            else if previous.location >= oldEnd { start = previous.location + changeInLength }
            else { start = range.location }
            let end = NSMaxRange(previous)
            let shiftedEnd: Int
            if end <= range.location { shiftedEnd = end }
            else if end >= oldEnd { shiftedEnd = end + changeInLength }
            else { shiftedEnd = NSMaxRange(range) }
            return NSRange(location: start, length: max(0, shiftedEnd - start))
        }
    }

    struct Document: Sendable {
        var index: SQLLineIndex
        var lines: [Line]
    }

    struct Patch: Sendable {
        let replacedLines: Range<Int>
        let lines: [Line]
        let affectedRange: NSRange
    }

    private static let codeToken = try! NSRegularExpression(
        pattern: #"\b(SELECT|FROM|WHERE|ORDER|BY|GROUP|HAVING|JOIN|LEFT|RIGHT|INNER|OUTER|ON|AS|AND|OR|NOT|NULL|IS|IN|LIKE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|DROP|ALTER|LIMIT|OFFSET|FETCH|FIRST|ROWS|ONLY|DISTINCT|ASC|DESC|COUNT|SUM|AVG|CASE|WHEN|THEN|ELSE|END|BEGIN|COMMIT|ROLLBACK)\b|(\b[0-9]+(?:\.[0-9]+)?\b)|--|/\*|['"]"#,
        options: [.caseInsensitive]
    )

    static func patch(in text: String, index: SQLLineIndex, previous: Document?, edit: Edit?, cancelled: () -> Bool) -> Patch? {
        let source = text as NSString
        let startLine: Int
        if let previous, let edit {
            startLine = min(index.line(at: edit.range.location), previous.index.line(at: edit.range.location))
        } else {
            startLine = 0
        }

        let lineDelta = index.count - (previous?.index.count ?? 0)
        var state = startLine > 0 ? previous?.lines[startLine - 1].endState ?? .code : .code
        var result: [Line] = []
        var line = startLine
        while line < index.count {
            guard !cancelled() else { return nil }
            let start = index.starts[line]
            if let previous, let edit, start >= NSMaxRange(edit.range) {
                let oldLine = line - lineDelta
                if previous.lines.indices.contains(oldLine),
                   previous.index.starts[oldLine] + edit.changeInLength == start,
                   (oldLine == 0 ? .code : previous.lines[oldLine - 1].endState) == state {
                    break
                }
            }
            let end = line + 1 < index.count ? index.starts[line + 1] : index.length
            let lineText = source.substring(with: NSRange(location: start, length: end - start))
            let parsed = scan(lineText, startingIn: state)
            result.append(parsed)
            state = parsed.endState
            line += 1
        }

        let start = index.starts[startLine]
        let end = line < index.count ? index.starts[line] : index.length
        let oldEnd = line - lineDelta
        return Patch(replacedLines: startLine..<oldEnd, lines: result, affectedRange: NSRange(location: start, length: end - start))
    }

    private static func scan(_ text: String, startingIn initialState: State) -> Line {
        let source = text as NSString
        let length = source.length
        var tokens: [Token] = []
        var cursor = 0
        var state = initialState
        var start = 0
        while cursor < length {
            if let delimiter = state.closingDelimiter {
                var closed = false
                while cursor < length {
                    let match = source.range(of: delimiter, options: .literal, range: NSRange(location: cursor, length: length - cursor))
                    guard match.location != NSNotFound else {
                        cursor = length
                        break
                    }
                    cursor = NSMaxRange(match)
                    if state != .blockComment, cursor < length, source.character(at: cursor) == source.character(at: match.location) {
                        cursor += 1
                    } else {
                        closed = true
                        break
                    }
                }
                if state != .quotedIdentifier {
                    tokens.append(Token(range: NSRange(location: start, length: cursor - start), style: state == .blockComment ? .comment : .string))
                }
                if closed { state = .code }
                continue
            }

            let remaining = NSRange(location: cursor, length: length - cursor)
            guard let match = codeToken.firstMatch(in: text, options: [.withTransparentBounds], range: remaining) else { break }
            start = match.range.location
            cursor = NSMaxRange(match.range)
            if match.range(at: 1).location != NSNotFound {
                tokens.append(Token(range: match.range, style: .keyword))
            } else if match.range(at: 2).location != NSNotFound {
                tokens.append(Token(range: match.range, style: .number))
            } else {
                switch source.character(at: start) {
                case 45:
                    tokens.append(Token(range: NSRange(location: start, length: length - start), style: .comment))
                    cursor = length
                case 47: state = .blockComment
                case 34: state = .quotedIdentifier
                default: state = .string
                }
                if cursor == length, state == .string || state == .blockComment {
                    tokens.append(Token(range: match.range, style: state == .blockComment ? .comment : .string))
                }
            }
        }
        return Line(endState: state, tokens: tokens)
    }
}
