import SwiftTerm
import UIKit
import ObjectiveC
import TesseraCore
import TesseraArtifactsCore

extension Notification.Name {
    static let tesseraForceRefreshTerminal = Notification.Name(
        "Tessera.forceRefreshTerminal"
    )
}

/// Container view that hosts a SwiftTerm `TerminalView` and claims the
/// tmux keyboard shortcuts via `UIKeyCommand` through its position in
/// the responder chain.
///
/// Why a container instead of a SwiftTerm subclass: SwiftTerm marks
/// `canPerformAction(_:withSender:)` as `public override` rather than
/// `open`, so an external subclass can't override it — which kills
/// the obvious approach of registering `UIKeyCommand`s directly on a
/// `TerminalView` subclass. Instead we put the commands on this
/// parent `UIView`. When `TerminalView` is first responder, UIKit
/// walks the responder chain to collect `keyCommands` and to dispatch
/// matching actions; since this container sits directly above the
/// terminal in the chain, its commands and action methods are both
/// reachable.
///
/// SwiftTerm's own `canPerformAction` returns `false` for anything
/// outside its small built-in set, so when UIKit looks for a target
/// for `tmuxNewWindow` it walks past `TerminalView` and lands on this
/// container, whose `canPerformAction` returns `true` for the tmux
/// selectors.
///
/// Why ⌘⇧W instead of ⌘W: iPadOS reserves ⌘W at the system level for
/// scene close (especially under Stage Manager). A `UIKeyCommand` for
/// ⌘W gets dispatched inconsistently and silently loses the binding
/// under multi-scene layouts. See §3.2 R3.2.2 of the plan.
///
/// Why a single `tmuxSelectWindow(_:)` for ⌘1–⌘9 rather than nine
/// separate selectors: each `UIKeyCommand` passes itself to the
/// action when the method takes an argument, so one handler can read
/// `sender.input` and pick off the digit — avoids nine near-identical
/// `@objc` trampolines.
/// Path actions offered on a terminal text selection (§3 of the
/// files-panel improvements): both resolve the selected text over the
/// session's per-host file bridge, so they behave identically on all
/// four transports.
enum TesseraTerminalSelectionPathAction {
    case quickLook
    case reveal
}

/// Touch commands carry the press-start target through UIKit's menu copies.
/// Pointer clicks pass the same validation in ArtifactTerminalLinkRouting.open.
enum TesseraTerminalLinkMenu {
    struct Pane {
        let x, y, columns, rows: Int
    }

    static func allows(_ link: String) -> Bool { TerminalLinkDetector.validate(link) != nil }

    @MainActor
    static func commands(for link: String?) -> [UICommand] {
        guard let link, let captured = TerminalLinkDetector.validate(link) else { return [] }
        // The host and target stay captured if cells change before choice;
        // changing a menu under the finger would hide the named destination.
        var commands = [
            UICommand(title: String(format: String(localized: "Open %@"), captured.displayHost),
                      action: #selector(TesseraTerminalContainer.openTerminalLink(_:)), propertyList: captured.target),
            UICommand(title: String(localized: "Copy Link"),
                      action: #selector(TesseraTerminalContainer.copyTerminalLink(_:)), propertyList: captured.target),
        ]
        if !ArtifactsWebPolicy.isLoopback(captured.target) {
            commands.append(UICommand(title: String(localized: "Open in Safari"),
                action: #selector(TesseraTerminalContainer.openTerminalLinkInSafari(_:)), propertyList: captured.target))
        }
        return commands
    }

    @MainActor
    static func commands(
        at position: Position, in view: TerminalView,
        reader: TerminalView? = nil, readerPoint: CGPoint? = nil, panes: [Pane] = []
    ) -> [UICommand] {
        // A scroll-only mosh reader passes touches to its canvas. Resolve
        // the menu against the visible reader without changing that gesture.
        if let reader, let readerPoint, reader.bounds.contains(readerPoint) {
            return commands(for: touchLink(in: reader, at: reader.cellPosition(at: readerPoint))?.target)
        }
        return commands(for: touchLink(in: view, at: position, panes: panes)?.target)
    }

    @MainActor
    private static func touchLink(in view: TerminalView, at position: Position, panes: [Pane] = []) -> TerminalLinkDetector.Link? {
        let terminal = view.getTerminal()
        guard position.row >= 0, position.col >= 0, position.col < terminal.cols,
              let row = terminal.linkRowContext(at: .buffer(position)),
              position.row < row.rowCount, position.col < row.cells.count else { return nil }
        if let explicit = terminal.link(at: .buffer(position), mode: .explicitOnly) {
            // A refused OSC 8 target never falls back to its visible label.
            guard explicit.utf8.count <= explicitTargetByteLimit,
                  let target = TerminalLinkDetector.validate(explicit),
                  let label = explicitLabel(terminal, position: position, row: row, target: explicit),
                  explicitLabelAgrees(label.text, target: target.target) else { return nil }
            // A visible URL may cross an OSC run boundary. Check the press
            // and both endpoints; contained URLs were checked in the run.
            for point in [position, label.first, label.last] {
                guard let pointRow = displayedRow(terminal, at: point.row, count: row.rowCount) else { return nil }
                let visible = implicitLookup(terminal, position: point, panes: panes, row: pointRow)
                guard !visible.refused else { return nil }
                if let link = visible.link, !link.target.utf8.elementsEqual(target.target.utf8) { return nil }
            }
            return target
        }
        return implicitLookup(terminal, position: position, panes: panes, row: row).link
    }

    private struct ImplicitLookup {
        let link: TerminalLinkDetector.Link?
        let refused: Bool
    }

    private static func implicitResult(_ context: PaneContext) -> ImplicitLookup {
        let link = TerminalLinkDetector.find(context.text, target: context.target,
            truncatedStart: context.truncatedStart, truncatedEnd: context.truncatedEnd)
        // Nil with uncertain edges is different from certainly no URL. This
        // prevents an OSC alias from bypassing the ordinary touch refusal.
        let visible = TerminalLinkDetector.find(context.text, target: context.target)
        return ImplicitLookup(link: link, refused: link == nil && visible != nil)
    }

    private static func implicitLookup(
        _ terminal: Terminal, position: Position, panes: [Pane], row: Terminal.LinkRowContext
    ) -> ImplicitLookup {
        // The context locates the pressed cell by unicode scalars: cells can
        // join into fewer Characters than there are cells, so Characters
        // cannot be counted here. `find` checks the range.
        // No context means no visible text at the cell: a blank, such as
        // the cell after an OSC 8 run that SwiftTerm marks with the run's
        // target. There is nothing there to refuse.
        guard let context = terminal.linkLineContext(at: .buffer(position)) else { return ImplicitLookup(link: nil, refused: false) }
        if let scoped = paneContext(terminal, position: position, panes: panes, row: row, canvasTruncatedEnd: context.truncatedEnd) {
            return implicitResult(scoped)
        }
        guard !inferredSeamRefuses(terminal, position: position, row: row) else { return ImplicitLookup(link: nil, refused: true) }
        let before = displayedRow(terminal, at: position.row - 1, count: row.rowCount)?.cells ?? []
        let fullRow = rowText(row.cells, position: position, left: 0, right: terminal.cols, terminal: terminal)
        // An adjacent pane can fill the canvas while this pane ends normally.
        // Clear only that hard-row heuristic, never a cropped or evicted start.
        let ownStart = position.row > 0 && !row.isWrapped &&
            !matchingDividers(row.cells, before, terminal: terminal).isEmpty &&
            fullRow.target == context.scalarOffset &&
            context.text.unicodeScalars.starts(with: fullRow.text.unicodeScalars)
        return implicitResult(PaneContext(text: context.text, target: context.scalarOffset,
            truncatedStart: context.truncatedStart && !ownStart, truncatedEnd: context.truncatedEnd))
    }

    private static func displayedRow(_ terminal: Terminal, at row: Int, count: Int) -> Terminal.LinkRowContext? {
        // Older forks clamped these requests. A missing row is no evidence.
        guard row >= 0 && row < count else { return nil }
        return terminal.linkRowContext(at: .buffer(Position(col: 0, row: row)))
    }

    // Match the fork's line-context crop; an unread label is not trusted.
    static let explicitLabelScalarLimit = 2060
    static let explicitTargetByteLimit = 8192

    private struct ExplicitLabel {
        let text: String
        let first, last: Position
    }

    private static func explicitLabel(
        _ terminal: Terminal, position: Position, row: Terminal.LinkRowContext, target: String
    ) -> ExplicitLabel? {
        var cache = [position.row: row]
        guard let expected = TerminalLinkDetector.validate(target)?.target else { return nil }
        var lastPayload: String?
        var lastMatches = false
        func matches(_ cell: CharData) -> Bool {
            guard let payload = cell.getPayload() as? String else { return false }
            // TinyAtom reuses native String storage. Compare that storage
            // first, then exact bytes (String equality also folds Unicode).
            // Parse different payloads only, never link(at:) for every cell.
            if let lastPayload {
                let cached = payload.utf8.withContiguousStorageIfAvailable { bytes in
                    lastPayload.utf8.withContiguousStorageIfAvailable { previous in
                        bytes.count == previous.count &&
                            (bytes.baseAddress == previous.baseAddress || bytes.elementsEqual(previous))
                    }
                } ?? nil
                if cached ?? payload.utf8.elementsEqual(lastPayload.utf8) { return lastMatches }
            }
            lastPayload = payload
            guard let separator = payload.firstIndex(of: ";") else { lastMatches = false; return false }
            let value = String(payload[payload.index(after: separator)...])
            lastMatches = value.utf8.count <= explicitTargetByteLimit &&
                TerminalLinkDetector.validate(value)?.target.utf8.elementsEqual(expected.utf8) == true
            return lastMatches
        }
        func linked(_ index: Int, _ column: Int) -> (Terminal.LinkRowContext, Int, Bool)? {
            guard index >= 0, index < row.rowCount, column >= 0, column < terminal.cols else { return nil }
            let line: Terminal.LinkRowContext
            if let kept = cache[index] { line = kept }
            else {
                guard let read = displayedRow(terminal, at: index, count: row.rowCount) else { return nil }
                cache[index] = read
                line = read
            }
            guard column < line.cells.count else { return nil }
            var base = column
            if base > 0 && line.cells[base].width == 0 && line.cells[base - 1].width == 2 { base -= 1 }
            // An empty cell left by an early wide wrap is not visible text.
            // A typed space remains a real boundary (its scalar is U+0020).
            if base == terminal.cols - 1,
               terminal.getCharacter(for: line.cells[base]).unicodeScalars.first?.value == 0,
               let next = displayedRow(terminal, at: index + 1, count: row.rowCount),
               next.isWrapped, next.cells.first?.width == 2,
               matches(next.cells[0]) {
                cache[index + 1] = next
                return (line, base, true)
            }
            return matches(line.cells[base]) ? (line, base, false) : nil
        }
        guard let pressed = linked(position.row, position.col) else { return nil }
        func scalarCount(_ cell: CharData, padding: Bool) -> Int {
            padding ? 0 : terminal.getCharacter(for: cell).unicodeScalars.prefix(explicitLabelScalarLimit + 1).count
        }
        var firstRow = position.row, firstColumn = pressed.1
        var firstLine = pressed.0
        var precedingScalars = scalarCount(pressed.0.cells[pressed.1], padding: pressed.2)
        guard precedingScalars <= explicitLabelScalarLimit else { return nil }
        while true {
            let previousRow = firstColumn > 0 ? firstRow : firstRow - 1
            let previousColumn = firstColumn > 0 ? firstColumn - 1 : terminal.cols - 1
            guard let previous = linked(previousRow, previousColumn) else { break }
            precedingScalars += scalarCount(previous.0.cells[previous.1], padding: previous.2)
            if previousRow < firstRow && !firstLine.isWrapped { precedingScalars += 1 }
            guard precedingScalars <= explicitLabelScalarLimit else { return nil }
            firstRow = previousRow
            firstColumn = previous.1
            firstLine = previous.0
        }
        var text = ""
        var first: Position?
        var last: Position?
        var scalars = 0
        var index = firstRow, column = firstColumn
        while let (line, base, padding) = linked(index, column) {
            let character = terminal.getCharacter(for: line.cells[base])
            if !padding {
                scalars += scalarCount(line.cells[base], padding: false)
                guard scalars <= explicitLabelScalarLimit else { return nil }
                let blank = character.unicodeScalars.first?.value == 0
                text.append(blank ? " " : character)
                // The close also stamps the blank cell after the run, and an
                // early wide wrap keeps that stamp: the visible ends are the
                // endpoints, or a URL crossing the real end goes unchecked.
                if !blank {
                    let point = Position(col: base, row: index)
                    if first == nil { first = point }
                    last = point
                }
            }
            column = base + max(1, Int(line.cells[base].width))
            if column >= terminal.cols {
                index += 1
                column = 0
                guard let next = linked(index, column) else { break }
                if !next.0.isWrapped {
                    scalars += 1
                    guard scalars <= explicitLabelScalarLimit else { return nil }
                    text.append("\n")
                }
            }
        }
        guard let first, let last else { return nil }
        return ExplicitLabel(text: text, first: first, last: last)
    }

    // Ask the shared detector for body boundaries instead of copying its
    // delimiter table. Each body owns nested schemes, so one lookup at its
    // last h/H finds its recognized link (all supported schemes start there).
    static func explicitLabelAgrees(_ label: String, target: String) -> Bool {
        guard let target = TerminalLinkDetector.validate(target)?.target else { return false }
        // Refuse the whole run rather than interpreting invisible spelling.
        guard !label.unicodeScalars.contains(where: {
            $0.properties.isDefaultIgnorableCodePoint || (0x202A...0x202E).contains($0.value) ||
                (0x2066...0x2069).contains($0.value) || [0x61C, 0x200E, 0x200F].contains($0.value)
        }) else { return false }
        let scalars = Array(label.unicodeScalars)
        var boundaries: [UInt32: Bool] = [:]
        func agrees(_ start: Int, _ end: Int) -> Bool {
            let text = String(String.UnicodeScalarView(scalars[start..<end]))
            if let last = scalars[start..<end].lastIndex(where: { $0.value == 72 || $0.value == 104 }),
               let link = TerminalLinkDetector.find(text, target: last - start) {
                return link.target.utf8.elementsEqual(target.utf8)
            }
            return domainLabelAgrees(text, target: target)
        }
        var start = 0
        for index in scalars.indices {
            let value = scalars[index].value
            let boundary: Bool
            if let known = boundaries[value] { boundary = known }
            else {
                let probe = "http://a/" + String(scalars[index]) + "http://b"
                boundary = TerminalLinkDetector.find(probe, target: probe.unicodeScalars.count - 1)?.target == "http://b"
                boundaries[value] = boundary
            }
            if boundary && (value != 44 || startsWebURL(String(String.UnicodeScalarView(scalars.dropFirst(index + 1).prefix(8))))) {
                if !agrees(start, index) { return false }
                start = index + 1
            }
        }
        return agrees(start, scalars.count)
    }

    private static func domainLabelAgrees(_ token: String, target: String) -> Bool {
        // Filenames such as README.md deliberately count: .md is a TLD.
        let token = token.drop(while: { "([{*".contains($0) })
        let text = String(token)
        if let separator = text.range(of: "://") {
            // A web URL the detector refused (userinfo, a Unicode host) still
            // names a host: not agreement. Another scheme, or the tail of a
            // URL split across runs (`ps://…` after a plain `htt`), is left to
            // the endpoint checks, which read the whole visible URL.
            let scheme = text[..<separator.lowerBound].lowercased()
            return !(scheme == "http" || scheme == "https")
        }
        guard let link = TerminalLinkDetector.find("https://" + text, target: 8) else {
            // The detector refuses Unicode hostnames; one written without a
            // scheme still reads as a domain.
            let host = text.prefix(while: { !"/?#:".contains($0) })
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            return !(labels.count >= 2 && host.unicodeScalars.contains { $0.value > 127 } &&
                labels.allSatisfy { label in label.unicodeScalars.contains { $0.properties.isAlphabetic } })
        }
        let normalized = link.target.dropFirst(8)
        let authority = normalized.prefix(while: { !"/?#".contains($0) })
        let writtenHost = authority.prefix(while: { $0 != ":" })
        let host = writtenHost.last == "." ? writtenHost.dropLast() : writtenHost
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // Version strings and addresses end in digits; punycode TLDs
        // (`xn--p1ai`) are domains too.
        guard labels.count >= 2, let tld = labels.last, tld.unicodeScalars.count >= 2,
              tld.lowercased().hasPrefix("xn--") ||
                tld.unicodeScalars.allSatisfy({ (65...90).contains($0.value) || (97...122).contains($0.value) }) else { return true }
        let hasPath = normalized.contains("/") || normalized.contains("?") || normalized.contains("#")
        if hasPath {
            return ["https://", "http://"].contains { scheme in
                TerminalLinkDetector.find(scheme + text, target: scheme.utf8.count)?.target.utf8.elementsEqual(target.utf8) == true
            }
        }
        func hostAndPort(_ url: String) -> String {
            let rest = url.dropFirst(url.hasPrefix("https://") ? 8 : 7)
            let authority = rest.prefix(while: { !"/?#".contains($0) }).lowercased()
            guard !authority.hasPrefix("[") else { return authority }
            let host = authority.prefix(while: { $0 != ":" })
            return String(host.last == "." ? host.dropLast() : host) + authority.dropFirst(host.count)
        }
        let named = hostAndPort(link.target)
        let destination = hostAndPort(target)
        return named == (authority.contains(":") ? destination : String(destination.prefix(while: { $0 != ":" })))
    }

    private static func startsWebURL(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars.prefix(8))
        return [7, 8].contains { count in
            scalars.count >= count && TerminalLinkDetector.validate(String(String.UnicodeScalarView(scalars.prefix(count))) + "a") != nil
        }
    }

    private struct PaneContext {
        let text: String
        let target: Int
        let truncatedStart, truncatedEnd: Bool
    }

    private struct RowText {
        let text: String
        let target, end: Int
    }

    // ASCII pipes and box glyphs are evidence only when the adjacent row
    // carries a divider at the same column. A lone glyph is ordinary output.
    private static func divider(_ cell: CharData, terminal: Terminal) -> Bool {
        guard let scalar = terminal.getCharacter(for: cell).unicodeScalars.first?.value else { return false }
        return (0x250C...0x251B).contains(scalar) || (0x2552...0x255D).contains(scalar) ||
            (0x256D...0x2570).contains(scalar) || (0x2190...0x2193).contains(scalar) ||
            [0x7C, 0x2502, 0x2503, 0x2551, 0x251C, 0x2524, 0x253C,
                0x2523, 0x252B, 0x254B, 0x2560, 0x2563, 0x256C].contains(scalar)
    }

    private static func matchingDividers(_ current: [CharData], _ adjacent: [CharData], terminal: Terminal) -> [Int] {
        (0..<min(terminal.cols, current.count, adjacent.count)).filter {
            divider(current[$0], terminal: terminal) && divider(adjacent[$0], terminal: terminal)
        }
    }

    private static func reach(_ data: [CharData], left: Int, right: Int, terminal: Terminal) -> Int {
        guard data.count > left else { return left }
        var last = left
        for column in left..<min(right, data.count) {
            let cell = data[column]
            let character = terminal.getCharacter(for: cell)
            if cell.width > 0 && character.unicodeScalars.first?.value != 0 && !character.isWhitespace {
                last = column + max(1, Int(cell.width))
            }
        }
        return min(right, last)
    }

    private static func firstText(_ data: [CharData], at column: Int, terminal: Terminal) -> Bool {
        guard data.indices.contains(column) else { return false }
        let character = terminal.getCharacter(for: data[column])
        return character.unicodeScalars.first?.value != 0 && !character.isWhitespace
    }

    private static func continuation(_ data: [CharData], left: Int, right: Int, terminal: Terminal) -> Bool {
        guard firstText(data, at: left, terminal: terminal), !divider(data[left], terminal: terminal) else { return false }
        let text = rowText(data, position: Position(col: left, row: 0), left: left, right: right, terminal: terminal).text
        return !startsWebURL(text)
    }

    private static func rowText(_ data: [CharData], position: Position, left: Int, right: Int, terminal: Terminal) -> RowText {
        let end = reach(data, left: left, right: right, terminal: terminal)
        var text = ""
        var target = -1
        var column = left
        while column < end {
            let cell = data[column]
            let width = max(1, Int(cell.width))
            if position.col >= column && position.col < column + width { target = text.unicodeScalars.count }
            let character = terminal.getCharacter(for: cell)
            text.append(character.unicodeScalars.first?.value == 0 ? " " : character)
            column += width
        }
        return RowText(text: text, target: target, end: end)
    }

    private static func bounded(_ row: RowText, start: Bool, end: Bool) -> PaneContext {
        let scalars = Array(row.text.unicodeScalars)
        let from = max(0, row.target - 2048)
        let to = min(scalars.count, max(0, row.target + 2049))
        return PaneContext(text: String(String.UnicodeScalarView(scalars[from..<to])), target: row.target - from,
            truncatedStart: start || from > 0, truncatedEnd: end || to < scalars.count)
    }

    private static func paneContext(
        _ terminal: Terminal, position: Position, panes: [Pane],
        row: Terminal.LinkRowContext, canvasTruncatedEnd: Bool
    ) -> PaneContext? {
        let above = displayedRow(terminal, at: position.row - 1, count: row.rowCount)?.cells ?? []
        let below = displayedRow(terminal, at: position.row + 1, count: row.rowCount)?.cells ?? []
        let borders = matchingDividers(row.cells, above, terminal: terminal) + matchingDividers(row.cells, below, terminal: terminal)
        let pane = panes.first {
            $0.x >= 0 && $0.y >= 0 && $0.columns > 0 && $0.rows > 0 &&
                $0.x + $0.columns <= terminal.cols && $0.y + $0.rows <= terminal.rows &&
                position.col >= $0.x && position.col < $0.x + $0.columns &&
                position.row >= row.screenStartRow + $0.y && position.row < row.screenStartRow + $0.y + $0.rows
        }
        guard let pane else { return nil }
        let left = borders.filter { $0 < position.col }.max().map { $0 + 1 } ?? 0
        let right = borders.filter { $0 >= position.col }.min() ?? terminal.cols
        // Only structural borders may override geometry awaiting a layout update.
        guard left <= pane.x && right >= pane.x + pane.columns else { return nil }
        if pane.x == 0 && pane.columns == terminal.cols && pane.y == 0 && pane.rows == terminal.rows { return nil }
        let edge = pane.x + pane.columns
        let current = rowText(row.cells, position: position, left: pane.x, right: edge, terminal: terminal)
        let top = row.screenStartRow + pane.y
        let bottom = top + pane.rows
        let before = position.row > top ? above : []
        let after = position.row + 1 < bottom ? below : []
        let beforeEnd = reach(before, left: pane.x, right: edge, terminal: terminal)
        let start = (position.row == 0 && row.isWrapped) ||
            (continuation(row.cells, left: pane.x, right: edge, terminal: terminal) && beforeEnd > pane.x &&
                !divider(before[beforeEnd - 1], terminal: terminal) &&
                (beforeEnd >= edge || (beforeEnd == edge - 1 && row.cells[pane.x].width == 2)))
        let wrapsAtCanvas = edge == terminal.cols &&
            displayedRow(terminal, at: position.row + 1, count: row.rowCount)?.isWrapped == true
        if edge == terminal.cols && current.end >= edge && wrapsAtCanvas { return nil }
        let end = (continuation(after, left: pane.x, right: edge, terminal: terminal) &&
            (current.end >= edge || (current.end == edge - 1 && after[pane.x].width == 2))) ||
            (edge == terminal.cols && current.end >= edge && canvasTruncatedEnd)
        return bounded(current, start: start, end: end)
    }

    private static func inferredSeamRefuses(_ terminal: Terminal, position: Position, row: Terminal.LinkRowContext) -> Bool {
        // Each seam gets its own adjacent-row bounds. A border continuing
        // above must not change the column where the next row begins.
        for isEnd in [true, false] {
            let adjacentRow = position.row + (isEnd ? 1 : -1)
            guard let adjacent = displayedRow(terminal, at: adjacentRow, count: row.rowCount) else { continue }
            let borders = matchingDividers(row.cells, adjacent.cells, terminal: terminal)
            let left = borders.last(where: { $0 < position.col }).map { $0 + 1 } ?? 0
            let right = borders.first(where: { $0 >= position.col }) ?? terminal.cols
            guard left != 0 || right != terminal.cols else { continue }
            let current = rowText(row.cells, position: position, left: left, right: right, terminal: terminal)
            let uncertain: Bool
            if isEnd {
                // At the canvas edge the fork joins real wraps from column 0.
                guard right < terminal.cols else { continue }
                uncertain = continuation(adjacent.cells, left: left, right: right, terminal: terminal) &&
                    (current.end >= right || (current.end == right - 1 && adjacent.cells[left].width == 2))
            } else {
                if (left == 0 || right == terminal.cols) && row.isWrapped { continue }
                let beforeEnd = reach(adjacent.cells, left: left, right: right, terminal: terminal)
                uncertain = TerminalLinkDetector.find(current.text, target: 0) != nil && !startsWebURL(current.text) && beforeEnd > left &&
                    !divider(adjacent.cells[beforeEnd - 1], terminal: terminal) &&
                    (beforeEnd >= right || (beforeEnd == right - 1 && row.cells[left].width == 2))
            }
            guard uncertain, TerminalLinkDetector.find(current.text, target: current.target) != nil else { continue }
            let context = bounded(current, start: !isEnd, end: isEnd)
            if TerminalLinkDetector.find(context.text, target: context.target,
                truncatedStart: context.truncatedStart, truncatedEnd: context.truncatedEnd) == nil { return true }
        }
        return false
    }

    @MainActor
    static func link(from sender: Any?) -> String? {
        guard let link = (sender as? UICommand)?.propertyList as? String else { return nil }
        return TerminalLinkDetector.validate(link)?.target
    }
}

/// SwiftTerm calls `becomeFirstResponder()` from its own single-tap handler.
/// Surface that transition so the keyboard-dismissal latch clears only
/// for a real focus request, not merely because SwiftUI happened to update
/// while the terminal was still first responder during the hide-button tap.
final class TesseraResponderAwareTerminalView: TerminalView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        symbolsFont = UIFont(name: "SymbolsNFM", size: 13)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        symbolsFont = UIFont(name: "SymbolsNFM", size: 13)
    }

    private var appliedLayoutSize: CGSize?
    private var appliedLayoutGrid: TerminalResizeCoalescer.Size?
    private var appliedGridFrame: CGRect?
    private var pendingLayoutResize: DispatchWorkItem?

    func cancelPendingLayoutResize() {
        pendingLayoutResize?.cancel()
        pendingLayoutResize = nil
    }

    override func layoutTerminalSizeChanged(to newSize: CGSize) {
        cancelPendingLayoutResize()
        guard newSize.width > 0, newSize.height > 0 else { return }
        guard appliedLayoutSize != nil else {
            commitLayoutSize(newSize)
            return
        }
        let grid = TerminalResizeCoalescer.Size(cols: getTerminal().cols, rows: getTerminal().rows)
        // Explicit grid ownership can resize outside layout, so a return to
        // the old bounds must reconcile that too. A new font arrives here as a
        // new cell size under the same bounds and grid.
        guard newSize != appliedLayoutSize || grid != appliedLayoutGrid || getOptimalFrameSize() != appliedGridFrame else { return }
        // Only the cells changed: nothing to wait out but the rest of this
        // pass, in which a host that sizes the view in cells moves its frame.
        let cellsOnly = newSize == appliedLayoutSize && grid == appliedLayoutGrid
        let gridFrame = getOptimalFrameSize()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.bounds.size == newSize else { return }
            self.pendingLayoutResize = nil
            // An explicit font or grid change supersedes this layout proposal.
            guard self.getTerminal().cols == grid.cols, self.getTerminal().rows == grid.rows,
                  self.getOptimalFrameSize() == gridFrame else { return }
            self.commitLayoutSize(newSize)
        }
        pendingLayoutResize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (cellsOnly ? 0 : TerminalResizeCoalescer.settleSeconds), execute: work)
    }

    private func commitLayoutSize(_ size: CGSize) {
        // The bounds already hold the new size; the reader sat in the old.
        let placedUnder = appliedLayoutSize?.height ?? 0
        // The width and cells the columns were fitted to: a new height alone
        // rewraps nothing.
        let rewraps = size.width != appliedLayoutSize?.width || getTerminal().cols != appliedLayoutGrid?.cols
            || getOptimalFrameSize().width != appliedGridFrame?.width
        appliedLayoutSize = size
        let before = readerBeforeChange(placedUnder: placedUnder, rewraps: rewraps)
        let grid = TerminalResizeCoalescer.Size(cols: getTerminal().cols, rows: getTerminal().rows)
        super.layoutTerminalSizeChanged(to: size)
        appliedLayoutGrid = .init(cols: getTerminal().cols, rows: getTerminal().rows)
        appliedGridFrame = getOptimalFrameSize()
        guard appliedLayoutGrid != grid else { return }
        let top = before.anchor.flatMap(readerTop(for:))
        if let top { place(top) }
        if pendingParks > 0 {
            // A host that answers the new grid with its own resize queued
            // another park, measured while the scroller still held the old
            // rows: the place before this change stands for both.
            pendingChange = PendingChange(top: top, geometry: before.geometry)
        } else {
            onGeometryChanged?(before.geometry, geometry())
        }
    }

    /// A grid the host sets outright. SwiftTerm parks the scroller at the
    /// live tail a turn later, even for the grid it already has; the reader
    /// goes back on their row after that. The row is found right after the
    /// change, so output before the park doesn't move it.
    func resizeKeepingReader(cols: Int, rows: Int) {
        let before = readerBeforeChange(rewraps: cols != getTerminal().cols)
        resize(cols: cols, rows: rows)
        pendingChange = PendingChange(top: before.anchor.flatMap(readerTop(for:)), geometry: before.geometry)
    }

    /// SwiftTerm keeps a reader's row in the new font's offsets.
    func setFontKeepingReader(_ newFont: UIFont) {
        // A queued park re-places the reader and reports the whole change,
        // from the geometry before it.
        guard pendingChange == nil else {
            font = newFont
            return
        }
        let reading = pendingParks == 0 && readerTop() != nil
        let before = geometry()
        font = newFont
        // SwiftTerm keeps the top row in the new cells, which puts a reader
        // who was on the live tail above it, where the refit that follows
        // would keep them as one reading history.
        if pendingParks == 0, !reading, !getTerminal().isCurrentBufferAlternate {
            contentOffset.y = max(0, contentSize.height - getOptimalFrameSize().height)
        }
        onGeometryChanged?(before, geometry())
        // A fresh view's first font has no reader for the host to follow.
        if reading { onReaderReplaced?() }
    }

    /// The host's retained reader offset follows a re-placement made here.
    var onReaderReplaced: (() -> Void)?

    /// A host put the reader back in a page it repainted (a tmux rebuild);
    /// `held`: the host held their place through output before the rebuild.
    var onReaderPlaced: ((_ held: Bool) -> Void)?

    /// Whether the host holds the reader's place through output.
    var holdsReader: (() -> Bool)?

    /// A new font or grid, for a place recorded in the old one.
    var onGeometryChanged: ((Geometry, Geometry) -> Void)?

    struct Geometry: Equatable {
        var cellHeight: CGFloat
        var rows: Int
        var cursorRow: Int
        /// Rows above the screen.
        var historyRows: Int
        var alternateScreen: Bool
    }

    private func geometry() -> Geometry {
        let terminal = getTerminal()
        let cell = getOptimalFrameSize().height / CGFloat(max(1, terminal.rows))
        return Geometry(
            cellHeight: cell,
            rows: terminal.rows,
            cursorRow: terminal.getCursorLocation().y,
            historyRows: cell > 0 ? max(0, Int((contentSize.height / cell).rounded()) - terminal.rows) : 0,
            alternateScreen: terminal.isCurrentBufferAlternate
        )
    }

    /// Parks SwiftTerm has queued and not yet made.
    private var pendingParks = 0
    /// Where the reader goes when they are made, and the geometry before the
    /// first of the changes they follow: until SwiftTerm parks, the scroller
    /// still holds the old rows.
    private var pendingChange: PendingChange?

    private struct PendingChange {
        var top: ReaderTop?
        var geometry: Geometry
    }

    private func readerBeforeChange(
        placedUnder height: CGFloat = 0,
        rewraps: Bool
    ) -> (anchor: ReaderAnchor?, geometry: Geometry) {
        if let pendingChange { return (pendingChange.top.flatMap { anchor(for: $0, rewraps: rewraps) }, pendingChange.geometry) }
        let top = pendingParks > 0 ? nil : readerTop(placedUnder: height)
        return (top.flatMap { anchor(for: $0, rewraps: rewraps) }, geometry())
    }

    override func sizeChanged(source: Terminal) {
        pendingParks += 1
        super.sizeChanged(source: source)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingParks -= 1
            guard self.pendingParks == 0, let change = self.pendingChange else { return }
            self.pendingChange = nil
            if let top = change.top { self.place(top) }
            self.onGeometryChanged?(change.geometry, self.geometry())
        }
    }

    /// SwiftTerm parks the scroller at the live tail after every grid change,
    /// so a font change or refit dropped a reader in history at the tail,
    /// where a tmux rebuild then recorded them. A grid change keeps the
    /// cursor's line and the lines above it, but a shorter grid drops the
    /// blank rows below the cursor and a narrower one rewraps lines, so the
    /// reader is kept as the lines from theirs down to the cursor's and the
    /// cells into their line where their top row starts. A new height alone
    /// keeps every row from theirs down to the cursor's: those rows are
    /// enough, and don't walk the transcript's lines.
    private struct ReaderAnchor {
        let columns: Int
        let rowsAboveCursor: Int
        let line: (linesAboveCursor: Int, column: Int)?
        let fraction: CGFloat
    }

    /// The reader's top row, counted as `getScrollInvariantLine` counts so
    /// that rows the scrollback limit trims don't move it, and the part of
    /// it above the view.
    private struct ReaderTop {
        let invariantRow: Int
        let fraction: CGFloat
    }

    /// Nil at the live tail and on the alternate screen. `height`: bounds
    /// the reader was placed under before a refit changed them.
    private func readerTop(placedUnder height: CGFloat = 0) -> ReaderTop? {
        guard let rows = BufferRows(self) else { return nil }
        let tail = contentSize.height - getOptimalFrameSize().height
        // SwiftTerm parks at the grid's tail, a host's clamp at the bounds':
        // a frame taller than its rows leaves a reader between the two. Less
        // than a row above the grid's tail is on it, as SwiftTerm's output
        // rule has it (`historyEdgeOffsetY`), unless the host holds them
        // there through output (a trackpad or VoiceOver page): its next
        // output puts them back, so a new font or grid must keep them too.
        let gridEdge = holdsReader?() == true ? tail - 1 : (tail - rows.cell).nextUp
        guard contentOffset.y < min(contentSize.height - max(bounds.height, height) - 1, gridEdge) else { return nil }
        let row = min(rows.cursor, max(0, Int((contentOffset.y / rows.cell).rounded(.down))))
        return ReaderTop(
            invariantRow: rows.firstInvariantRow + row,
            fraction: min(max(0, contentOffset.y / rows.cell - CGFloat(row)), 1)
        )
    }

    private func anchor(for top: ReaderTop, rewraps: Bool) -> ReaderAnchor? {
        guard let rows = BufferRows(self) else { return nil }
        let row = min(rows.cursor, max(0, top.invariantRow - rows.firstInvariantRow))
        guard rewraps else {
            return ReaderAnchor(columns: rows.columns, rowsAboveCursor: rows.cursor - row, line: nil, fraction: top.fraction)
        }
        let start = rows.lineStart(row)
        var lines = 0
        if start < rows.cursor {
            for later in (start + 1)...rows.cursor where !rows.continuesLine(later) { lines += 1 }
        }
        return ReaderAnchor(
            columns: rows.columns,
            rowsAboveCursor: rows.cursor - row,
            line: (lines, (row - start) * rows.columns),
            fraction: top.fraction
        )
    }

    private func readerTop(for anchor: ReaderAnchor) -> ReaderTop? {
        guard let rows = BufferRows(self) else { return nil }
        // The same columns keep every row from the reader's down to the
        // cursor's; rows the scrollback limit trimmed went from the top.
        guard let line = anchor.line, rows.columns != anchor.columns else {
            return ReaderTop(
                invariantRow: rows.firstInvariantRow + max(0, rows.cursor - anchor.rowsAboveCursor),
                fraction: anchor.fraction
            )
        }
        var start = rows.lineStart(rows.cursor)
        var lines = line.linesAboveCursor
        while lines > 0, start > 0 {
            start = rows.lineStart(start - 1)
            lines -= 1
        }
        var end = start
        while end < rows.cursor, rows.continuesLine(end + 1) { end += 1 }
        return ReaderTop(
            invariantRow: rows.firstInvariantRow + min(end, start + line.column / rows.columns),
            fraction: anchor.fraction
        )
    }

    private func place(_ top: ReaderTop) {
        guard let rows = BufferRows(self) else { return }
        let tail = contentSize.height - getOptimalFrameSize().height
        let offsetY = max(0, (CGFloat(top.invariantRow - rows.firstInvariantRow) + top.fraction) * rows.cell)
        if offsetY < tail - 0.5 { contentOffset.y = offsetY }
        onReaderReplaced?()
    }

    /// The text the reader sees at the top of the view, without its blanks.
    /// A tmux rebuild after a new width repaints history in tmux's rows,
    /// which need not be the ones SwiftTerm rewrapped, but the characters
    /// keep their order.
    struct ReaderText: Equatable {
        let characters: [Character]
        /// Rows from the reader's top row down to the first character's.
        let leadRows: Int
        let fraction: CGFloat
    }

    /// Nil at the live tail, on the alternate screen and above blank rows.
    func readerText() -> ReaderText? {
        guard let rows = BufferRows(self), let top = readerTop() else { return nil }
        let row = top.invariantRow - rows.firstInvariantRow
        var characters: [Character] = []
        var leadRows: Int?
        rowsBelow: for later in row...min(rows.cursor, row + Self.readerTextRows) {
            for character in rows.text(later) where BufferRows.isInk(character) {
                if leadRows == nil { leadRows = later - row }
                characters.append(character)
                if characters.count == Self.readerTextLength { break rowsBelow }
            }
        }
        // A lone prompt sign would match the nearest other one.
        guard let leadRows, characters.count >= Self.readerTextMinimum else { return nil }
        return ReaderText(characters: characters, leadRows: leadRows, fraction: top.fraction)
    }

    private static let readerTextRows = 16
    private static let readerTextLength = 48
    private static let readerTextMinimum = 8

    /// The offset that puts `text` back at the top of the view, where it is
    /// nearest to `estimate` and no farther from it than `distance`; nil
    /// when the transcript doesn't have it there.
    func offsetY(of text: ReaderText, near estimate: CGFloat, within distance: CGFloat) -> CGFloat? {
        guard let rows = BufferRows(self), !text.characters.isEmpty else { return nil }
        let target = Int((estimate / rows.cell).rounded(.down)) + text.leadRows
        let screens = 2 * getTerminal().rows
        let reach = max(screens, Int((distance / rows.cell).rounded(.up)))
        // Nearby first; the whole reach only when that misses.
        for span in reach > screens ? [screens, reach] : [reach] {
            let low = max(0, target - span)
            let high = min(rows.cursor, target + span + Self.readerTextRows)
            if low <= high, let found = rows.row(of: text.characters, in: low...high, nearest: target) {
                return max(0, (CGFloat(found - text.leadRows) + text.fraction) * rows.cell)
            }
        }
        return nil
    }

    /// The last search, which a placement retried before the page grew
    /// would repeat over the same rows.
    private var lastReaderSearch: (text: ReaderText, estimate: CGFloat, height: CGFloat, offsetY: CGFloat?)?

    /// Where a rebuilt page puts a reader recorded at `anchor`: their text,
    /// found near their distance from the tail, else that distance.
    /// `matched` is nil when there was no text to look for.
    func offsetY(
        restoring anchor: InlineTmuxHistoryRequestState.ScrollAnchor,
        text: ReaderText?
    ) -> (offsetY: CGFloat, matched: Bool?) {
        let maxOffsetY = max(0, contentSize.height - bounds.height)
        let distanceY = anchor.restoredOffsetY(newMaxOffsetY: maxOffsetY)
        guard let text else { return (distanceY, nil) }
        let matchedY: CGFloat?
        if let last = lastReaderSearch, last.text == text, last.estimate == distanceY, last.height == contentSize.height {
            matchedY = last.offsetY
        } else {
            matchedY = offsetY(of: text, near: distanceY, within: anchor.distanceFromBottom)
            lastReaderSearch = (text, distanceY, contentSize.height, matchedY)
        }
        return (min(matchedY ?? distanceY, maxOffsetY), matchedY != nil)
    }

    private var firstInvariantRowHint = 0

    /// The primary buffer's rows as SwiftTerm keeps them, row 0 the oldest,
    /// for walking lines. Nil on the alternate screen. These are the live
    /// rows: a synchronized-output frame shows the scroller an older copy,
    /// whose rows the live buffer has kept and added to, so the reader's row
    /// is the same in both, but the cursor is only right in the live one.
    /// Once the scrollback is full, rows the frame scrolled out of it shift
    /// the reader's row by as many until the frame ends.
    private struct BufferRows {
        let terminal: Terminal
        let cell: CGFloat
        let columns: Int
        let cursor: Int
        /// `getScrollInvariantLine`'s row for row 0: it counts the rows the
        /// scrollback limit has trimmed too.
        let firstInvariantRow: Int

        init?(_ view: TesseraResponderAwareTerminalView) {
            let terminal = view.getTerminal()
            let grid = view.getOptimalFrameSize().height
            guard !terminal.isCurrentBufferAlternate, terminal.rows > 0, terminal.cols > 0, grid > 0,
                  let first = Self.firstInvariantRow(terminal, hint: view.firstInvariantRowHint)
            else { return nil }
            view.firstInvariantRowHint = first
            let count = Self.rowCount(terminal, from: first)
            guard count >= terminal.rows else { return nil }
            self.terminal = terminal
            cell = grid / CGFloat(terminal.rows)
            columns = terminal.cols
            cursor = count - terminal.rows + min(max(0, terminal.getCursorLocation().y), terminal.rows - 1)
            firstInvariantRow = first
        }

        /// SwiftTerm keeps at least a screen of rows, from its first
        /// invariant one on: a step of a screen can't pass over them. Rows
        /// the scrollback limit trims move the first one past the hint; a
        /// buffer cleared since starts again below it.
        private static func firstInvariantRow(_ terminal: Terminal, hint: Int) -> Int? {
            func kept(_ row: Int) -> Bool { terminal.getScrollInvariantLine(row: row) != nil }
            let step = terminal.rows
            var found: Int?
            if kept(hint) {
                found = hint
            } else {
                var up = hint, down = 0
                while found == nil {
                    if down < hint, kept(down) {
                        found = down
                    } else if kept(up) {
                        found = up
                    } else {
                        guard up <= Int.max - step else { return nil }
                        up += step
                        down += step
                    }
                }
            }
            guard let found else { return nil }
            // Kept from the first row through `found`, none before it.
            var low = found == hint ? 0 : max(0, found - step), high = found
            while low < high {
                let mid = low + (high - low) / 2
                if kept(mid) { high = mid } else { low = mid + 1 }
            }
            return low
        }

        private static func rowCount(_ terminal: Terminal, from first: Int) -> Int {
            func kept(_ count: Int) -> Bool { terminal.getScrollInvariantLine(row: first + count - 1) != nil }
            var low = 1, high = max(2, terminal.rows)
            while kept(high) {
                guard high <= Int.max / 2 - first else { return high }
                low = high
                high *= 2
            }
            while high - low > 1 {
                let mid = low + (high - low) / 2
                if kept(mid) { low = mid } else { high = mid }
            }
            return low
        }

        private func bufferLine(_ row: Int) -> BufferLine? {
            terminal.getScrollInvariantLine(row: row + firstInvariantRow)
        }

        /// The row's wrap flag, which SwiftTerm's own rewrap keeps lines by.
        func continuesLine(_ row: Int) -> Bool {
            row > 0 && bufferLine(row)?.isWrapped == true
        }

        func lineStart(_ row: Int) -> Int {
            var start = row
            while continuesLine(start) { start -= 1 }
            return start
        }

        /// Not a blank, nor an empty cell.
        static func isInk(_ character: Character) -> Bool {
            !character.isWhitespace && character != "\0"
        }

        func text(_ row: Int) -> String {
            bufferLine(row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        }

        /// The row holding the first character of the occurrence of
        /// `characters`, blanks aside, whose row is nearest to `target`. One
        /// pass (Knuth–Morris–Pratt) that keeps only the rows of the last
        /// `characters.count` characters, however many rows it reads.
        func row(of characters: [Character], in rows: ClosedRange<Int>, nearest target: Int) -> Int? {
            let count = characters.count
            guard count > 0 else { return nil }
            // How much of `characters` still matches after a mismatch.
            var fallback = [Int](repeating: 0, count: count)
            var length = 0
            for index in 1..<count {
                while length > 0, characters[index] != characters[length] { length = fallback[length - 1] }
                if characters[index] == characters[length] { length += 1 }
                fallback[index] = length
            }
            var recentRows = [Int](repeating: 0, count: count)
            var seen = 0
            var matched = 0
            var best: Int?
            for row in rows {
                for character in text(row) where Self.isInk(character) {
                    recentRows[seen % count] = row
                    seen += 1
                    while matched > 0, character != characters[matched] { matched = fallback[matched - 1] }
                    if character == characters[matched] { matched += 1 }
                    guard matched == count else { continue }
                    // The first of the last `count` characters.
                    let start = recentRows[seen % count]
                    if best.map({ abs(start - target) < abs($0 - target) }) ?? true { best = start }
                    matched = fallback[matched - 1]
                }
            }
            return best
        }
    }

    /// SwiftTerm sends a bracketed paste as three writes: opening delimiter,
    /// text, closing delimiter. Each becomes one session command, and the
    /// grid-authority gate decides per command (S5′): a take-over landing
    /// between them would deliver the opening delimiter alone, and the
    /// application would read every later key as pasted text. Collect the
    /// writes and send the paste once, so the gate admits or drops it whole.
    override func paste(_ sender: Any?) {
        guard let delegate = terminalDelegate else { return super.paste(sender) }
        let collector = PasteCollector(forwardingTo: delegate)
        terminalDelegate = collector
        super.paste(sender)
        terminalDelegate = delegate
        if !collector.bytes.isEmpty { send(data: collector.bytes[...]) }
    }

    /// The delegate for the length of one `super.paste`: keeps its writes,
    /// forwards everything else.
    private final class PasteCollector: NSObject, TerminalViewDelegate {
        private let delegate: TerminalViewDelegate
        private(set) var bytes: [UInt8] = []

        init(forwardingTo delegate: TerminalViewDelegate) { self.delegate = delegate }

        func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            delegate.sizeChanged(source: source, newCols: newCols, newRows: newRows)
        }
        func setTerminalTitle(source: TerminalView, title: String) {
            delegate.setTerminalTitle(source: source, title: title)
        }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            delegate.hostCurrentDirectoryUpdate(source: source, directory: directory)
        }
        func scrolled(source: TerminalView, position: Double) {
            delegate.scrolled(source: source, position: position)
        }
        func scrollbackTrimmed(source: TerminalView, points: Double) {
            delegate.scrollbackTrimmed(source: source, points: points)
        }
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            delegate.requestOpenLink(source: source, link: link, params: params)
        }
        func bell(source: TerminalView) { delegate.bell(source: source) }
        func clipboardCopy(source: TerminalView, content: Data) {
            delegate.clipboardCopy(source: source, content: content)
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
            delegate.iTermContent(source: source, content: content)
        }
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            delegate.rangeChanged(source: source, startY: startY, endY: endY)
        }
    }

    private typealias DrawImplementation = @convention(c) (
        AnyObject,
        Selector,
        CGRect
    ) -> Void

    private static let drawSelector = #selector(UIView.draw(_:))
    private static let inheritedDrawImplementation: IMP? = {
        class_getInstanceMethod(TerminalView.self, drawSelector)
            .map(method_getImplementation)
    }()
    /// SwiftTerm's `draw(_:)` override is public but not open, so Swift cannot
    /// override it from the app module. Install a drawing trampoline on this
    /// concrete subclass only (never swizzle TerminalView). Visible surfaces
    /// invoke the inherited implementation exactly once; inactive sessions
    /// retain their emulator state without rasterizing an invisible canvas.
    private static let terminalDrawHookInstalled: Bool = {
        guard inheritedDrawImplementation != nil,
              let inheritedMethod = class_getInstanceMethod(
                TerminalView.self,
                drawSelector
              ),
              let hookMethod = class_getInstanceMethod(
                TesseraResponderAwareTerminalView.self,
                #selector(tesseraLatencyDraw(_:))
              )
        else { return false }
        return class_addMethod(
            TesseraResponderAwareTerminalView.self,
            drawSelector,
            method_getImplementation(hookMethod),
            method_getTypeEncoding(inheritedMethod)
        )
    }()

    private var latencyHost: UUID?
    private var latencyFeedToVisibleDraw: AsyncDeliveryDiagnostics?
    private var latencyFeedToHiddenDraw: AsyncDeliveryDiagnostics?
    private var latencyVisibleDrawCall: AsyncDeliveryDiagnostics?
    private var latencyHiddenDrawCall: AsyncDeliveryDiagnostics?
    private var hasPendingVisibleFeed = false
    private var hasPendingHiddenFeed = false
    private var reportedMetalRendererMode: Bool?
    private let latencyViewID = String(UUID().uuidString.prefix(8))
    private var latencyDiagnosticsEnabled = false
    private(set) var sessionDrawingEnabled = true
#if DEBUG
    private(set) var latencyDrawCallbackEntryCount = 0
    private(set) var latencyDrawForwardedCallCount = 0
    var scrollBenchmarkDrawMilliseconds: [Double] = []
    var scrollBenchmarkRecording = false
#endif

    func setSessionDrawingEnabled(_ enabled: Bool) {
        // UIKit can still invoke draw on an isHidden view. The renderer guard,
        // not the compositing hint, owns suppression. Install before the first
        // container display even when diagnostics are disabled.
        _ = Self.terminalDrawHookInstalled
        guard sessionDrawingEnabled != enabled else { return }
        sessionDrawingEnabled = enabled
        isHidden = !enabled
        if !enabled {
            // Structural single-claimant: a surface the user cannot see must not
            // hold the keyboard. UIKit does NOT resign a hidden first responder,
            // and only one view per window can hold it — so an invisible session
            // that keeps it silently swallows every keystroke meant for the
            // visible terminal. It also satisfies the `hasOtherTextResponder`
            // bail in `restoreKeyboardFocusAfterActivation` (TerminalView is a
            // UITextInput), which then refuses to repair the on-screen terminal.
            if isFirstResponder {
                noteKeyboardDiagnostic("resign-on-hide")
                _ = resignFirstResponderForTransition()
            }
            // A deliberately invisible surface has no pending presentation
            // deadline. Discard diagnostic markers only, never terminal bytes.
            if hasPendingVisibleFeed { latencyFeedToVisibleDraw?.discarded(count: 1) }
            if hasPendingHiddenFeed { latencyFeedToHiddenDraw?.discarded(count: 1) }
            hasPendingVisibleFeed = false
            hasPendingHiddenFeed = false
        } else {
            // Hidden feeds may already have cleared the old dirty-row range.
            // Repaint the current buffer via SwiftTerm's normal CG/Metal
            // scheduler, without replaying output or changing scroll position.
            let terminal = getTerminal()
            if terminal.rows > 0 {
                terminal.refresh(startRow: 0, endRow: terminal.rows - 1)
                feed(text: "")
            }
            setNeedsDisplay(bounds)
        }
        if latencyDiagnosticsEnabled, let latencyHost {
            DiagnosticLogStore.appendSSH("latency-render-visibility host=\(latencyHost.uuidString.prefix(8)) view=\(latencyViewID) drawingEnabled=\(enabled)")
        }
    }

    func bindLatencyDiagnostics(host: UUID) {
        // Drawing visibility is production behavior; these optional metrics
        // remain verbose-only and follow the frozen-lifetime queue policy.
        guard DiagnosticLogStore.isVerboseEnabled else { return }
        guard latencyHost != host || latencyFeedToVisibleDraw == nil else {
            reportRendererModeIfNeeded()
            return
        }
        latencyDiagnosticsEnabled = true
        latencyHost = host
        latencyFeedToVisibleDraw = SessionLatencyDiagnostics.queue(
            host: host,
            stage: "renderer-coregraphics-feed-visible-to-draw view=\(latencyViewID)"
        )
        latencyFeedToHiddenDraw = SessionLatencyDiagnostics.queue(
            host: host,
            stage: "renderer-coregraphics-feed-hidden-to-draw view=\(latencyViewID)"
        )
        latencyVisibleDrawCall = SessionLatencyDiagnostics.queue(
            host: host,
            stage: "renderer-coregraphics-draw-visible-call view=\(latencyViewID)"
        )
        latencyHiddenDrawCall = SessionLatencyDiagnostics.queue(
            host: host,
            stage: "renderer-coregraphics-draw-hidden-call view=\(latencyViewID)"
        )
        _ = Self.terminalDrawHookInstalled
        reportRendererModeIfNeeded()
    }

    func noteLatencyFeed() {
        guard latencyDiagnosticsEnabled, sessionDrawingEnabled else { return }
        reportRendererModeIfNeeded()
        // This subclass trampoline observes SwiftTerm's CoreGraphics callback.
        // If a future configuration opts into Metal, do not leave a false
        // pending claim: its MTKView renderer has a different callback path.
        guard !isUsingMetalRenderer else { return }
        if isLatencySurfaceVisible {
            guard !hasPendingVisibleFeed else { return }
            hasPendingVisibleFeed = true
            latencyFeedToVisibleDraw?.enqueued()
        } else {
            guard !hasPendingHiddenFeed else { return }
            hasPendingHiddenFeed = true
            latencyFeedToHiddenDraw?.enqueued()
        }
    }

    private var isLatencySurfaceVisible: Bool {
        guard window != nil else { return false }
        var ancestor: UIView? = self
        while let current = ancestor {
            if current.isHidden || current.alpha <= 0 || current.layer.opacity <= 0 {
                return false
            }
            ancestor = current.superview
        }
        return true
    }

    private func reportRendererModeIfNeeded() {
        guard latencyDiagnosticsEnabled, let latencyHost else { return }
        let metal = isUsingMetalRenderer
        guard reportedMetalRendererMode != metal else { return }
        reportedMetalRendererMode = metal
        let callback = metal
            ? "unavailable-from-app"
            : (Self.terminalDrawHookInstalled ? "subclass-draw" : "install-failed")
        DiagnosticLogStore.appendSSH(
            "latency-renderer-v3 host=\(latencyHost.uuidString.prefix(8)) mode=\(metal ? "metal" : "coregraphics") callback=\(callback) metric=entry-to-return compositor=unobserved view=\(latencyViewID)"
        )
    }

    /// Objective-C trampoline installed as this subclass's `drawRect:` method.
    /// Calling the captured inherited IMP directly avoids redispatching to the
    /// trampoline and preserves SwiftTerm's exact rendering implementation.
    @objc private func tesseraLatencyDraw(_ dirtyRect: CGRect) {
#if DEBUG
        latencyDrawCallbackEntryCount += 1
#endif
        guard sessionDrawingEnabled else { return }
        if hasPendingVisibleFeed {
            latencyFeedToVisibleDraw?.consumed()
            hasPendingVisibleFeed = false
        }
        if hasPendingHiddenFeed {
            latencyFeedToHiddenDraw?.consumed()
            hasPendingHiddenFeed = false
        }

        let drawCall = latencyDiagnosticsEnabled
            ? (isLatencySurfaceVisible ? latencyVisibleDrawCall : latencyHiddenDrawCall)
            : nil
        drawCall?.enqueued()
        defer { drawCall?.consumed() }

        guard let implementation = Self.inheritedDrawImplementation else {
            return
        }
        let draw = unsafeBitCast(implementation, to: DrawImplementation.self)
#if DEBUG
        latencyDrawForwardedCallCount += 1
        let benchmarkStart = scrollBenchmarkRecording ? CACurrentMediaTime() : 0
#endif
        draw(self, Self.drawSelector, dirtyRect)
#if DEBUG
        if benchmarkStart > 0 {
            scrollBenchmarkDrawMilliseconds.append((CACurrentMediaTime() - benchmarkStart) * 1000)
        }
#endif
    }
    private(set) var agentCursorVisible = true
    override func showCursor(source: Terminal) {
        agentCursorVisible = true
        super.showCursor(source: source)
    }
    override func hideCursor(source: Terminal) {
        agentCursorVisible = false
        super.hideCursor(source: source)
    }
    var onBecameFirstResponder: (() -> Void)?
    var allowsFirstResponderRequest: ((_ fromTerminalTap: Bool) -> Bool)?
    var onWillResignFirstResponder: ((_ forTransition: Bool) -> Void)?
    var onDidResignFirstResponder: ((_ accepted: Bool) -> Void)?
    var onDidMoveToWindow: (() -> Void)?
    private var resigningForTransition = false
    private let shortcutContextID = UUID()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onDidMoveToWindow?() }
        if window == nil { ScreenShortcutContexts.shared.remove(shortcutContextID) }
        else if isFirstResponder {
            ScreenShortcutContexts.shared.activate(shortcutContextID, anchor: self, context: .standard(.terminal), fallback: true)
        }
    }

    /// Session/lifecycle cleanup is temporary focus loss, not a user request
    /// to keep the keyboard hidden. The system hide key uses the override below.
    @discardableResult
    func resignFirstResponderForTransition() -> Bool {
        resigningForTransition = true
        defer { resigningForTransition = false }
        return resignFirstResponder()
    }
    private var keyboardTextInputCount = 0
    var agentScrollBlockingActive = false
    var onAgentScrollBlocked: (() -> Void)?

    /// Tessera's pan owns vertical terminal scrolling. SwiftTerm adds its own
    /// mouse-reporting pan dynamically when a TUI enables mode 1000/1002/1003;
    /// make that recognizer yield to ours so a finger swipe becomes wheel or
    /// arrow semantics instead of a left-button drag. Horizontal drags still
    /// reach SwiftTerm because Tessera's pan rejects them in its delegate.
    weak var semanticScrollGesture: UIPanGestureRecognizer? {
        didSet { wireMousePanPriority() }
    }
    /// SwiftTerm installs its mouse-reporting pan dynamically. UIKit does not
    /// guarantee that failure dependencies are transitive, so that pan must
    /// yield directly to the agent blocker as well as Tessera's semantic pan.
    weak var agentScrollBlockGesture: UIPanGestureRecognizer? {
        didSet {
            wireExistingPansToAgentBlocker()
            wireMousePanPriority()
        }
    }
    weak var discreteScrollGesture: UIPanGestureRecognizer?
    private weak var swiftTermMousePanGesture: UIPanGestureRecognizer?

    var focusOnlyTap: (() -> Void)? {
        didSet { updateFocusOnlyGestures() }
    }
    private var focusTapGesture: UITapGestureRecognizer?
    private var focusDisabledGestures: [UIGestureRecognizer] = []

    private func updateFocusOnlyGestures() {
        if focusTapGesture == nil {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleFocusOnlyTap(_:)))
            tap.cancelsTouchesInView = false
            addGestureRecognizer(tap)
            focusTapGesture = tap
        }
        focusTapGesture?.isEnabled = focusOnlyTap != nil
        if focusOnlyTap == nil {
            focusDisabledGestures.forEach { $0.isEnabled = true }
            focusDisabledGestures.removeAll()
        } else {
            // SwiftTerm's tap/selection recognizers have no delegate. Disable
            // them directly while leaving every scroll owner available.
            for gesture in gestureRecognizers ?? [] where gesture !== focusTapGesture {
                if gesture is UITapGestureRecognizer || gesture is UILongPressGestureRecognizer
                    || (gesture is UIPanGestureRecognizer
                        && gesture !== panGestureRecognizer
                        && gesture !== semanticScrollGesture
                        && gesture !== discreteScrollGesture
                        && gesture !== agentScrollBlockGesture) {
                    if gesture.isEnabled {
                        focusDisabledGestures.append(gesture)
                        gesture.isEnabled = false
                    }
                }
            }
        }
    }

    @objc private func handleFocusOnlyTap(_ gesture: UITapGestureRecognizer) {
        if gesture.state == .ended { focusOnlyTap?() }
    }

    override func becomeFirstResponder() -> Bool {
        guard focusOnlyTap == nil else { return false }
        let wasFirstResponder = isFirstResponder
        let fromTerminalTap = gestureRecognizers?.contains {
            $0 is UITapGestureRecognizer && $0.state == .ended
        } == true
        if !wasFirstResponder, allowsFirstResponderRequest?(fromTerminalTap) == false {
            noteKeyboardDiagnostic("focus-request-denied")
            return false
        }
        let accepted = super.becomeFirstResponder()
        if accepted, !wasFirstResponder {
            keyboardTextInputCount = 0
            noteKeyboardDiagnostic("focus-acquired")
            ScreenShortcutContexts.shared.activate(shortcutContextID, anchor: self, context: .standard(.terminal), fallback: true)
            onBecameFirstResponder?()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let wasFirstResponder = isFirstResponder
        if wasFirstResponder { onWillResignFirstResponder?(resigningForTransition) }
        let accepted = super.resignFirstResponder()
        if wasFirstResponder { onDidResignFirstResponder?(accepted) }
        if accepted, wasFirstResponder {
            noteKeyboardDiagnostic("focus-resigned")
            ScreenShortcutContexts.shared.remove(shortcutContextID)
        }
        return accepted
    }

    override func insertText(_ text: String) {
        if DiagnosticLogStore.isVerboseEnabled {
            keyboardTextInputCount += 1
            if keyboardTextInputCount <= 4 || keyboardTextInputCount.isMultiple(of: 64) {
                noteKeyboardDiagnostic("insert-text bytes=\(text.utf8.count) count=\(keyboardTextInputCount)")
            }
        }
        super.insertText(text)
    }

    /// Content-free breadcrumbs: distinguish UIKit input/focus loss from a
    /// transport rejection without recording characters, commands, or keys.
    func noteKeyboardDiagnostic(_ event: String) {
        guard DiagnosticLogStore.isVerboseEnabled else { return }
        let message = "keyboard-input view=\(latencyViewID) event=\(event) firstResponder=\(isFirstResponder) drawing=\(sessionDrawingEnabled) attached=\(window != nil) keyWindow=\(window?.isKeyWindow == true)"
        DiagnosticLogStore.appendSSH(message)
        NSLog("[Tessera][KeyboardDiag] %@", message)
    }

    /// VoiceOver's vertical page, routed like a reader's own scroll.
    /// UIScrollView's page scroll moved contentOffset behind every reader
    /// hook: the next output snapped back to the tail and a rebuild saw a
    /// reader at the bottom. Returns whether the page moved; the handler
    /// announces the new position.
    var onAccessibilityPageScroll: ((UIAccessibilityScrollDirection) -> Bool)?

    override func accessibilityScroll(
        _ direction: UIAccessibilityScrollDirection
    ) -> Bool {
        guard agentScrollBlockingActive else {
            if direction == .up || direction == .down, let onAccessibilityPageScroll {
                return onAccessibilityPageScroll(direction)
            }
            return super.accessibilityScroll(direction)
        }
        onAgentScrollBlocked?()
        return true
    }

    /// UIScrollView's own pan moves primary history by any vertical component.
    /// The agent blocker takes only vertical-dominant finger pans (horizontal
    /// drags can belong to a full-screen program), so while it is active a
    /// diagonal pan it let pass must not start here either. The alternate
    /// screen has no history for this pan to move.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer,
           agentScrollBlockingActive,
           !getTerminal().isCurrentBufferAlternate {
            onAgentScrollBlocked?()
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    override func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
        super.addGestureRecognizer(gestureRecognizer)
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let agentScrollBlockGesture,
              pan !== agentScrollBlockGesture
        else { return }
        pan.require(toFail: agentScrollBlockGesture)
    }

    override func mouseModeChanged(source: Terminal) {
        let existingGestureIDs = Set(
            (gestureRecognizers ?? []).map(ObjectIdentifier.init)
        )
        super.mouseModeChanged(source: source)

        guard source.mouseMode != .off else {
            swiftTermMousePanGesture = nil
            return
        }

        if swiftTermMousePanGesture?.view !== self {
            swiftTermMousePanGesture = (gestureRecognizers ?? [])
                .compactMap { $0 as? UIPanGestureRecognizer }
                .first { !existingGestureIDs.contains(ObjectIdentifier($0)) }
        }
        wireMousePanPriority()
        updateFocusOnlyGestures()
    }

    private func wireMousePanPriority() {
        guard let swiftTermMousePanGesture else { return }
        if let agentScrollBlockGesture,
           swiftTermMousePanGesture !== agentScrollBlockGesture {
            swiftTermMousePanGesture.require(toFail: agentScrollBlockGesture)
        }
        if let semanticScrollGesture,
           swiftTermMousePanGesture !== semanticScrollGesture {
            swiftTermMousePanGesture.require(toFail: semanticScrollGesture)
        }
    }

    private func wireExistingPansToAgentBlocker() {
        guard let agentScrollBlockGesture else { return }
        for pan in (gestureRecognizers ?? []).compactMap({ $0 as? UIPanGestureRecognizer })
        where pan !== agentScrollBlockGesture {
            pan.require(toFail: agentScrollBlockGesture)
        }
    }
}

final class TesseraTerminalContainer: UIView {

    /// The hosted SwiftTerm view. Pinned to the container's bounds
    /// via Auto Layout so it always fills the container.
    let terminalView: TesseraResponderAwareTerminalView

    /// Invoked when one of the tmux shortcut chords fires. The outer
    /// view sets this up to route shortcuts into the `TmuxController`.
    /// If nil (or the controller is in passthrough mode), all
    /// shortcuts are silent no-ops — matches the "⌘T before tmux has
    /// attached does nothing" expectation.
    var onTmuxShortcut: ((TesseraTmuxShortcut) -> Void)?

    /// When false, native tmux key commands are withdrawn from the
    /// responder chain so degraded mosh sessions can't dispatch stale
    /// tab actions.
    var tmuxShortcutsEnabled = true

    /// User keymap overrides and custom shortcuts. `keyCommands` is rebuilt on
    /// every responder query, so an edit in Settings takes effect on the next
    /// keystroke without re-mounting the terminal. nil falls back to the
    /// shipped defaults.
    var shortcutStore: ShortcutStore?

    /// Invoked when a user-defined shortcut's chord fires. The owner encodes
    /// the shortcut's tokens and writes them to the session — nil means custom
    /// chords are not registered at all.
    var onCustomShortcut: ((CustomShortcut) -> Void)?

    /// True when this surface belongs to a mounted multi-pane grid. Gates the
    /// bare ⌘[/⌘] pane-cycle and ⌘⇧Return zoom chords (which relocated the
    /// session switcher to ⌘⇧K/⌘⇧J) so they no-op on the single-pane shared
    /// terminal and in no-tmux passthrough — only a real grid pane cycles.
    var multiPaneActive = false

    /// Invoked when one of the find shortcut chords fires
    /// (⌘F open, ⌘G next, ⇧⌘G previous). The outer view routes them
    /// into the active `FindController`. Esc is NOT registered here
    /// because esc-as-0x1B must keep flowing to the terminal when the
    /// find bar is closed; the FindBar handles esc itself via SwiftUI
    /// `.onKeyPress(.escape)` while its input has first responder.
    var onFindShortcut: ((TesseraFindShortcut) -> Void)?

    /// Invoked for the session-switcher chords: ⌘K opens the quick-
    /// switch palette; ⌘⇧K/⌘⇧J step to the previous/next session (moved
    /// off the bare brackets, which now cycle panes). The owner translates
    /// these into palette / `SessionSwitcher.step` calls; nil means the
    /// chord is a no-op.
    var onSwitcherShortcut: ((TesseraSwitcherShortcut) -> Void)?

    /// Invoked when ⌘, fires — the platform-standard "open Settings"
    /// chord. The owner routes it to `selectedItem = .settings`. ⌘, is
    /// a convention, not an OS-reserved chord, so iPadOS delivers it to
    /// the app; as punctuation it's matched across the responder chain
    /// before SwiftTerm's first responder can swallow it (same path the
    /// ⌘[/⌘] switcher chords ride). nil means the chord is a no-op.
    var onOpenSettings: (() -> Void)?

    /// Invoked when ⌘⇧A fires. Registered on the terminal container because
    /// SwiftTerm owns first responder while a session is active, so the
    /// SwiftUI-level shortcut alone cannot reliably receive the chord.
    var onOpenAgentCenter: (() -> Void)?

    /// While a hook-proven agent is actively working, the terminal surface
    /// consumes Page Up / Page Down here before SwiftTerm can either move local
    /// scrollback or forward the keys into an alternate-screen app. Pointer and
    /// touch scrolling are guarded by `TerminalSurfaceBound`'s pan recognizer.
    var agentScrollBlockingActive = false
    var onAgentScrollBlocked: (() -> Void)?

    /// Invoked when ⌘⇧E fires — toggles the Remote Files panel. Rides
    /// the same ⌘⇧+letter path as the switcher chords (Shift doesn't
    /// remap the base char, so the command matches from an ancestor
    /// even while SwiftTerm holds first responder). nil = no-op.
    var onFilesShortcut: (() -> Void)?

    /// Invoked when the user picks a path action from the selection
    /// edit menu ("Open in Artifacts" / "Reveal in Files"). Carries the raw
    /// selected text; the owner normalizes and resolves it over the
    /// file bridge. nil hides both items (see canPerformAction).
    var onSelectionPathAction: ((TesseraTerminalSelectionPathAction, String) -> Void)?

    /// ID of the TerminalTheme last installed via `installColors`. Cached so
    /// `TerminalSurfaceBound.applyAppearance` only re-paints the canvas + ANSI
    /// palette when the user actually picks a different theme — avoids a full
    /// repaint on every font-size or cursor-blink tweak in updateUIView.
    var appliedThemeID: String?
    /// `TerminalFontCatalog` id last installed on `view.font`. Cached rather
    /// than re-derived, because `view.font` reports the resolved face and the
    /// system option resolves to a name no catalog id matches.
    var appliedTerminalFontID: String?
    var appliedScrollbackLines: Int?
    /// Whether the canvas was last configured transparent (background-picture
    /// mode) — cached like `appliedThemeID` so applyAppearance only repaints
    /// when the on/off state actually flips.
    var appliedTransparentCanvas: Bool?

    /// Default terminal colors reported for OSC 10/11 queries and used
    /// for iTerm-style minimum contrast adjustment.
    var terminalDefaultBackgroundRGB = 0x000000
    var terminalDefaultForegroundRGB = 0xD4D4D4
    var terminalMinimumContrast = 0.30

    /// Scroll-only hit-testing for the mosh pane-scrollback overlay: the
    /// overlay must scroll natively (its own UIScrollView receives the
    /// trackpad pan) while every click/tap keeps falling through to the
    /// live shared surface underneath, exactly as when the overlay was
    /// hit-test-disabled entirely. `nil` events are treated as non-scroll
    /// on purpose — passing through is the conservative direction (worst
    /// case a scroll also falls through and rides the bridge path).
    var passthroughNonScrollHits = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if passthroughNonScrollHits {
            if event?.type != .scroll { return nil }
            // Non-scrollable content can't move under a native pan (bounces
            // off, offset pinned), so no didScroll would ever fire and the
            // overlay's boundary logic would starve — every scroll over the
            // pane would be dead in both directions. Fall through to the
            // shared surface's bridge path instead: it fetches deeper at
            // the top and dismisses at the bottom, and once a fetch grows
            // the content past one screen the native path takes over on
            // the next gesture.
            if terminalView.contentSize.height <= terminalView.bounds.height + 0.5 {
                return nil
            }
        }
        return super.hitTest(point, with: event)
    }

    override init(frame: CGRect) {
        self.terminalView = TesseraResponderAwareTerminalView(frame: .zero)
        super.init(frame: frame)
        terminalView.setSessionDrawingEnabled(true)
        // SwiftTerm's TerminalView is a UIScrollView whose content is the grid,
        // and it parks the live tail at `contentSize - rows`. UIKit's automatic
        // safe-area adjustment fights that: when the no-resize keyboard layout
        // translates a session up, the surface slides under the notch, UIKit
        // answers with a top content inset and rewrites contentOffset by the
        // same amount — which drops the last rows, the prompt among them, below
        // the visible edge. The grid draws from contentOffset, so a safe-area
        // inset can only ever misplace it.
        terminalView.contentInsetAdjustmentBehavior = .never
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminalView)
        NSLayoutConstraint.activate([
            terminalView.topAnchor.constraint(equalTo: topAnchor),
            terminalView.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminalView.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminalView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // §3 selection path actions. SwiftTerm rebuilds its menu items on
        // every presentation, so the fork exposes `additionalMenuCommands`
        // (appended each show). Per-presentation availability is gated in
        // canPerformAction below: UIKit validates each item against the
        // responder chain, and SwiftTerm's own canPerformAction returns
        // false for foreign selectors, so the walk lands here — the same
        // mechanism the tmux key commands ride (see the class comment).
        terminalView.menuCommandsForLongPress = { [weak terminalView] position in
            guard let terminalView else { return [] }
            return TesseraTerminalLinkMenu.commands(at: position, in: terminalView)
        }
        terminalView.additionalMenuCommands = [
            UICommand(title: String(localized: "Open in Artifacts"), action: #selector(selectionQuickLook(_:))),
            UICommand(title: String(localized: "Reveal in Files"), action: #selector(selectionRevealInFiles(_:))),
        ]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = []

        if agentScrollBlockingActive {
            for binding in [ScreenShortcut.pageUp, .pageDown].flatMap(\.bindings) {
                let command = UIKeyCommand(input: binding.key.keyCommandInput,
                    modifierFlags: binding.modifierFlags, action: #selector(agentScrollPageKeyBlocked))
                command.wantsPriorityOverSystemBehavior = true
                commands.append(command)
            }
        }

        // Every app chord below is generated from `ShortcutAction` + the user's
        // `ShortcutStore` overrides rather than written out here, so the
        // settings editor and the responder chain cannot disagree. The reasons
        // each default chord is what it is moved onto the registry cases — in
        // particular why the session switcher is ⌘⇧K/⌘⇧J and not ⌃Tab, ⌘↑/⌘↓,
        // or ⌘⌥[ (all three tried, all three dropped by iPadOS before the
        // keyCommand could match — see docs/keyboard-interception-research.md).
        //
        // Registry order is `ShortcutAction.allCases`, which is stable: with a
        // user-editable keymap, the array's order stops being an implementation
        // detail and starts deciding which of two overlapping chords wins.
        //
        // A Duo context pane the user last touched holds the browser's focus
        // while this terminal stays first responder. Its chords come first
        // and the terminal's own chords on the same keys step aside; touching
        // the terminal gives them back (`ArtifactsKeyboardFocus`).
        let browserCommands = ArtifactsKeyboardFocus.shared.relay(in: window) == nil ? []
            : ArtifactsBrowserKeyCommands.make(selector: #selector(browserShortcutFired(_:))) { resolvedBinding(for: $0) }
        let browserChords = Set(browserCommands.map(ArtifactsBrowserKeyCommands.Chord.init))
        commands += browserCommands
        for action in ShortcutAction.terminalActions {
            guard let selector = Self.shortcutSelector(for: action),
                  let binding = resolvedBinding(for: action) else { continue }

            if action.isDigitBlock {
                // ⌘1–⌘9 is nine commands sharing one action; the stored binding
                // supplies the modifiers and the digits are fixed.
                for digit in 1...9 {
                    let command = UIKeyCommand(
                        input: "\(digit)",
                        modifierFlags: binding.modifierFlags,
                        action: selector
                    )
                    command.wantsPriorityOverSystemBehavior =
                        action.wantsPriorityOverSystemBehavior
                    guard !browserChords.contains(.init(command)) else { continue }
                    commands.append(command)
                }
                continue
            }

            let command = UIKeyCommand(
                input: binding.key.keyCommandInput,
                modifierFlags: binding.modifierFlags,
                action: selector
            )
            command.wantsPriorityOverSystemBehavior = action.wantsPriorityOverSystemBehavior
            guard !browserChords.contains(.init(command)) else { continue }
            commands.append(command)
        }

        // User-defined shortcuts. All share one selector and carry their
        // identity in `propertyList`, the same shape the ⌘1–9 block uses to
        // avoid nine near-identical methods.
        if let store = shortcutStore, onCustomShortcut != nil {
            for shortcut in store.customShortcuts {
                guard let binding = shortcut.binding else { continue }
                let command = UIKeyCommand(
                    title: shortcut.name,
                    image: nil,
                    action: #selector(customShortcutFired(_:)),
                    input: binding.key.keyCommandInput,
                    modifierFlags: binding.modifierFlags,
                    propertyList: shortcut.id.uuidString
                )
                command.wantsPriorityOverSystemBehavior = true
                guard !browserChords.contains(.init(command)) else { continue }
                commands.append(command)
            }
        }

        // Availability (tmux attached, multi-pane, iPad-only) is still enforced
        // in `canPerformAction` below rather than by withdrawing commands here,
        // so a chord the user rebinds keeps the same gating it always had.

        return commands
    }

    /// Maps a registry action to the container's `@objc` handler. Actions the
    /// terminal doesn't own (new host, connect) return nil and are registered
    /// by their owning SwiftUI view instead.
    static func shortcutSelector(for action: ShortcutAction) -> Selector? {
        switch action {
        case .quickSwitchPalette:  return #selector(switcherOpenPalette)
        case .previousSession:     return #selector(switcherCyclePrevious)
        case .nextSession:         return #selector(switcherCycleNext)
        case .openSettings:        return #selector(openSettings)
        case .toggleAgentCenter:   return #selector(openAgentCenter)
        case .toggleArtifacts:     return #selector(openArtifacts)
        case .toggleFilesPanel:    return #selector(filesToggle)
        case .refreshTerminal:     return #selector(forceRefresh)
        case .findOpen:            return #selector(findOpen)
        case .findNext:            return #selector(findNextMatch)
        case .findPrevious:        return #selector(findPreviousMatch)
        case .tmuxNewWindow:       return #selector(tmuxNewWindow)
        case .tmuxCloseWindow:     return #selector(tmuxKillWindow)
        case .tmuxPreviousWindow:  return #selector(tmuxPreviousWindow)
        case .tmuxNextWindow:      return #selector(tmuxNextWindow)
        case .tmuxSelectWindow:    return #selector(tmuxSelectWindow(_:))
        case .tmuxMoveWindowLeft:  return #selector(tmuxMoveWindowLeft)
        case .tmuxMoveWindowRight: return #selector(tmuxMoveWindowRight)
        case .paneSplitSideBySide: return #selector(tmuxSplitPaneHorizontal)
        case .paneSplitStacked:    return #selector(tmuxSplitPaneVertical)
        case .panePrevious:        return #selector(tmuxPaneCyclePrevious)
        case .paneNext:            return #selector(tmuxPaneCycleNext)
        case .paneZoom:            return #selector(tmuxZoomPane)
        case .newHost, .connect:   return nil
        // The browser's chords belong to the focused browser; a terminal
        // only relays them (`browserShortcutFired`).
        case .browserNewTab, .browserEditAddress, .browserReload, .browserBack, .browserForward,
             .browserCloseTab, .browserReopenTab, .browserPreviousTab, .browserNextTab,
             .browserSelectTab, .browserTabOverview, .browserFind, .browserShareFile:
            return nil
        }
    }

    /// The user's binding, falling back to the shipped default when no store is
    /// injected (previews, harnesses, tests) so behavior is unchanged there.
    /// A present-but-nil override means deliberately unbound — the chord is
    /// simply not registered.
    private func resolvedBinding(for action: ShortcutAction) -> KeyBinding? {
        guard let shortcutStore else { return action.defaultBinding }
        return shortcutStore.binding(for: action)
    }

    /// Selector for user-defined shortcuts, shared by the registered
    /// `UIKeyCommand`s and by on-screen ⌘ chords dispatched through the
    /// responder chain.
    static let customShortcutSelector = #selector(customShortcutFired(_:))

    /// A browser chord relayed to the Duo context pane holding its focus.
    @objc func browserShortcutFired(_ sender: UIKeyCommand) {
        guard let command = ArtifactsBrowserKeyCommands.command(for: sender) else { return }
        ArtifactsKeyboardFocus.shared.relay(in: window)?.fire(command)
    }

    @objc private func customShortcutFired(_ sender: UIKeyCommand) {
        guard let raw = sender.propertyList as? String,
              let id = UUID(uuidString: raw),
              let shortcut = shortcutStore?.customShortcuts.first(where: { $0.id == id })
        else { return }
        onCustomShortcut?(shortcut)
    }

    override func canPerformAction(
        _ action: Selector,
        withSender sender: Any?
    ) -> Bool {
        switch action {
        case #selector(openTerminalLink(_:)), #selector(openTerminalLinkInSafari(_:)), #selector(copyTerminalLink(_:)):
            // UIKit can validate with a nil sender. Only the hook creates
            // these commands; each action rechecks its property-list target.
            return true
        case #selector(browserShortcutFired(_:)):
            guard let relay = ArtifactsKeyboardFocus.shared.relay(in: window) else { return false }
            guard let command = (sender as? UIKeyCommand).flatMap(ArtifactsBrowserKeyCommands.command(for:)) else { return true }
            return relay.available.contains(command)
        case #selector(customShortcutFired(_:)):
            return onCustomShortcut != nil
        case #selector(tmuxNewWindow),
             #selector(tmuxKillWindow),
             #selector(tmuxPreviousWindow),
             #selector(tmuxNextWindow),
             #selector(tmuxMoveWindowLeft),
             #selector(tmuxMoveWindowRight),
             #selector(tmuxSplitPaneHorizontal),
             #selector(tmuxSplitPaneVertical),
             #selector(tmuxSelectWindow(_:)):
            return tmuxShortcutsEnabled
        case #selector(tmuxPaneCyclePrevious),
             #selector(tmuxPaneCycleNext),
             #selector(tmuxZoomPane):
            // Pane-only chords: live only on a mounted grid surface, so the
            // bare ⌘[/⌘] / ⌘⇧Return no-op on the single-pane terminal and in
            // no-tmux passthrough (where they fall through to nothing).
            return tmuxShortcutsEnabled && multiPaneActive
        case #selector(findOpen),
             #selector(findNextMatch),
             #selector(findPreviousMatch):
            return onFindShortcut != nil
        case #selector(switcherOpenPalette),
             #selector(switcherCyclePrevious),
             #selector(switcherCycleNext):
            return onSwitcherShortcut != nil
        case #selector(openSettings):
            return onOpenSettings != nil
        case #selector(openAgentCenter):
            return onOpenAgentCenter != nil
        case #selector(agentScrollPageKeyBlocked):
            return agentScrollBlockingActive && onAgentScrollBlocked != nil
        case #selector(filesToggle):
            return onFilesShortcut != nil
        case #selector(forceRefresh):
            return UIDevice.current.userInterfaceIdiom == .pad
        case #selector(selectionQuickLook(_:)),
             #selector(selectionRevealInFiles(_:)):
            // Only when the selection plausibly IS a path — everyday
            // copy flows must not grow menu clutter. The real existence
            // check (bridge stat) runs when the action fires.
            guard onSelectionPathAction != nil,
                  terminalView.selectionActive,
                  let text = terminalView.getSelection() else { return false }
            return RemotePathResolver.isPlausiblePath(text)
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    @objc func openTerminalLink(_ sender: Any?) {
        guard let link = TesseraTerminalLinkMenu.link(from: sender) else { return }
        terminalView.terminalDelegate?.requestOpenLink(source: terminalView, link: link, params: [:])
    }

    @objc func openTerminalLinkInSafari(_ sender: Any?) {
        guard let link = TesseraTerminalLinkMenu.link(from: sender), !ArtifactsWebPolicy.isLoopback(link), let url = URL(string: link) else { return }
        UIApplication.shared.open(url)
    }

    @objc func copyTerminalLink(_ sender: Any?) {
        guard let link = TesseraTerminalLinkMenu.link(from: sender) else { return }
        terminalView.terminalDelegate?.clipboardCopy(source: terminalView, content: Data(link.utf8))
    }

    @objc private func filesToggle() {
        onFilesShortcut?()
    }

    @objc private func forceRefresh() {
        NotificationCenter.default.post(name: .tesseraForceRefreshTerminal, object: nil)
    }

    @objc private func selectionQuickLook(_ sender: Any?) {
        guard let text = terminalView.getSelection() else { return }
        onSelectionPathAction?(.quickLook, text)
    }

    @objc private func selectionRevealInFiles(_ sender: Any?) {
        guard let text = terminalView.getSelection() else { return }
        onSelectionPathAction?(.reveal, text)
    }

    @objc private func tmuxNewWindow() {
        onTmuxShortcut?(.newWindow)
    }

    @objc private func tmuxKillWindow() {
        onTmuxShortcut?(.killCurrentWindow)
    }

    @objc private func tmuxPreviousWindow() {
        onTmuxShortcut?(.previousWindow)
    }

    @objc private func tmuxNextWindow() {
        onTmuxShortcut?(.nextWindow)
    }

    @objc private func tmuxMoveWindowLeft() {
        onTmuxShortcut?(.moveWindowLeft)
    }

    @objc private func tmuxMoveWindowRight() {
        onTmuxShortcut?(.moveWindowRight)
    }

    @objc private func tmuxSplitPaneHorizontal() {
        onTmuxShortcut?(.splitPaneHorizontal)
    }

    @objc private func tmuxSplitPaneVertical() {
        onTmuxShortcut?(.splitPaneVertical)
    }

    @objc private func tmuxPaneCyclePrevious() {
        onTmuxShortcut?(.cyclePanePrevious)
    }

    @objc private func tmuxPaneCycleNext() {
        onTmuxShortcut?(.cyclePaneNext)
    }

    @objc private func tmuxZoomPane() {
        onTmuxShortcut?(.zoomPane)
    }

    @objc private func tmuxSelectWindow(_ sender: UIKeyCommand) {
        // sender.input carries the digit that fired the command. We
        // only register "1".."9" so the guards are defensive, not
        // load-bearing, but cheap.
        guard let input = sender.input,
              let n = Int(input),
              (1...9).contains(n)
        else { return }
        onTmuxShortcut?(.selectWindow(position: n))
    }

    @objc private func findOpen() {
        onFindShortcut?(.open)
    }

    @objc private func findNextMatch() {
        onFindShortcut?(.next)
    }

    @objc private func findPreviousMatch() {
        onFindShortcut?(.previous)
    }

    @objc private func switcherOpenPalette() {
        onSwitcherShortcut?(.openPalette)
    }

    @objc private func switcherCyclePrevious() {
        onSwitcherShortcut?(.cyclePrevious)
    }

    @objc private func switcherCycleNext() {
        onSwitcherShortcut?(.cycleNext)
    }

    @objc private func openSettings() {
        onOpenSettings?()
    }

    @objc private func openAgentCenter() {
        onOpenAgentCenter?()
    }

    @objc private func agentScrollPageKeyBlocked() {
        onAgentScrollBlocked?()
    }

}

/// Applies an iTerm-style minimum contrast floor to truecolor foreground SGR.
/// OSC 10/11 reporting should give applications the right colors up front;
/// this keeps already-emitted low-contrast truecolor text readable.
struct TerminalOutputContrastFilter {
    private var pendingControlBytes: [UInt8] = []
    private var state = RenderState()

    mutating func process(
        _ bytes: ArraySlice<UInt8>,
        defaultBackgroundRGB: Int,
        defaultForegroundRGB: Int,
        minimumContrast: Double
    ) -> ArraySlice<UInt8> {
        guard !bytes.isEmpty else { return bytes }

        // Printable output cannot change the tracked SGR background. Borrow
        // the caller's slice directly instead of copying it into both input
        // and output arrays. Any pending control prefix, ESC sequence, or C1
        // CSI stays on the streaming parser path below.
        if pendingControlBytes.isEmpty,
           !bytes.contains(where: { $0 == 0x1B || $0 == 0x9B }) {
            return bytes
        }

        var input = pendingControlBytes
        input.append(contentsOf: bytes)
        pendingControlBytes.removeAll(keepingCapacity: true)

        let defaultBackground = TerminalRGB(rgb: defaultBackgroundRGB)
        let defaultForeground = TerminalRGB(rgb: defaultForegroundRGB)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)

        var index = 0
        while index < input.count {
            let byte = input[index]
            if byte == 0x1B {
                guard index + 1 < input.count else {
                    pendingControlBytes = Array(input[index...])
                    break
                }

                let next = input[index + 1]
                if next == 0x5B {
                    guard let finalIndex = Self.csiFinalIndex(in: input, startingAt: index + 2) else {
                        pendingControlBytes = Array(input[index...])
                        break
                    }
                    output.append(contentsOf: input[index...(index + 1)])
                    if input[finalIndex] == 0x6D {
                        output.append(contentsOf: rewriteSGRPayload(
                            input[(index + 2)..<finalIndex],
                            defaultBackground: defaultBackground,
                            defaultForeground: defaultForeground,
                            minimumContrast: minimumContrast
                        ))
                    } else {
                        output.append(contentsOf: input[(index + 2)..<finalIndex])
                    }
                    output.append(input[finalIndex])
                    index = finalIndex + 1
                    continue
                }

                if next == 0x5D {
                    guard let terminatorIndex = Self.oscTerminatorIndex(in: input, startingAt: index + 2) else {
                        pendingControlBytes = Array(input[index...])
                        break
                    }
                    output.append(contentsOf: input[index...terminatorIndex])
                    index = terminatorIndex + 1
                    continue
                }

                output.append(contentsOf: input[index...(index + 1)])
                index += 2
                continue
            }

            if byte == 0x9B {
                guard let finalIndex = Self.csiFinalIndex(in: input, startingAt: index + 1) else {
                    pendingControlBytes = Array(input[index...])
                    break
                }
                output.append(byte)
                if input[finalIndex] == 0x6D {
                    output.append(contentsOf: rewriteSGRPayload(
                        input[(index + 1)..<finalIndex],
                        defaultBackground: defaultBackground,
                        defaultForeground: defaultForeground,
                        minimumContrast: minimumContrast
                    ))
                } else {
                    output.append(contentsOf: input[(index + 1)..<finalIndex])
                }
                output.append(input[finalIndex])
                index = finalIndex + 1
                continue
            }

            output.append(byte)
            index += 1
        }

        return output[...]
    }

    private mutating func rewriteSGRPayload(
        _ payload: ArraySlice<UInt8>,
        defaultBackground: TerminalRGB,
        defaultForeground: TerminalRGB,
        minimumContrast: Double
    ) -> [UInt8] {
        guard var parameters = Self.sgrParameters(payload) else {
            return Array(payload)
        }

        let backgroundForForeground = state.backgroundAfterApplying(parameters)
            ?? defaultBackground
        var didRewrite = false
        var index = 0

        while index < parameters.count {
            let parameter = parameters[index]
            switch parameter {
            case 0:
                state.background = nil
            case 40...47, 100...107, 49:
                state.background = nil
            case 38, 48:
                let isForeground = parameter == 38
                guard index + 1 < parameters.count else { break }
                let mode = parameters[index + 1]
                if mode == 2, index + 4 < parameters.count {
                    let rgb = TerminalRGB(
                        red: parameters[index + 2],
                        green: parameters[index + 3],
                        blue: parameters[index + 4]
                    )
                    if isForeground {
                        let adjusted = Self.adjustedForeground(
                            rgb,
                            background: backgroundForForeground,
                            defaultForeground: defaultForeground,
                            minimumContrast: minimumContrast
                        )
                        if adjusted != rgb {
                            parameters[index + 2] = adjusted.red
                            parameters[index + 3] = adjusted.green
                            parameters[index + 4] = adjusted.blue
                            didRewrite = true
                        }
                    } else {
                        state.background = rgb
                    }
                    index += 4
                } else if mode == 5, index + 2 < parameters.count {
                    if !isForeground {
                        state.background = nil
                    }
                    index += 2
                } else {
                    index += 1
                }
            default:
                break
            }
            index += 1
        }

        guard didRewrite else { return Array(payload) }
        return Array(parameters.map(String.init).joined(separator: ";").utf8)
    }

    private static func adjustedForeground(
        _ foreground: TerminalRGB,
        background: TerminalRGB,
        defaultForeground: TerminalRGB,
        minimumContrast: Double
    ) -> TerminalRGB {
        let floor = max(0.0, min(1.0, minimumContrast))
        guard floor > 0 else { return foreground }

        let signedDelta = foreground.brightness - background.brightness
        let distance = abs(signedDelta)
        guard distance < floor else { return foreground }

        var direction: Double
        if abs(signedDelta) > 0.0001 {
            direction = signedDelta > 0 ? 1.0 : -1.0
        } else {
            direction = defaultForeground.brightness >= background.brightness ? 1.0 : -1.0
        }

        var maxDistance = direction > 0 ? 1.0 - background.brightness : background.brightness
        if maxDistance < floor {
            direction = -direction
            maxDistance = direction > 0 ? 1.0 - background.brightness : background.brightness
        }

        let preservedVariation = min(0.08, distance * 0.25)
        let targetDistance = min(maxDistance, floor + preservedVariation)
        let adjusted = foreground.movingBrightness(
            toward: background.brightness + direction * targetDistance
        )
        return adjusted == background ? defaultForeground : adjusted
    }

    private static func sgrParameters(_ payload: ArraySlice<UInt8>) -> [Int]? {
        let raw = String(decoding: payload, as: UTF8.self)
        guard !raw.isEmpty else { return [0] }

        var parameters: [Int] = []
        for token in raw.replacingOccurrences(of: ":", with: ";")
            .split(separator: ";", omittingEmptySubsequences: false) {
            if token.isEmpty {
                parameters.append(0)
            } else if let value = Int(token) {
                parameters.append(value)
            } else {
                return nil
            }
        }
        return parameters.isEmpty ? [0] : parameters
    }

    private static func csiFinalIndex(in bytes: [UInt8], startingAt start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if (0x40...0x7E).contains(bytes[index]) {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func oscTerminatorIndex(in bytes: [UInt8], startingAt start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if bytes[index] == 0x07 {
                return index
            }
            if bytes[index] == 0x1B,
               index + 1 < bytes.count,
               bytes[index + 1] == 0x5C {
                return index + 1
            }
            index += 1
        }
        return nil
    }

    private struct RenderState {
        var background: TerminalRGB?

        func backgroundAfterApplying(_ parameters: [Int]) -> TerminalRGB? {
            var nextBackground = background
            var index = 0
            while index < parameters.count {
                switch parameters[index] {
                case 0, 40...47, 100...107, 49:
                    nextBackground = nil
                case 48:
                    guard index + 1 < parameters.count else { break }
                    let mode = parameters[index + 1]
                    if mode == 2, index + 4 < parameters.count {
                        nextBackground = TerminalRGB(
                            red: parameters[index + 2],
                            green: parameters[index + 3],
                            blue: parameters[index + 4]
                        )
                        index += 4
                    } else if mode == 5, index + 2 < parameters.count {
                        nextBackground = nil
                        index += 2
                    } else {
                        index += 1
                    }
                default:
                    break
                }
                index += 1
            }
            return nextBackground
        }
    }

    private struct TerminalRGB: Equatable {
        let red: Int
        let green: Int
        let blue: Int

        init(red: Int, green: Int, blue: Int) {
            self.red = Self.clamped(red)
            self.green = Self.clamped(green)
            self.blue = Self.clamped(blue)
        }

        init(rgb: Int) {
            self.init(
                red: (rgb >> 16) & 0xFF,
                green: (rgb >> 8) & 0xFF,
                blue: rgb & 0xFF
            )
        }

        var brightness: Double {
            (0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)) / 255.0
        }

        func movingBrightness(toward targetBrightness: Double) -> TerminalRGB {
            let current = brightness
            guard abs(targetBrightness - current) > 0.0001 else { return self }

            let target = max(0.0, min(1.0, targetBrightness))
            if target > current {
                let amount = (target - current) / max(0.0001, 1.0 - current)
                return mixed(toward: TerminalRGB(red: 255, green: 255, blue: 255), amount: amount)
            } else {
                let amount = (current - target) / max(0.0001, current)
                return mixed(toward: TerminalRGB(red: 0, green: 0, blue: 0), amount: amount)
            }
        }

        private func mixed(toward target: TerminalRGB, amount rawAmount: Double) -> TerminalRGB {
            let amount = max(0.0, min(1.0, rawAmount))
            return TerminalRGB(
                red: Int((Double(red) + Double(target.red - red) * amount).rounded()),
                green: Int((Double(green) + Double(target.green - green) * amount).rounded()),
                blue: Int((Double(blue) + Double(target.blue - blue) * amount).rounded())
            )
        }

        private static func clamped(_ value: Int) -> Int {
            max(0, min(255, value))
        }
    }
}

enum TerminalOSCColorResponseRewriter {
    struct Result {
        let bytes: [UInt8]
        let isColorQueryResponse: Bool
    }

    static func rewriteColorQueryResponse(
        _ data: ArraySlice<UInt8>,
        defaultForegroundRGB: Int,
        defaultBackgroundRGB: Int
    ) -> Result {
        let bytes = Array(data)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var didRewrite = false
        var index = 0

        while index < bytes.count {
            guard let sequence = oscSequence(in: bytes, startingAt: index) else {
                output.append(bytes[index])
                index += 1
                continue
            }

            if sequence.start > index {
                output.append(contentsOf: bytes[index..<sequence.start])
            }

            if let rewritten = rewriteSingleOSCResponse(
                bytes[sequence.payload],
                defaultForegroundRGB: defaultForegroundRGB,
                defaultBackgroundRGB: defaultBackgroundRGB
            ) {
                output.append(contentsOf: rewritten)
                didRewrite = true
            } else {
                output.append(contentsOf: bytes[sequence.start..<sequence.end])
            }
            index = sequence.end
        }

        guard didRewrite else {
            return Result(bytes: bytes, isColorQueryResponse: false)
        }
        return Result(bytes: output, isColorQueryResponse: true)
    }

    private static func rewriteSingleOSCResponse(
        _ payloadBytes: ArraySlice<UInt8>,
        defaultForegroundRGB: Int,
        defaultBackgroundRGB: Int
    ) -> [UInt8]? {
        guard let payload = String(bytes: payloadBytes, encoding: .ascii),
              let separator = payload.firstIndex(of: ";"),
              payload[payload.index(after: separator)...].hasPrefix("rgb:")
        else { return nil }

        switch payload[..<separator] {
        case "10":
            return oscResponse(code: 10, rgb: defaultForegroundRGB)
        case "11":
            return oscResponse(code: 11, rgb: defaultBackgroundRGB)
        default:
            return nil
        }
    }

    private struct OSCSequence {
        let start: Int
        let payload: Range<Int>
        let end: Int
    }

    private static func oscSequence(in bytes: [UInt8], startingAt start: Int) -> OSCSequence? {
        var index = start
        while index < bytes.count {
            if bytes[index] == 0x9D
                || (bytes[index] == 0x1B
                    && index + 1 < bytes.count
                    && bytes[index + 1] == 0x5D) {
                break
            }
            index += 1
        }
        guard index < bytes.count else { return nil }

        let payloadStart: Int
        if bytes[index] == 0x1B {
            payloadStart = index + 2
        } else {
            payloadStart = index + 1
        }

        var terminator = payloadStart
        while terminator < bytes.count {
            if bytes[terminator] == 0x07 || bytes[terminator] == 0x9C {
                return OSCSequence(
                    start: index,
                    payload: payloadStart..<terminator,
                    end: terminator + 1
                )
            }
            if bytes[terminator] == 0x1B,
               terminator + 1 < bytes.count,
               bytes[terminator + 1] == 0x5C {
                return OSCSequence(
                    start: index,
                    payload: payloadStart..<terminator,
                    end: terminator + 2
                )
            }
            terminator += 1
        }
        return nil
    }

    private static func oscResponse(code: Int, rgb: Int) -> [UInt8] {
        Array("\u{1B}]\(code);\(xColor(rgb: rgb))\u{1B}\\".utf8)
    }

    private static func xColor(rgb: Int) -> String {
        let red = (rgb >> 16) & 0xFF
        let green = (rgb >> 8) & 0xFF
        let blue = rgb & 0xFF
        return String(
            format: "rgb:%02x%02x/%02x%02x/%02x%02x",
            red, red,
            green, green,
            blue, blue
        )
    }
}

@MainActor
final class TerminalOSCColorQueryResponder {
    private var states: [String: StreamState] = [:]

    func responses(
        for data: ArraySlice<UInt8>,
        streamID: String,
        defaultForegroundRGB: Int,
        defaultBackgroundRGB: Int
    ) -> [UInt8] {
        var state = states[streamID] ?? StreamState()
        let response = state.responses(
            for: data,
            defaultForegroundRGB: defaultForegroundRGB,
            defaultBackgroundRGB: defaultBackgroundRGB
        )
        states[streamID] = state
        return response
    }

    private struct StreamState {
        private var pendingControlBytes: [UInt8] = []

        /// Backstop for the carry-over buffer. A pending tail longer than any
        /// real color query is never going to complete into one — dropping it
        /// only costs a response to a query no real program sends. Without the
        /// cap, a falsely detected OSC start poisons the stream: every later
        /// chunk prepends and rescans an ever-growing pending buffer, which
        /// measured ~8ms per %output message until a stray terminator byte
        /// happened to flush it.
        private static let maximumPendingBytes = 256

        mutating func responses(
            for data: ArraySlice<UInt8>,
            defaultForegroundRGB: Int,
            defaultBackgroundRGB: Int
        ) -> [UInt8] {
            var bytes = pendingControlBytes
            bytes.append(contentsOf: data)
            pendingControlBytes.removeAll(keepingCapacity: true)
            defer {
                if pendingControlBytes.count > Self.maximumPendingBytes {
                    pendingControlBytes.removeAll(keepingCapacity: true)
                }
            }

            var response: [UInt8] = []
            var index = 0
            while index < bytes.count {
                guard let sequence = Self.oscSequence(in: bytes, startingAt: index) else {
                    let tail = bytes[index...]
                    if let oscStart = Self.incompleteOSCStart(in: tail) {
                        pendingControlBytes = Array(bytes[oscStart...])
                    } else if Self.isIncompleteControlTail(tail) {
                        // Carry only the trailing control bytes, never the
                        // prose before them — a long prose tail ending in a
                        // query's leading ESC would otherwise trip the
                        // pending cap below and silently drop the query.
                        pendingControlBytes = Self.controlTailSuffix(of: tail)
                    }
                    break
                }

                if sequence.start > index,
                   Self.isIncompleteControlTail(bytes[index..<sequence.start]) {
                    pendingControlBytes = Self.controlTailSuffix(
                        of: bytes[index..<sequence.start]
                    )
                    break
                }

                let payload = String(decoding: bytes[sequence.payload], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch payload {
                case "10;?":
                    response.append(contentsOf: Self.oscResponse(
                        code: 10,
                        rgb: defaultForegroundRGB
                    ))
                case "11;?":
                    response.append(contentsOf: Self.oscResponse(
                        code: 11,
                        rgb: defaultBackgroundRGB
                    ))
                default:
                    break
                }
                index = sequence.end
            }
            return response
        }

        private struct OSCSequence {
            let start: Int
            let payload: Range<Int>
            let end: Int
        }

        private static func oscSequence(in bytes: [UInt8], startingAt start: Int) -> OSCSequence? {
            // Hot path: this find-start scan covers every byte of every
            // `%output` payload, so it runs on a raw pointer instead of
            // bounds-checked subscripts (which are unoptimized calls in
            // Debug builds).
            //
            // Deliberately 7-bit only: the C1 forms 0x9D (OSC) and 0x9C (ST)
            // are also ordinary UTF-8 continuation bytes — curly quotes are
            // E2 80 9C / E2 80 9D — so treating them as control bytes opened
            // phantom OSCs mid-prose and buffered arbitrary text as a
            // "pending query". Programs that query colors use ESC ] … BEL/ESC\.
            let index = bytes.withUnsafeBufferPointer { buffer -> Int in
                var i = start
                let count = buffer.count
                while i < count {
                    if buffer[i] == 0x1B, i + 1 < count, buffer[i + 1] == 0x5D { break }
                    i += 1
                }
                return i
            }
            guard index < bytes.count else { return nil }

            let payloadStart = index + 2
            var terminator = payloadStart
            while terminator < bytes.count {
                if bytes[terminator] == 0x07 {
                    return OSCSequence(
                        start: index,
                        payload: payloadStart..<terminator,
                        end: terminator + 1
                    )
                }
                if bytes[terminator] == 0x1B,
                   terminator + 1 < bytes.count,
                   bytes[terminator + 1] == 0x5C {
                    return OSCSequence(
                        start: index,
                        payload: payloadStart..<terminator,
                        end: terminator + 2
                    )
                }
                terminator += 1
            }
            return nil
        }

        private static func incompleteOSCStart(in bytes: ArraySlice<UInt8>) -> Int? {
            // Hot path companion to `oscSequence` — raw-pointer scan, with
            // positions mapped back to the slice's index space. 7-bit ESC ]
            // only, for the same reason as `oscSequence`.
            let base = bytes.startIndex
            return bytes.withUnsafeBufferPointer { buffer -> Int? in
                var i = 0
                let count = buffer.count
                while i < count {
                    if buffer[i] == 0x1B, i + 1 < count, buffer[i + 1] == 0x5D {
                        return base + i
                    }
                    i += 1
                }
                return nil
            }
        }

        private static func isIncompleteControlTail(_ bytes: ArraySlice<UInt8>) -> Bool {
            guard !bytes.isEmpty else { return false }
            if bytes.last == 0x1B { return true }
            if bytes.count >= 2 {
                let tail = Array(bytes.suffix(2))
                return tail[0] == 0x1B && tail[1] == 0x5D
            }
            return false
        }

        /// The 1–2 control bytes that make `isIncompleteControlTail` true —
        /// the only part of the tail that can combine with the next chunk
        /// into an OSC start. Anything before them is prose that provably
        /// contains no `ESC ]` and must not count against the pending cap.
        private static func controlTailSuffix(of bytes: ArraySlice<UInt8>) -> [UInt8] {
            Array(bytes.suffix(bytes.last == 0x1B ? 1 : 2))
        }

        private static func oscResponse(code: Int, rgb: Int) -> [UInt8] {
            Array("\u{1B}]\(code);\(xColor(rgb: rgb))\u{1B}\\".utf8)
        }

        private static func xColor(rgb: Int) -> String {
            let red = (rgb >> 16) & 0xFF
            let green = (rgb >> 8) & 0xFF
            let blue = rgb & 0xFF
            return String(
                format: "rgb:%02x%02x/%02x%02x/%02x%02x",
                red, red,
                green, green,
                blue, blue
            )
        }
    }
}

/// Discriminator for tmux keyboard shortcuts fired from the terminal
/// container. The view stays ignorant of the `TmuxController` API —
/// the owner translates these cases into control-mode commands.
enum TesseraTmuxShortcut {
    case newWindow
    case killCurrentWindow
    case previousWindow
    case nextWindow
    case moveWindowLeft
    case moveWindowRight
    case splitPaneHorizontal
    case splitPaneVertical
    case cyclePaneNext
    case cyclePanePrevious
    case zoomPane
    case selectWindow(position: Int)
}

/// Discriminator for find-in-scrollback shortcuts (§R4.6). The
/// container stays ignorant of FindController — the owner forwards
/// each case into `controller.open()` / `next()` / `previous()`.
enum TesseraFindShortcut {
    case open
    case next
    case previous
}

/// Discriminator for session-switcher chords. `openPalette` is the
/// ⌘K quick switcher; `cyclePrevious` (⌘⇧K) and `cycleNext` (⌘⇧J) step
/// to the neighbouring session in sidebar order. Each press is an
/// immediate switch — no hold-to-cycle, no settle timer. The owner
/// resolves the target via `SessionSwitcher.step`. (The bare ⌘[/⌘]
/// brackets were reassigned to in-window pane cycling.)
enum TesseraSwitcherShortcut {
    case openPalette
    case cyclePrevious
    case cycleNext
}

/// Terminal-special hardware keys routed directly by the app instead
/// of allowing SwiftTerm to interpret them as local UI actions.
enum TesseraTerminalHardwareKey {
    case pageUp
    case pageDown

    var escapeSequence: [UInt8] {
        switch self {
        case .pageUp:
            return [0x1B, 0x5B, 0x35, 0x7E]
        case .pageDown:
            return [0x1B, 0x5B, 0x36, 0x7E]
        }
    }
}

/// Converts SwiftTerm's enhanced keyboard encodings back to the legacy bytes
/// readline-oriented shells and terminal apps expect.
enum TerminalInputNormalizer {
    static func normalizeInput(
        _ data: ArraySlice<UInt8>,
        naturalTextEditingEnabled: Bool = true,
        commandKeyActive: Bool = false
    ) -> [UInt8] {
        normalizeCompleteInput(
            Array(data),
            naturalTextEditingEnabled: naturalTextEditingEnabled,
            commandKeyActive: commandKeyActive
        )
    }

    static func normalizeInput(
        _ data: ArraySlice<UInt8>,
        pending: inout [UInt8],
        naturalTextEditingEnabled: Bool = true,
        commandKeyActive: Bool = false
    ) -> [UInt8] {
        var bytes = pending
        bytes.append(contentsOf: data)
        pending.removeAll(keepingCapacity: true)

        var output: [UInt8] = []
        var index = 0

        while index < bytes.count {
            if naturalTextEditingEnabled,
               commandKeyActive,
               isRawBackspaceByte(bytes[index]) {
                output.append(0x15)
                index += 1
                continue
            }

            if naturalTextEditingEnabled,
               commandKeyActive,
               let commandMovement = naturalCommandEscapeBytes(in: bytes, startingAt: index) {
                output.append(contentsOf: commandMovement.bytes)
                index = commandMovement.endIndex + 1
                continue
            }

            guard bytes[index] == 0x1B,
                  index + 1 < bytes.count,
                  bytes[index + 1] == 0x5B
            else {
                output.append(bytes[index])
                index += 1
                continue
            }

            guard let finalIndex = completeCSIEndIndex(in: bytes, startingAt: index) else {
                if isIncompleteCSIPrefix(ArraySlice(bytes[index..<bytes.count])) {
                    pending.append(contentsOf: bytes[index..<bytes.count])
                    break
                }

                output.append(bytes[index])
                index += 1
                continue
            }

            let sequence = ArraySlice(bytes[index...finalIndex])
            output.append(contentsOf: normalizeCompleteInput(
                sequence,
                naturalTextEditingEnabled: naturalTextEditingEnabled,
                commandKeyActive: commandKeyActive
            ))
            index = finalIndex + 1
        }

        return output
    }

    private static func normalizeCompleteInput(
        _ data: ArraySlice<UInt8>,
        naturalTextEditingEnabled: Bool,
        commandKeyActive: Bool
    ) -> [UInt8] {
        if naturalTextEditingEnabled,
           commandKeyActive,
           let commandMovement = naturalCommandEscapeBytes(forExactInput: data) {
            return commandMovement
        }

        if naturalTextEditingEnabled,
           commandKeyActive,
           data.count == 1,
           let byte = data.first,
           isRawBackspaceByte(byte) {
            return [0x15]
        }

        return legacyControlBytes(forExactCSIu: data)
            ?? (naturalTextEditingEnabled
                ? naturalTextEditingBytes(forExactCSI: data, commandKeyActive: commandKeyActive)
                : nil)
            ?? Array(data)
    }

    private static func normalizeCompleteInput(
        _ bytes: [UInt8],
        naturalTextEditingEnabled: Bool,
        commandKeyActive: Bool
    ) -> [UInt8] {
        normalizeCompleteInput(
            bytes[...],
            naturalTextEditingEnabled: naturalTextEditingEnabled,
            commandKeyActive: commandKeyActive
        )
    }

    private static func legacyControlBytes(forExactCSIu data: ArraySlice<UInt8>) -> [UInt8]? {
        guard let sequence = parseExactCSI(data),
              sequence.final == 0x75
        else { return nil }

        guard let keyCode = sequence.leadingNumber,
              let modifier = sequence.modifier
        else { return nil }

        let rawModifiers = modifier.value - 1
        let ctrlBit = 1 << 2
        let nonLegacyModifierBits = (1 << 0) | (1 << 1) | (1 << 3) | (1 << 4) | (1 << 5)
        guard rawModifiers & ctrlBit != 0,
              rawModifiers & nonLegacyModifierBits == 0
        else { return nil }

        let eventType = parseEventType(in: sequence.body, afterModifierFieldEndingAt: modifier.endIndex)
        if eventType == 3 {
            return []
        }
        guard eventType == nil || eventType == 1 || eventType == 2 else { return nil }
        guard let byte = legacyControlByte(for: keyCode) else { return nil }
        return [byte]
    }

    private static func naturalTextEditingBytes(
        forExactCSI data: ArraySlice<UInt8>,
        commandKeyActive: Bool
    ) -> [UInt8]? {
        guard let sequence = parseExactCSI(data) else { return nil }

        switch sequence.final {
        case 0x43, 0x44: // right / left arrow
            if commandKeyActive,
               let bytes = naturalCommandArrowBytes(for: sequence) {
                return bytes
            }
            return naturalArrowBytes(for: sequence)
        case 0x75: // CSI u
            return naturalCSIuBytes(for: sequence)
        default:
            return nil
        }
    }

    private static func naturalCommandEscapeBytes(forExactInput data: ArraySlice<UInt8>) -> [UInt8]? {
        let bytes = Array(data)
        guard let match = naturalCommandEscapeBytes(in: bytes, startingAt: 0),
              match.endIndex == bytes.count - 1
        else { return nil }
        return match.bytes
    }

    private static func naturalCommandEscapeBytes(
        in bytes: [UInt8],
        startingAt index: Int
    ) -> (endIndex: Int, bytes: [UInt8])? {
        guard index + 1 < bytes.count,
              bytes[index] == 0x1B
        else { return nil }

        switch bytes[index + 1] {
        case 0x62: // ESC b, SwiftTerm's option-left fallback.
            return (index + 1, [0x01])
        case 0x66: // ESC f, SwiftTerm's option-right fallback.
            return (index + 1, [0x05])
        case 0x4F: // SS3 application-cursor arrows.
            guard index + 2 < bytes.count,
                  let movement = commandLineMovementBytes(forArrowFinal: bytes[index + 2])
            else { return nil }
            return (index + 2, movement)
        default:
            return nil
        }
    }

    private static func naturalArrowBytes(for sequence: CSISequence) -> [UInt8]? {
        guard sequence.leadingNumber == 1,
              let modifier = sequence.modifier
        else { return nil }

        let bytes: [UInt8]
        switch modifier.value {
        case 3:
            // Option-left/right: readline word movement.
            bytes = sequence.final == 0x44 ? [0x1B, 0x62] : [0x1B, 0x66]
        case 9:
            // Command-left/right: beginning/end of line.
            bytes = sequence.final == 0x44 ? [0x01] : [0x05]
        default:
            return nil
        }

        return bytesForHandledEvent(in: sequence, afterFieldEndingAt: modifier.endIndex, bytes: bytes)
    }

    private static func naturalCommandArrowBytes(for sequence: CSISequence) -> [UInt8]? {
        guard let bytes = commandLineMovementBytes(forArrowFinal: sequence.final) else { return nil }

        if sequence.body.isEmpty {
            return bytes
        }

        guard sequence.leadingNumber == 1,
              let modifier = sequence.modifier
        else { return nil }
        return bytesForHandledEvent(in: sequence, afterFieldEndingAt: modifier.endIndex, bytes: bytes)
    }

    private static func commandLineMovementBytes(forArrowFinal final: UInt8) -> [UInt8]? {
        switch final {
        case 0x44:
            return [0x01]
        case 0x43:
            return [0x05]
        default:
            return nil
        }
    }

    private static func naturalCSIuBytes(for sequence: CSISequence) -> [UInt8]? {
        guard sequence.leadingNumber == 127 || sequence.leadingNumber == 8,
              let modifier = sequence.modifier
        else { return nil }

        let bytes: [UInt8]
        switch modifier.value {
        case 3:
            // Option-backspace: delete word left.
            bytes = [0x1B, 0x7F]
        case 9:
            // Command-backspace: delete to beginning of line.
            bytes = [0x15]
        default:
            return nil
        }

        return bytesForHandledEvent(in: sequence, afterFieldEndingAt: modifier.endIndex, bytes: bytes)
    }

    private static func bytesForHandledEvent(
        in sequence: CSISequence,
        afterFieldEndingAt index: Int,
        bytes: [UInt8]
    ) -> [UInt8]? {
        let eventType = parseEventType(in: sequence.body, afterModifierFieldEndingAt: index)
        if eventType == 3 {
            return []
        }
        guard eventType == nil || eventType == 1 || eventType == 2 else { return nil }
        return bytes
    }

    private static func isRawBackspaceByte(_ byte: UInt8) -> Bool {
        byte == 0x7F || byte == 0x08
    }

    private struct CSISequence {
        let body: ArraySlice<UInt8>
        let final: UInt8

        var leadingNumber: Int? {
            guard let firstSeparator = body.firstIndex(where: { $0 == 0x3B || $0 == 0x3A }) else {
                return TerminalInputNormalizer.parseLeadingInt(body)
            }
            return TerminalInputNormalizer.parseLeadingInt(body[body.startIndex..<firstSeparator])
        }

        var modifier: (value: Int, endIndex: Int)? {
            guard let semicolon = body.firstIndex(of: 0x3B) else { return nil }

            let modifierStart = semicolon + 1
            guard modifierStart < body.endIndex else { return nil }
            let modifierFieldEnd = body[modifierStart..<body.endIndex].firstIndex { $0 == 0x3A || $0 == 0x3B }
                ?? body.endIndex
            guard let value = TerminalInputNormalizer.parseLeadingInt(body[modifierStart..<modifierFieldEnd]),
                  value > 0
            else { return nil }

            return (value, modifierFieldEnd)
        }
    }

    private static func parseExactCSI(_ data: ArraySlice<UInt8>) -> CSISequence? {
        let bytes = Array(data)
        guard bytes.count >= 3,
              bytes[0] == 0x1B,
              bytes[1] == 0x5B,
              let final = bytes.last,
              isCSIFinalByte(final)
        else { return nil }

        return CSISequence(
            body: bytes[2..<(bytes.count - 1)],
            final: final
        )
    }

    private static func completeCSIEndIndex(in bytes: [UInt8], startingAt start: Int) -> Int? {
        guard start + 1 < bytes.count,
              bytes[start] == 0x1B,
              bytes[start + 1] == 0x5B
        else { return nil }

        var index = start + 2
        while index < bytes.count {
            let byte = bytes[index]
            if isCSIFinalByte(byte) {
                return index
            }
            if !isCSIParameterOrIntermediateByte(byte) {
                return nil
            }
            index += 1
        }

        return nil
    }

    private static func isIncompleteCSIPrefix(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count >= 2,
              bytes[bytes.startIndex] == 0x1B,
              bytes[bytes.startIndex + 1] == 0x5B
        else { return false }

        for byte in bytes.dropFirst(2) {
            if !isCSIParameterOrIntermediateByte(byte) {
                return false
            }
        }
        return true
    }

    private static func isCSIFinalByte(_ byte: UInt8) -> Bool {
        byte >= 0x40 && byte <= 0x7E
    }

    private static func isCSIParameterOrIntermediateByte(_ byte: UInt8) -> Bool {
        byte >= 0x20 && byte <= 0x3F
    }

    private static func parseLeadingInt(_ bytes: ArraySlice<UInt8>) -> Int? {
        var value = 0
        var sawDigit = false

        for byte in bytes {
            guard byte >= 0x30, byte <= 0x39 else { break }
            sawDigit = true
            value = value * 10 + Int(byte - 0x30)
        }

        return sawDigit ? value : nil
    }

    private static func parseEventType(
        in body: ArraySlice<UInt8>,
        afterModifierFieldEndingAt index: Int
    ) -> Int? {
        guard index < body.endIndex,
              body[index] == 0x3A
        else { return nil }

        let eventStart = index + 1
        guard eventStart < body.endIndex else { return nil }
        let eventEnd = body[eventStart..<body.endIndex].firstIndex(of: 0x3B) ?? body.endIndex
        return parseLeadingInt(body[eventStart..<eventEnd])
    }

    private static func legacyControlByte(for keyCode: Int) -> UInt8? {
        switch keyCode {
        case 0, 32, 50, 64:
            return 0x00
        case 9:
            return 0x09
        case 13:
            return 0x0D
        case 27, 51, 91:
            return 0x1B
        case 52, 92:
            return 0x1C
        case 53, 93:
            return 0x1D
        case 54, 94, 126:
            return 0x1E
        case 47, 55, 95:
            return 0x1F
        case 56, 63, 127:
            return 0x7F
        case 65...90:
            return UInt8(keyCode - 64)
        case 97...122:
            return UInt8(keyCode - 96)
        default:
            return nil
        }
    }
}
