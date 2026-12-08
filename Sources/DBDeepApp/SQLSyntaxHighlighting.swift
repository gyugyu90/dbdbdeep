import AppKit

final class SQLSyntaxHighlighting: NSObject, NSTextStorageDelegate {
    private weak var view: NSTextView?
    private var work: DispatchWorkItem?
    private var task: Task<Void, Never>?
    private var revision = UUID()
    private var document: SQLSyntaxHighlighter.Document?
    private var edit: SQLSyntaxHighlighter.Edit?
    private var paintedRange: NSRange?

    init(view: NSTextView) {
        self.view = view
        super.init()
        view.textStorage?.delegate = self
    }

    deinit {
        work?.cancel()
        task?.cancel()
    }

    func stop() {
        cancel()
        view?.textStorage?.delegate = nil
    }

    func reset() {
        cancel()
        document = nil
        edit = nil
        paintedRange = nil
    }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        let change = SQLSyntaxHighlighter.Edit(range: editedRange, changeInLength: delta)
        edit = edit.map { $0.appending(change) } ?? change
        paintedRange = paintedRange.map { change.shifting($0) }
        cancel()
    }

    func schedule(text: String, index: SQLLineIndex) {
        guard work == nil, task == nil, document == nil || edit != nil else { return }
        let id = revision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.revision == id else { return }
            self.work = nil
            let document = self.document
            let edit = self.edit
            self.task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let patch = SQLSyntaxHighlighter.patch(in: text, index: index, previous: document, edit: edit, cancelled: { Task.isCancelled }) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.revision == id else { return }
                    self.task = nil
                    if self.document == nil {
                        self.document = SQLSyntaxHighlighter.Document(index: index, lines: patch.lines)
                    } else {
                        self.document?.lines.replaceSubrange(patch.replacedLines, with: patch.lines)
                        self.document?.index = index
                    }
                    self.edit = nil
                    self.paintVisibleText(changed: patch.affectedRange)
                }
            }
        }
        self.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func refreshAppearance() {
        paintedRange = nil
        paintVisibleText()
    }

    func paintVisibleText(changed: NSRange? = nil) {
        guard edit == nil, let document, let view, let layout = view.layoutManager, let container = view.textContainer else { return }
        let bounds = view.visibleRect.offsetBy(dx: -view.textContainerInset.width, dy: -view.textContainerInset.height)
        let glyphs = layout.glyphRange(forBoundingRect: bounds, in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard visible.length > 0, NSMaxRange(visible) <= document.index.length else { return }
        let painted = paintedRange.map { NSIntersectionRange($0, visible) } ?? NSRange(location: 0, length: 0)
        paintedRange = visible
        if painted.length == 0 {
            paint(visible, using: document, layout: layout)
        } else {
            if let changed { paint(NSIntersectionRange(painted, changed), using: document, layout: layout) }
            paint(NSRange(location: visible.location, length: painted.location - visible.location), using: document, layout: layout)
            paint(NSRange(location: NSMaxRange(painted), length: NSMaxRange(visible) - NSMaxRange(painted)), using: document, layout: layout)
        }
    }

    private func cancel() {
        revision = UUID()
        work?.cancel()
        work = nil
        task?.cancel()
        task = nil
    }

    private func paint(_ range: NSRange, using document: SQLSyntaxHighlighter.Document, layout: NSLayoutManager) {
        guard range.length > 0 else { return }
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        let index = document.index
        let firstLine = index.line(at: range.location)
        let lastLine = index.line(at: NSMaxRange(range) - 1)
        for line in firstLine...lastLine {
            let start = index.starts[line]
            for token in document.lines[line].tokens {
                let overlap = NSIntersectionRange(range, NSRange(location: start + token.range.location, length: token.range.length))
                if overlap.length > 0 {
                    layout.addTemporaryAttribute(.foregroundColor, value: color(for: token.style), forCharacterRange: overlap)
                }
            }
        }
    }

    private func color(for style: SQLSyntaxHighlighter.Style) -> NSColor {
        switch style {
        case .keyword: NSColor(Theme.purple)
        case .number: NSColor(Theme.sqlNumber)
        case .string: NSColor(Theme.sqlString)
        case .comment: NSColor(Theme.sqlComment)
        }
    }
}
