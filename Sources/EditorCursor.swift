import AppKit

/// A place in the Markdown source, as the reading pane reports a double-click.
///
/// The line is exact; the column is found by looking for the clicked word on
/// that line, because the page's text is not the source's — markup, curly
/// quotes and KaTeX all stand between the two.
struct SourcePosition {
    /// The source line, counted from 0 as markdown-it counts it.
    var line: Int

    /// The word as the page renders it; empty when the click hit no word.
    var word: String

    /// How many times `word` occurs earlier on the same rendered line.
    var before: Int

    /// Reads the message the page posts, `{line, word, before}`.
    ///
    /// - Parameter body: The message body as WebKit delivers it.
    /// - Returns: Nil for anything else. The page is the app's own, but the
    ///   values still say where to put a caret, so they are checked here.
    init?(message body: Any) {
        guard let fields = body as? [String: Any],
              let line = fields["line"] as? Int, line >= 0 else { return nil }
        self.line = line
        self.word = (fields["word"] as? String).map { String($0.prefix(200)) } ?? ""
        self.before = max(fields["before"] as? Int ?? 0, 0)
    }

    /// - Parameters:
    ///   - line: The source line, counted from 0.
    ///   - word: The word as rendered, or empty.
    ///   - before: Occurrences of the word earlier on the rendered line.
    init(line: Int, word: String, before: Int) {
        self.line = line
        self.word = word
        self.before = before
    }

    /// The range of one line, without its line break.
    ///
    /// Breaks are counted as markdown-it counts them — `\r\n`, `\r` and `\n`
    /// each end one line — rather than as `NSString.lineRange` does, which also
    /// breaks at U+2028, U+2029 and U+0085 and would put every line after one
    /// of those out of step with the page.
    ///
    /// - Parameters:
    ///   - line: Counted from 0. Past the end, the last line is returned.
    ///   - text: The source.
    /// - Returns: A range in UTF-16 units.
    static func lineRange(_ line: Int, in text: NSString) -> NSRange {
        let newline: unichar = 0x0A
        let carriageReturn: unichar = 0x0D
        var start = 0
        var index = 0
        var current = 0
        while current < line, index < text.length {
            let unit = text.character(at: index)
            index += 1
            guard unit == newline || unit == carriageReturn else { continue }
            if unit == carriageReturn, index < text.length, text.character(at: index) == newline {
                index += 1
            }
            current += 1
            start = index
        }
        var end = start
        while end < text.length, ![newline, carriageReturn].contains(text.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: end - start)
    }

    /// Typographic punctuation replaced by ASCII, one UTF-16 unit for one.
    ///
    /// The same folding `find.js` applies before it counts `before`, so the
    /// curly apostrophe the typographer made of a source's `don't` matches it.
    /// Because the length is kept, a range in the folded text is the same range
    /// in the original.
    ///
    /// - Parameter text: Any text.
    /// - Returns: The folded text.
    static func folded(_ text: String) -> NSString {
        let units = text.utf16.map { unit -> unichar in
            switch unit {
            case 0x2018, 0x2019, 0x201B: return 0x27  // ‘ ’ ‛  →  '
            case 0x201C, 0x201D: return 0x22          // “ ”  →  "
            case 0x2013, 0x2014: return 0x2D          // – —  →  -
            default: return unit
            }
        }
        return NSString(characters: units, length: units.count)
    }

    /// How many lines past `line` the word is looked for when `line` does not
    /// hold it.
    ///
    /// The page can lose a line break, so the line counted on it falls short:
    /// a code span crossing a break renders it as a space, and a display
    /// formula has no breaks at all. It never gains one, so looking further
    /// down is enough.
    static let lookahead = 2

    /// Where the caret belongs in the source.
    ///
    /// - Parameter text: The source the position was taken from.
    /// - Returns: The clicked word on the first line from `line` on that holds
    ///   it, within `lookahead` — its `before`-th occurrence there, or the last
    ///   one when there are fewer — or an empty range at the start of `line`
    ///   when the word cannot be found.
    func range(in text: NSString) -> NSRange {
        let home = Self.lineRange(line, in: text)
        guard !word.isEmpty else { return NSRange(location: home.location, length: 0) }
        for candidate in line...(line + Self.lookahead) {
            if let hit = occurrence(on: Self.lineRange(candidate, in: text), of: text) {
                return hit
            }
        }
        return NSRange(location: home.location, length: 0)
    }

    /// The clicked word on one line of the source.
    ///
    /// - Parameters:
    ///   - lineRange: The line, without its break.
    ///   - text: The source.
    /// - Returns: The `before`-th occurrence of `word` on the line, or the last
    ///   one when there are fewer — markup only ever adds occurrences, as a
    ///   link's target does — or nil when the line does not hold it.
    private func occurrence(on lineRange: NSRange, of text: NSString) -> NSRange? {
        let lineText = Self.folded(text.substring(with: lineRange))
        let target = Self.folded(word) as String
        var found: NSRange?
        var rest = NSRange(location: 0, length: lineText.length)
        for _ in 0...before {
            let hit = lineText.range(of: target, options: .literal, range: rest)
            guard hit.location != NSNotFound else { break }
            found = hit
            rest = NSRange(location: NSMaxRange(hit), length: lineText.length - NSMaxRange(hit))
        }
        return found.map { NSRange(location: lineRange.location + $0.location, length: $0.length) }
    }
}

/// The editor's caret, as something the reading pane can move.
///
/// One per tab. `EditorView` attaches its text view as it builds it; until then
/// every request is dropped, as there is nothing to put a caret in.
///
/// The editor may be hidden when a request arrives. It is collapsed to zero
/// width rather than removed, so its text is laid out one character to a line,
/// and a position scrolled to then is meaningless once it widens. A request
/// therefore waits until the editor has stopped changing size.
@MainActor
final class EditorCursor: NSObject, ObservableObject {
    /// The editor's text view. Weak because the view hierarchy owns it.
    private weak var textView: NSTextView?

    /// A request waiting for the editor to reach its width.
    private var pending: SourcePosition?

    /// The placement scheduled for once the editor stops resizing.
    private var settling: DispatchWorkItem?

    /// How long the editor's width must hold still before a waiting request is
    /// placed. Longer than a frame of the opening animation, so the placement
    /// happens once, at the final width.
    private static let settleDelay: TimeInterval = 0.06

    /// Connects the cursor to the editor.
    ///
    /// - Parameter textView: The editor's text view, inside its scroll view.
    func attach(_ textView: NSTextView) {
        NotificationCenter.default.removeObserver(self)
        self.textView = textView
        guard let scrollView = textView.enclosingScrollView else { return }
        scrollView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(editorDidResize),
            name: NSView.frameDidChangeNotification, object: scrollView
        )
    }

    /// Selects a source position in the editor, scrolls it into the middle of
    /// the pane, flashes it and gives the editor the keyboard.
    ///
    /// - Parameter position: Where the reading pane was double-clicked.
    /// - Note: Placed at once if the editor is on screen; otherwise when it has
    ///   opened, which the caller is expected to have asked for.
    func place(at position: SourcePosition) {
        guard let scrollView = textView?.enclosingScrollView else { return }
        pending = position
        if scrollView.frame.width >= 1 { settle() }
    }

    /// Reschedules a waiting placement each time the editor changes size.
    ///
    /// - Parameter notification: The scroll view's frame change.
    @objc private func editorDidResize(_ notification: Notification) {
        guard pending != nil else { return }
        settling?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settle() }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }

    /// Carries out the waiting request, if any.
    private func settle() {
        guard let position = pending, let textView else { return }
        pending = nil
        settling = nil

        let text = textView.string as NSString
        let target = position.range(in: text)
        textView.setSelectedRange(target)
        textView.centerSelectionInVisibleArea(nil)
        textView.window?.makeFirstResponder(textView)

        // A word is flashed; a click that hit no word flashes its whole line.
        let flash = target.length > 0 ? target : SourcePosition.lineRange(position.line, in: text)
        if flash.length > 0 { textView.showFindIndicator(for: flash) }
    }
}
