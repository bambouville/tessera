import SwiftUI
import SwiftTerm
import TmuxControl

// MARK: - Layout math

/// Pixel frames for one pane: its chrome header strip and its terminal surface.
/// `headerFrame.height == 0` means "no header" (single-pane / zoomed windows).
struct PaneFrame: Identifiable {
    let paneId: PaneId
    let headerFrame: CGRect
    let surfaceFrame: CGRect

    var id: PaneId { paneId }

    /// The full pane footprint (header + surface) — used for the focus ring.
    var paneBox: CGRect {
        headerFrame.height > 0 ? headerFrame.union(surfaceFrame) : surfaceFrame
    }
}

private let paneFocusRingLineWidth: CGFloat = 1.5

private func paneLayoutBounds(_ frames: [PaneFrame]) -> CGRect {
    frames.reduce(CGRect.null) { partial, frame in
        partial.union(frame.paneBox)
    }
}

private func paneFocusRingRect(
    for frame: PaneFrame,
    layoutBounds: CGRect,
    containerSize: CGSize
) -> CGRect {
    var rect = frame.paneBox
    let epsilon: CGFloat = 0.5

    if abs(rect.minX - layoutBounds.minX) <= epsilon {
        let oldMaxX = rect.maxX
        rect.origin.x = 0
        rect.size.width = oldMaxX
    }
    if abs(rect.maxX - layoutBounds.maxX) <= epsilon {
        rect.size.width = max(0, containerSize.width - rect.minX)
    }
    if abs(rect.minY - layoutBounds.minY) <= epsilon {
        let oldMaxY = rect.maxY
        rect.origin.y = 0
        rect.size.height = oldMaxY
    }
    if abs(rect.maxY - layoutBounds.maxY) <= epsilon {
        rect.size.height = max(0, containerSize.height - rect.minY)
    }

    return rect.insetBy(dx: paneFocusRingLineWidth / 2, dy: paneFocusRingLineWidth / 2)
}

private struct PaneFocusRing: View {
    let rect: CGRect
    let color: SwiftUI.Color

    var body: some View {
        Rectangle()
            .stroke(color, lineWidth: paneFocusRingLineWidth)
            .frame(width: max(0, rect.width), height: max(0, rect.height))
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }
}

private func paneGridFocusRingLines(
    for frame: PaneFrame,
    layoutBounds: CGRect,
    containerSize: CGSize
) -> [CGRect] {
    let box = frame.paneBox
    let lineWidth = paneFocusRingLineWidth
    let epsilon: CGFloat = 0.5

    let touchesLeft = abs(box.minX - layoutBounds.minX) <= epsilon
    let touchesRight = abs(box.maxX - layoutBounds.maxX) <= epsilon
    let touchesTop = abs(box.minY - layoutBounds.minY) <= epsilon
    let touchesBottom = abs(box.maxY - layoutBounds.maxY) <= epsilon

    let minX = touchesLeft ? 0 : max(0, box.minX - lineWidth)
    let maxX = touchesRight ? containerSize.width : min(containerSize.width, box.maxX + lineWidth)
    let minY = touchesTop ? 0 : max(0, box.minY - lineWidth)
    let maxY = touchesBottom ? containerSize.height : min(containerSize.height, box.maxY + lineWidth)

    guard maxX > minX, maxY > minY else { return [] }

    return [
        CGRect(
            x: minX,
            y: touchesTop ? minY : max(0, box.minY - lineWidth),
            width: maxX - minX,
            height: lineWidth
        ),
        CGRect(
            x: minX,
            y: touchesBottom ? maxY - lineWidth : min(containerSize.height - lineWidth, box.maxY),
            width: maxX - minX,
            height: lineWidth
        ),
        CGRect(
            x: touchesLeft ? minX : max(0, box.minX - lineWidth),
            y: minY,
            width: lineWidth,
            height: maxY - minY
        ),
        CGRect(
            x: touchesRight ? maxX - lineWidth : min(containerSize.width - lineWidth, box.maxX),
            y: minY,
            width: lineWidth,
            height: maxY - minY
        ),
    ]
}

private struct PaneGridFocusRing: View {
    let frame: PaneFrame
    let layoutBounds: CGRect
    let containerSize: CGSize
    let color: SwiftUI.Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(paneGridFocusRingLines(
                for: frame,
                layoutBounds: layoutBounds,
                containerSize: containerSize
            ).enumerated()), id: \.offset) { _, line in
                Rectangle()
                    .fill(color)
                    .frame(width: max(0, line.width), height: max(0, line.height))
                    .offset(x: line.minX, y: line.minY)
            }
        }
        .allowsHitTesting(false)
    }
}

struct TmuxScrollGestureTarget {
    private(set) var paneID: PaneId?

    mutating func begin(paneID: PaneId?) {
        self.paneID = paneID
    }
}

/// Pure geometry for laying out a tmux window layout tree into pixel frames.
///
/// The visible bounds stay at `rect.width × rect.height` cells; the underlying
/// SwiftTerm surface gets sub-cell slack so pixel snapping preserves that grid.
///
/// Per-pane headers are chrome that sits OUTSIDE the surface: each header eats
/// `headerHeight` pixels ABOVE its pane's surface. To keep total height within
/// bounds without shrinking any surface, the caller reserves header rows when
/// it sizes the tmux client (see `PaneGridView.reservedHeaderRows`) — so the
/// surfaces stay exact cell multiples and the headers fill the reserved space.
enum PaneLayoutMath {
    static func scrollPane(
        at point: CGPoint,
        contentOffset: CGPoint,
        canvasInset: CGPoint = .zero,
        cellSize: CGSize,
        panes: [(PaneId, CellRect)],
        fallback: PaneId?
    ) -> PaneId? {
        guard cellSize.width > 0, cellSize.height > 0 else { return fallback }
        let x = point.x - contentOffset.x - canvasInset.x
        let y = point.y - contentOffset.y - canvasInset.y
        guard x.isFinite, y.isFinite, x >= 0, y >= 0 else { return fallback }
        let column = floor(x / cellSize.width)
        let row = floor(y / cellSize.height)
        return panes.first { _, rect in
            column >= CGFloat(rect.x) && column < CGFloat(rect.x + rect.width)
                && row >= CGFloat(rect.y) && row < CGFloat(rect.y + rect.height)
        }?.0 ?? fallback
    }

    /// The maximum number of leaves crossed by any vertical line through the
    /// layout — i.e. the deepest stack of pane headers in a single column. The
    /// caller reserves this many rows (one header = one cell tall) from the
    /// tmux client size so the tallest column's headers + content still fit.
    static func maxVerticalLeaves(_ node: LayoutNode) -> Int {
        switch node {
        case .leaf:
            return 1
        case let .split(axis, _, children):
            let counts = children.map { maxVerticalLeaves($0) }
            switch axis {
            case .horizontal: // side-by-side {} — a vertical line hits one child
                return counts.max() ?? 1
            case .vertical:   // stacked [] — a vertical line crosses every child
                return counts.reduce(0, +)
            }
        }
    }

    /// Compute pixel frames for every leaf of the layout. `headerHeight == 0`
    /// places surfaces at exact cell offsets (no header chrome). With a header,
    /// each leaf's surface is pushed down by the accumulated header height of
    /// the panes stacked above it in the same column.
    static func frames(root: LayoutNode, cellSize: CGSize, headerHeight: CGFloat) -> [PaneFrame] {
        var frames: [PaneFrame] = []
        var dividers: [CGRect] = []
        _ = walk(root, originX: 0, originY: 0, cellSize: cellSize, headerHeight: headerHeight,
                 dividerThickness: 0, frames: &frames, dividers: &dividers)
        return frames
    }

    /// Hairline divider rects, one per split gutter, each a `thickness`-pt line
    /// centered in its 1-cell gutter and spanning the full extent of the split.
    /// Side-by-side splits yield vertical lines; stacked splits yield horizontal
    /// lines. The view fills these with `chromeTokens.border`. Shares `walk` with
    /// `frames` so the geometry can never drift between the two.
    static func dividers(
        root: LayoutNode,
        cellSize: CGSize,
        headerHeight: CGFloat,
        thickness: CGFloat
    ) -> [CGRect] {
        var frames: [PaneFrame] = []
        var dividers: [CGRect] = []
        _ = walk(root, originX: 0, originY: 0, cellSize: cellSize, headerHeight: headerHeight,
                 dividerThickness: thickness, frames: &frames, dividers: &dividers)
        return dividers
    }

    /// Full one-cell gutters between split panes. Used when a native tmux render
    /// needs its border glyphs masked before Tessera draws its own hairlines.
    static func gutters(root: LayoutNode, cellSize: CGSize, headerHeight: CGFloat) -> [CGRect] {
        var gutters: [CGRect] = []
        _ = walkGutters(
            root,
            originX: 0,
            originY: 0,
            cellSize: cellSize,
            headerHeight: headerHeight,
            gutters: &gutters
        )
        return gutters
    }

    /// The pane frame whose terminal **surface** contains `point` (expressed in
    /// the same top-left pixel space `frames` produces), or `nil` when the point
    /// lands in a divider gutter or the remainder margin.
    ///
    /// Callers that want header-area hit testing should check `paneBox`
    /// instead; this helper intentionally resolves only terminal surface cells,
    /// so a tap in a 1-cell divider gutter returns `nil`.
    static func frame(
        at point: CGPoint,
        root: LayoutNode,
        cellSize: CGSize,
        headerHeight: CGFloat = 0
    ) -> PaneFrame? {
        frames(root: root, cellSize: cellSize, headerHeight: headerHeight)
            .first(where: { $0.surfaceFrame.contains(point) })
    }

    /// The pane id at `point`, or `nil`. Thin wrapper over `frame(at:)`.
    static func pane(
        at point: CGPoint,
        root: LayoutNode,
        cellSize: CGSize,
        headerHeight: CGFloat = 0
    ) -> PaneId? {
        frame(at: point, root: root, cellSize: cellSize, headerHeight: headerHeight)?.paneId
    }

    /// The ✕ close affordance's rect for a pane — a one-cell square anchored at
    /// the pane's top-right corner (matching the SSH header's height×height ✕
    /// button). On mosh this sits over tmux's reserved title row (`pane-border-
    /// status top`) for top-row panes; for nested bottom panes tmux paints the
    /// title on the divider above the cell, so the ✕ sits on the pane's first
    /// content row instead (the accepted nested-stack caveat). The Tessera ✕
    /// overlay draws here and the tap handler hit-tests here — one source so the
    /// glyph and its touch target can never drift.
    static func closeButtonRect(for frame: PaneFrame, cellSize: CGSize) -> CGRect {
        let side = min(cellSize.height, frame.surfaceFrame.width)
        return CGRect(
            x: frame.surfaceFrame.maxX - side,
            y: frame.surfaceFrame.minY,
            width: side,
            height: side
        )
    }

    /// Close button rect matching `PaneHeaderView`: a one-header-cell square at
    /// the leading edge of the header. If a frame has no header, falls back to
    /// the legacy mosh top-right affordance.
    static func headerCloseButtonRect(for frame: PaneFrame, cellSize: CGSize) -> CGRect {
        guard frame.headerFrame.height > 0 else {
            return closeButtonRect(for: frame, cellSize: cellSize)
        }
        let side = min(frame.headerFrame.height, frame.headerFrame.width)
        return CGRect(
            x: frame.headerFrame.minX,
            y: frame.headerFrame.minY,
            width: side,
            height: side
        )
    }

    @discardableResult
    private static func walk(
        _ node: LayoutNode,
        originX: CGFloat,
        originY: CGFloat,
        cellSize: CGSize,
        headerHeight: CGFloat,
        dividerThickness: CGFloat,
        frames: inout [PaneFrame],
        dividers: inout [CGRect]
    ) -> CGSize {
        switch node {
        case let .leaf(paneId, rect):
            let w = CGFloat(rect.width) * cellSize.width
            let h = CGFloat(rect.height) * cellSize.height
            let header = CGRect(x: originX, y: originY, width: w, height: headerHeight)
            let surface = CGRect(x: originX, y: originY + headerHeight, width: w, height: h)
            frames.append(PaneFrame(paneId: paneId, headerFrame: header, surfaceFrame: surface))
            return CGSize(width: w, height: headerHeight + h)

        case let .split(axis, _, children):
            switch axis {
            case .horizontal: // children left-to-right, 1-cell divider gutter
                var x = originX
                var maxH: CGFloat = 0
                var gutterXs: [CGFloat] = []
                for (i, child) in children.enumerated() {
                    if i > 0 { gutterXs.append(x); x += cellSize.width }
                    let size = walk(child, originX: x, originY: originY,
                                    cellSize: cellSize, headerHeight: headerHeight,
                                    dividerThickness: dividerThickness,
                                    frames: &frames, dividers: &dividers)
                    x += size.width
                    maxH = max(maxH, size.height)
                }
                if dividerThickness > 0 {
                    for gx in gutterXs {
                        dividers.append(CGRect(
                            x: gx + (cellSize.width - dividerThickness) / 2,
                            y: originY, width: dividerThickness, height: maxH
                        ))
                    }
                }
                return CGSize(width: x - originX, height: maxH)

            case .vertical: // children top-to-bottom, 1-cell divider gutter
                var y = originY
                var maxW: CGFloat = 0
                var gutterYs: [CGFloat] = []
                for (i, child) in children.enumerated() {
                    if i > 0 { gutterYs.append(y); y += cellSize.height }
                    let size = walk(child, originX: originX, originY: y,
                                    cellSize: cellSize, headerHeight: headerHeight,
                                    dividerThickness: dividerThickness,
                                    frames: &frames, dividers: &dividers)
                    y += size.height
                    maxW = max(maxW, size.width)
                }
                if dividerThickness > 0 {
                    for gy in gutterYs {
                        dividers.append(CGRect(
                            x: originX, y: gy + (cellSize.height - dividerThickness) / 2,
                            width: maxW, height: dividerThickness
                        ))
                    }
                }
                return CGSize(width: maxW, height: y - originY)
            }
        }
    }

    @discardableResult
    private static func walkGutters(
        _ node: LayoutNode,
        originX: CGFloat,
        originY: CGFloat,
        cellSize: CGSize,
        headerHeight: CGFloat,
        gutters: inout [CGRect]
    ) -> CGSize {
        switch node {
        case let .leaf(_, rect):
            return CGSize(
                width: CGFloat(rect.width) * cellSize.width,
                height: headerHeight + CGFloat(rect.height) * cellSize.height
            )

        case let .split(axis, _, children):
            switch axis {
            case .horizontal:
                var x = originX
                var maxH: CGFloat = 0
                var gutterXs: [CGFloat] = []
                for (i, child) in children.enumerated() {
                    if i > 0 {
                        gutterXs.append(x)
                        x += cellSize.width
                    }
                    let size = walkGutters(
                        child,
                        originX: x,
                        originY: originY,
                        cellSize: cellSize,
                        headerHeight: headerHeight,
                        gutters: &gutters
                    )
                    x += size.width
                    maxH = max(maxH, size.height)
                }
                for gx in gutterXs {
                    gutters.append(CGRect(x: gx, y: originY, width: cellSize.width, height: maxH))
                }
                return CGSize(width: x - originX, height: maxH)

            case .vertical:
                var y = originY
                var maxW: CGFloat = 0
                var gutterYs: [CGFloat] = []
                for (i, child) in children.enumerated() {
                    if i > 0 {
                        gutterYs.append(y)
                        y += cellSize.height
                    }
                    let size = walkGutters(
                        child,
                        originX: originX,
                        originY: y,
                        cellSize: cellSize,
                        headerHeight: headerHeight,
                        gutters: &gutters
                    )
                    y += size.height
                    maxW = max(maxW, size.width)
                }
                for gy in gutterYs {
                    gutters.append(CGRect(x: originX, y: gy, width: maxW, height: cellSize.height))
                }
                return CGSize(width: maxW, height: y - originY)
            }
        }
    }
}

// MARK: - Per-pane runtime

/// Render state for one pane in the grid: its own `TerminalBox` (and thus its
/// own SwiftTerm surface), kept stable across re-renders so a pane's content
/// survives layout changes that don't remove it.
@MainActor
final class PaneRuntime {
    let paneId: PaneId
    let box: TerminalBox

    init(paneId: PaneId, renderDropSummary: RenderDropSummaryReporter) {
        self.paneId = paneId
        // Inline tmux pane surfaces have no independent PTY painter; every
        // byte must carry the ledger owner selected for this pane.
        self.box = TerminalBox(
            traceLabel: "pane-\(paneId.rawValue)",
            acceptsPainterFeeds: false
        )
        renderDropSummary.register(self.box)
    }
}

/// Stable per-pane runtime storage. A reference type held in `@State` so that
/// looking up / creating a runtime during `body` mutates only the class's
/// internal dictionary (not the `@State` value itself), avoiding SwiftUI's
/// "modifying state during view update" hazard.
@MainActor
final class PaneRuntimeStore {
    private var runtimes: [PaneId: PaneRuntime] = [:]

    func runtime(
        for paneId: PaneId,
        renderDropSummary: RenderDropSummaryReporter
    ) -> PaneRuntime {
        if let existing = runtimes[paneId] {
            renderDropSummary.register(existing.box)
            return existing
        }
        let created = PaneRuntime(paneId: paneId, renderDropSummary: renderDropSummary)
        runtimes[paneId] = created
        return created
    }

    /// Look up an existing runtime without creating one (used off the render
    /// path, e.g. from the `paneDidRefresh` callback for kitty restore).
    func existingRuntime(for paneId: PaneId) -> PaneRuntime? {
        runtimes[paneId]
    }

    /// Panes with a mounted runtime. Consumers that mirror per-pane state
    /// (the inline history ladder's per-surface record) need to know which
    /// ids a prune or an unmount is about to retire.
    var paneIds: Set<PaneId> { Set(runtimes.keys) }

    /// Drop runtimes for panes that no longer exist, unregistering their sinks
    /// and discarding their kitty snapshots.
    func prune(
        keeping liveIds: Set<PaneId>,
        controller: TmuxController,
        kitty: KittyPaneModeStore,
        renderDropSummary: RenderDropSummaryReporter
    ) {
        for paneId in runtimes.keys where !liveIds.contains(paneId) {
            controller.setPaneSink(paneId, nil)
            kitty.discard(paneId)
            if let runtime = runtimes[paneId] {
                renderDropSummary.unregister(runtime.box)
            }
            runtimes.removeValue(forKey: paneId)
        }
    }

    func unregisterAll(from renderDropSummary: RenderDropSummaryReporter) {
        for runtime in runtimes.values {
            renderDropSummary.unregister(runtime.box)
        }
    }
}

/// Per-pane analog of `KittyWindowModeStore`: kitty keyboard flags and the 2004
/// bracketed-paste flag are per-window state on the shared terminal, and in a
/// split each pane is its own surface, so the flags become per-PANE state.
/// Snapshot on surface dismantle (window swap / zoom collapse), restore after a
/// per-pane capture-repaint (`paneDidRefresh`) — which rebuilds the screen but
/// not these client-side modes.
@MainActor
final class KittyPaneModeStore {
    private var snapshots: [PaneId: KittyKeyboardModeSnapshot] = [:]
    private var bracketedPaste: [PaneId: Bool] = [:]

    /// Capture a pane's kitty + 2004 state before its surface is torn down.
    func snapshot(_ paneId: PaneId, from terminal: Terminal) {
        let snapshot = terminal.keyboardModeSnapshot()
        if snapshot.isEmpty {
            snapshots.removeValue(forKey: paneId)
        } else {
            snapshots[paneId] = snapshot
        }
        bracketedPaste[paneId] = terminal.bracketedPasteMode
    }

    /// Restore a pane's modes after its surface repaints. The `#{alternate_on}`
    /// staleness guard ports from the window store: kitty flags pushed while in
    /// the alternate screen are dropped if the pane came back on the normal
    /// buffer (read live from the repainted terminal).
    func restore(_ paneId: PaneId, into box: TerminalBox) {
        guard let terminal = box.view?.getTerminal() else { return }
        let paneInAltScreen = terminal.isCurrentBufferAlternate
        if let saved = snapshots[paneId] {
            let restored = paneInAltScreen ? saved : saved.clearingAlternateScreenState()
            snapshots[paneId] = restored
            terminal.restoreKeyboardMode(restored)
        } else {
            terminal.resetKeyboardMode()
        }
        let wanted = bracketedPaste[paneId] ?? false
        box.feed(
            owner: box.boundOwner,
            Array((wanted ? "\u{1B}[?2004h" : "\u{1B}[?2004l").utf8)[...]
        )
    }

    func discard(_ paneId: PaneId) {
        snapshots.removeValue(forKey: paneId)
        bracketedPaste.removeValue(forKey: paneId)
    }

    func bracketedPasteEnabled(for paneId: PaneId) -> Bool? {
        bracketedPaste[paneId]
    }
}

// MARK: - Pane header

/// Slim per-pane title content (iTerm2-style) shown only when a window has
/// >1 pane: the pane's own title and a close ✕, monochrome glyphs, accent
/// tint as the focus cue. Content only — the bar background and hairline are
/// drawn by `PaneHeaderBarLayer`, which merges adjacent headers into one
/// continuous strip.
struct PaneHeaderView: View {
    let title: String
    let isFocused: Bool
    let height: CGFloat
    let chrome: DesignTokens
    let onClose: () -> Void
    var agent: AgentCenterV2Coordinator.PaneThread? = nil
    var sessionIsActive = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: max(8, height * 0.40), weight: .semibold))
                    .foregroundStyle(isFocused ? chrome.accent : chrome.fgDim)
                    .frame(width: height, height: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let agent {
                PaneThreadHeaderGlyph(isFocused: isFocused, thread: agent, T: chrome, sessionIsActive: sessionIsActive)
                    .frame(width: 16, height: min(21, height))
            }
            Text(verbatim: title)
                .font(Typography.uiFixed(size: max(8, height * 0.52), weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(isFocused ? chrome.fg : chrome.fgMuted)

            Spacer(minLength: 0)
        }
        .padding(.trailing, 6)
        .frame(height: height)
    }
}

/// Fills for the pane header bar, shared by the SSH pane grid and the mosh
/// chrome overlay so the two transports render identical chrome.
enum PaneHeaderBarStyle {
    /// Background fill for one pane's segment of the bar. Over a background
    /// picture both states are theme-bg scrims — the focused pane lets most
    /// of the picture through while unfocused panes sit dimmed, so selection
    /// reads by brightness (plus the accent title/underline). On a solid
    /// background the classic opaque fills stay.
    static func fill(
        isFocused: Bool,
        hasImageBackground: Bool,
        chrome: DesignTokens,
        baseColor: SwiftUI.Color
    ) -> SwiftUI.Color {
        if hasImageBackground {
            return baseColor.opacity(isFocused ? 0.18 : 0.60)
        }
        return isFocused ? chrome.accentSoft : chrome.panelBg
    }

    static func underline(isFocused: Bool, chrome: DesignTokens) -> SwiftUI.Color {
        isFocused ? chrome.accent.opacity(0.5) : chrome.border
    }
}

/// Geometry that merges the per-pane header strips of one layout into
/// continuous horizontal bars: segments snap to the canvas edges where the
/// layout touches them, and `bridgeRects` cover the 1-cell gutters between
/// headers that share a row — so two side-by-side panes read as ONE bar,
/// not two bars separated by a sliver of canvas.
struct PaneHeaderBarGeometry {
    /// Edge-snapped background rect per pane header.
    private(set) var segmentRects: [PaneId: CGRect] = [:]
    /// Gutter connectors between same-row headers, filled like an unfocused
    /// segment.
    private(set) var bridgeRects: [CGRect] = []

    /// Every rect the bar paints — the mosh overlay masks exactly these
    /// (plus the gutters) over the shared terminal's native title row.
    var allRects: [CGRect] { Array(segmentRects.values) + bridgeRects }

    init(
        frames: [PaneFrame],
        layoutBounds: CGRect,
        containerSize: CGSize,
        maxBridgeWidth: CGFloat
    ) {
        let epsilon: CGFloat = 0.5
        for frame in frames where frame.headerFrame.height > 0 {
            var rect = frame.headerFrame
            if abs(rect.minX - layoutBounds.minX) <= epsilon {
                let oldMaxX = rect.maxX
                rect.origin.x = 0
                rect.size.width = oldMaxX
            }
            if abs(rect.maxX - layoutBounds.maxX) <= epsilon {
                rect.size.width = max(0, containerSize.width - rect.minX)
            }
            segmentRects[frame.paneId] = rect
        }

        // Bridge only gaps that are genuinely gutters (≤ maxBridgeWidth).
        // Two header rows can align in Y across a full-height middle pane;
        // that gap spans the middle pane's live content and must stay open.
        let rows = Dictionary(grouping: segmentRects.values) { rect in
            Int((rect.minY * 2).rounded())
        }
        for row in rows.values {
            let sorted = row.sorted { $0.minX < $1.minX }
            for (left, right) in zip(sorted, sorted.dropFirst()) {
                let gap = right.minX - left.maxX
                guard gap > 0, gap <= maxBridgeWidth else { continue }
                bridgeRects.append(CGRect(
                    x: left.maxX,
                    y: min(left.minY, right.minY),
                    width: gap,
                    height: max(left.height, right.height)
                ))
            }
        }
    }
}

/// The header bar chrome for one pane layout: per-segment fills (focused vs
/// unfocused), gutter bridges, a bottom hairline, and the `PaneHeaderView`
/// content on top. One shared implementation for the SSH grid and the mosh
/// overlay — only the mount point and hit-testing differ.
struct PaneHeaderBarLayer: View {
    let frames: [PaneFrame]
    let titles: [PaneId: String]
    let activePaneId: PaneId?
    let chrome: DesignTokens
    let baseColor: SwiftUI.Color
    let hasImageBackground: Bool
    let layoutBounds: CGRect
    let containerSize: CGSize
    let cellWidth: CGFloat
    let onClose: (PaneId) -> Void
    var sessionID: UUID? = nil
    var sessionIsActive = false
    @Environment(AgentCenterV2Coordinator.self) private var agentCenterV2

    var body: some View {
        let geometry = PaneHeaderBarGeometry(
            frames: frames,
            layoutBounds: layoutBounds,
            containerSize: containerSize,
            maxBridgeWidth: cellWidth * 1.5
        )

        ZStack(alignment: .topLeading) {
            ForEach(Array(geometry.bridgeRects.enumerated()), id: \.offset) { _, rect in
                segmentBackground(rect: rect, isFocused: false)
            }

            ForEach(frames) { frame in
                if let rect = geometry.segmentRects[frame.paneId] {
                    let isFocused = frame.paneId == activePaneId

                    segmentBackground(rect: rect, isFocused: isFocused)

                    PaneHeaderView(
                        title: titles[frame.paneId] ?? frame.paneId.description,
                        isFocused: isFocused,
                        height: frame.headerFrame.height,
                        chrome: chrome,
                        onClose: { onClose(frame.paneId) },
                        agent: sessionID.flatMap { agentCenterV2.paneThread(sessionID: $0, paneID: frame.paneId.rawValue) },
                        sessionIsActive: sessionIsActive
                    )
                    .frame(width: frame.headerFrame.width, height: frame.headerFrame.height)
                    .offset(x: frame.headerFrame.minX, y: frame.headerFrame.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func segmentBackground(rect: CGRect, isFocused: Bool) -> some View {
        Rectangle()
            .fill(PaneHeaderBarStyle.fill(
                isFocused: isFocused,
                hasImageBackground: hasImageBackground,
                chrome: chrome,
                baseColor: baseColor
            ))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(PaneHeaderBarStyle.underline(isFocused: isFocused, chrome: chrome))
                    .frame(height: 1)
            }
            .frame(width: max(0, rect.width), height: max(0, rect.height))
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }
}

/// Mosh-only pane chrome, drawn over the single shared terminal that the remote
/// tmux client paints all panes into. tmux still reserves the per-pane title row
/// (`pane-border-status top`) so pane content geometry is stable; Tessera masks
/// that native row/gutters and draws the same header, dividers, and active ring
/// used by the SSH pane grid.
///
/// Crucially **non-interactive** (`allowsHitTesting(false)`): tap-to-focus and
/// close are resolved by the shared terminal's UIKit recognizer, checking the
/// same `PaneFrame`s and `PaneLayoutMath.headerCloseButtonRect`. Routing through
/// one recognizer avoids SwiftUI-button-vs-UIKit-gesture double-fire.
struct MoshPaneChromeOverlay: View {
    let root: LayoutNode
    let frames: [PaneFrame]
    let titles: [PaneId: String]
    let cellSize: CGSize
    let activePaneId: PaneId?
    let chrome: DesignTokens
    let backgroundColor: SwiftUI.Color
    /// Non-nil while the user's background picture backs this canvas. The
    /// masks that hide tmux's native title rows / border glyphs then paint
    /// the aligned backdrop crop instead of the opaque theme color — so the
    /// picture stays continuous under the (translucent) header bar, matching
    /// the SSH grid.
    let terminalBackground: ResolvedTerminalBackground?
    /// Reconstructs the full-session image crop from inside the inset
    /// terminal region (same value the mosh scrollback overlay uses).
    let backdropBleed: EdgeInsets
    var sessionID: UUID? = nil
    var sessionIsActive = false

    private let dividerThickness: CGFloat = 1

    var body: some View {
        let gutters = PaneLayoutMath.gutters(root: root, cellSize: cellSize, headerHeight: 0)
        let dividers = PaneLayoutMath.dividers(
            root: root,
            cellSize: cellSize,
            headerHeight: 0,
            thickness: dividerThickness
        )
        let layoutBounds = paneLayoutBounds(frames)

        GeometryReader { geo in
            let barGeometry = PaneHeaderBarGeometry(
                frames: frames,
                layoutBounds: layoutBounds,
                containerSize: geo.size,
                maxBridgeWidth: cellSize.width * 1.5
            )

            ZStack(alignment: .topLeading) {
                // Masks over the shared terminal's native pane chrome: the
                // reserved title rows (under the bar) and the split gutters
                // (tmux's │/─ border glyphs).
                nativeChromeMask(rects: gutters + barGeometry.allRects)

                ForEach(dividers, id: \.self) { line in
                    Rectangle()
                        .fill(chrome.border)
                        .frame(width: line.width, height: line.height)
                        .offset(x: line.minX, y: line.minY)
                }

                PaneHeaderBarLayer(
                    frames: frames,
                    titles: titles,
                    activePaneId: activePaneId,
                    chrome: chrome,
                    baseColor: backgroundColor,
                    hasImageBackground: terminalBackground != nil,
                    layoutBounds: layoutBounds,
                    containerSize: geo.size,
                    cellWidth: cellSize.width,
                    // Non-interactive overlay — close taps are resolved by
                    // the shared terminal's recognizer via
                    // PaneLayoutMath.headerCloseButtonRect.
                    onClose: { _ in },
                    sessionID: sessionID,
                    sessionIsActive: sessionIsActive
                )

                ForEach(frames) { frame in
                    if frame.paneId == activePaneId, frames.count > 1 {
                        PaneFocusRing(
                            rect: paneFocusRingRect(
                                for: frame,
                                layoutBounds: layoutBounds,
                                containerSize: geo.size
                            ),
                            color: chrome.accent.opacity(0.9)
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// Opaque cover for regions where the shared terminal paints native tmux
    /// chrome. With a background picture this is the aligned backdrop crop
    /// (image continuity, one backdrop pass clipped to all rects); otherwise
    /// the plain theme color, as before.
    @ViewBuilder
    private func nativeChromeMask(rects: [CGRect]) -> some View {
        if let terminalBackground {
            TerminalBackdrop(
                background: terminalBackground,
                baseColor: backgroundColor,
                bleed: backdropBleed
            )
            .clipShape(FixedRectsShape(rects: rects))
        } else {
            ZStack(alignment: .topLeading) {
                ForEach(rects, id: \.self) { rect in
                    Rectangle()
                        .fill(backgroundColor)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - Grid

/// The multi-pane grid for a tmux window with more than one pane. Lays out one
/// `TerminalSurfaceBound` per layout leaf at absolute cell-multiple frames, each
/// fed by its own per-pane sink from the controller, each topped by its own slim
/// header. Single-pane windows never mount this — they keep the shared-terminal
/// fast path.
///
/// Server-authoritative: every pane is (re)built from `capture-pane` on mount
/// via `tmux.refreshPane`, so mounting/unmounting is always safe.
struct PaneGridView: View {
    let window: TmuxController.WindowInfo
    let tmux: TmuxController
    let renderDropSummary: RenderDropSummaryReporter
    let sessionCommands: AppleSessionCommandFacade
    var sessionID: UUID? = nil
    var sessionIsActive = false
    let cellSize: CGSize
    let chrome: DesignTokens
    let backgroundColor: SwiftUI.Color
    /// Non-nil while the user's background picture backs this canvas. The
    /// session-level TerminalBackdrop sits *behind* the grid, so the grid's
    /// own canvas fill goes clear and every pane surface renders its default
    /// background transparent (headers/dividers stay opaque chrome).
    let terminalBackground: ResolvedTerminalBackground?
    let tmuxShortcutsEnabled: Bool
    let onTmuxShortcut: (TesseraTmuxShortcut) -> Void
    let onFindShortcut: ((TesseraFindShortcut) -> Void)?
    let onSwitcherShortcut: ((TesseraSwitcherShortcut) -> Void)?
    let onOpenSettings: (() -> Void)?
    let onOpenAgentCenter: (() -> Void)?
    /// Terminal links; true when the session opened one as an artifact tab.
    var onOpenLink: ((String) -> Bool)? = nil
    /// §3 selection-menu path actions, forwarded to every pane surface
    /// (the handler resolves against the focused pane's cwd).
    let onSelectionPathAction: ((TesseraTerminalSelectionPathAction, String) -> Void)?
    let onUserActivity: (() -> Void)?
    /// Exact per-pane hook proof from AgentCenter. A closure keeps grid panes
    /// independent: a working agent in pane A must never disable scrolling in
    /// pane B merely because both share one tmux window.
    let agentScrollPreventionForPane: (PaneId) -> AgentScrollPrevention?
    let onAgentScrollBlocked: (PaneId) -> Void
    let suppressFindReclaim: Bool
    /// Input waits for grid authority (veiled, reclaiming, or resuming over
    /// a live channel): drop every pane's outbound bytes. The reclaim
    /// suppression flag above cannot do this — it only prevents grabbing
    /// focus, and a pane that already holds it would keep feeding the shared
    /// PTY.
    let inputSuppressed: Bool
    /// Continued-elsewhere veil only: strip held first responder. Kept apart
    /// from `inputSuppressed` so a brief `.resuming` (every resume) gates
    /// sends without resigning the focused pane: resigning would bounce the
    /// software keyboard, change the viewport twice and re-fence a show's
    /// claim.
    let forceResignFirstResponder: Bool
    /// The phone Files sheet is up: see `TerminalSurfaceBound.coveringSheetPresented`.
    var coveringSheetPresented = false
    /// Phone presentation: keep the remote split layout unchanged, but mount
    /// only the active pane and scale that pane's authoritative cell grid to
    /// the available local viewport.
    var compactSinglePane = false
    let modifierState: ModifierState

    /// Per-pane kitty/2004 mode store, owned by the session so it survives
    /// window switches (panes restore their modes on swap-in repaint).
    let kittyPaneModes: KittyPaneModeStore
    /// Rebind the find bar to the focused pane's terminal box (find is scoped
    /// to the focused pane). Called whenever focus moves.
    let onFocusedBoxChanged: (TerminalBox) -> Void
    /// The focused pane just repainted — re-run any open find against it.
    let onFocusedPaneRefreshed: () -> Void
    /// A visible pane rang its bell — ring with that pane's own title.
    let onPaneBell: (_ paneTitle: String?) -> Void

    /// Per-pane scroll/repaint diagnostics (ScrollDiag category, gated by the
    /// Settings → Diagnostics "scroll diagnostics" toggle upstream). Carries
    /// the pane id so grid-pane events are attributable in exported logs —
    /// scroll writes, inertia start/stop, size changes, and the post-repaint
    /// local-terminal snapshot all flow through here.
    let onScrollDiagnostic: (_ paneId: PaneId, _ message: String) -> Void

    // MARK: Inline (SSH+tmux) history ladder
    //
    // A grid pane is a render-ledger surface in its own right
    // (`pane:<id>`), so its local scrollback deepens on demand exactly like
    // the single-pane `.live` surface. The grid owns the SwiftTerm mounts, so
    // it is the only place those surfaces' geometry and lifetime are visible;
    // the policy itself stays in the session (and, under that, in the shared
    // `TmuxInlineHistoryGate` / render ledger). All five default to nil so
    // call sites that do not run the ladder are unaffected.

    /// This pane's terminal box is mounted and registered with the ledger.
    /// Gives the session a per-pane box to place a settled history page into.
    var onPaneSurfaceReady: ((PaneId, TerminalBox) -> Void)? = nil
    /// This pane's surface is gone (pruned, unmounted, or the whole grid
    /// disappeared): drop any record kept for it.
    var onPaneSurfaceRetired: ((PaneId) -> Void)? = nil
    /// The ledger bound a new owner to this pane. `identityChanged` is false
    /// for the new epoch a deepen allocates over the same window/pane, and
    /// true when the surface actually changed hands.
    var onPaneSurfaceRebound: ((PaneId, _ identityChanged: Bool) -> Void)? = nil
    /// A committed scroll frame on this pane's surface: output, and the
    /// programmatic write at the end of a wheel/trackpad delta. Finger drags
    /// on the native scroll view never arrive here.
    var onPaneScrolled: ((PaneId, TerminalView) -> Void)? = nil
    /// A reader's finger frame on this pane's surface (UIScrollView's pan or
    /// its deceleration), with the offset before the frame.
    var onPaneNativeScrollFrame: ((PaneId, TerminalView, _ previousOffsetY: CGFloat) -> Void)? = nil
    /// A scroll-UP delta from the custom wheel/trackpad recognizer, with the
    /// *proposed* (pre-clamp) offset — a negative value is the gesture
    /// genuinely crossing this pane's oldest local row.
    var onPanePrimaryScrollbackUnderflow: ((
        PaneId,
        TerminalView,
        _ pointsY: Double,
        _ proposedOffsetY: CGFloat,
        _ maxOffsetY: CGFloat
    ) -> Void)? = nil

    /// Per-pane runtimes, persisted across re-renders (reset when the active
    /// window changes via `.id(window.id)` on this view).
    @State private var store = PaneRuntimeStore()
    @State private var lastGridSize: CGSize? = nil
    @State private var lastPushedSize: (cols: Int, rows: Int)? = nil

    /// The layout actually painted: the collapsed single leaf while zoomed,
    /// otherwise the full layout.
    private var renderLayout: WindowLayout? {
        window.isZoomed ? (window.visibleLayout ?? window.layout) : window.layout
    }

    /// One header per pane, exactly one cell tall, so the reserved-row math
    /// stays exact. Headers only appear when more than one pane is visible.
    private var headerHeight: CGFloat {
        showsHeaders ? cellSize.height : 0
    }

    private var showsHeaders: Bool {
        (renderLayout?.paneCount ?? 1) > 1
    }

    /// Rows reserved from the tmux client size for the deepest stack of pane
    /// headers (so surfaces stay exact cell multiples and still fit on screen).
    private var reservedHeaderRows: Int {
        guard showsHeaders, let root = renderLayout?.root else { return 0 }
        return PaneLayoutMath.maxVerticalLeaves(root)
    }

    private var paneFrames: [PaneFrame] {
        guard let root = renderLayout?.root else { return [] }
        return PaneLayoutMath.frames(root: root, cellSize: cellSize, headerHeight: headerHeight)
    }

    /// Hairline thickness for the gutter dividers (1pt, matching the app's other
    /// hairline borders). Kept off the cell math so surfaces stay exact.
    private let dividerThickness: CGFloat = 1

    /// Hairline lines drawn in the 1-cell gutters between split panes. Only when
    /// more than one pane is visible (single/zoomed windows have no gutters).
    private var paneDividers: [CGRect] {
        guard showsHeaders, let root = renderLayout?.root else { return [] }
        return PaneLayoutMath.dividers(
            root: root, cellSize: cellSize, headerHeight: headerHeight, thickness: dividerThickness
        )
    }

    var body: some View {
        GeometryReader { geo in
            if compactSinglePane {
                compactPaneGrid(in: geo.size)
                    .onAppear {
                        installPaneRefreshHook()
                    }
                    .onChange(of: pruneKey) { _, _ in pruneRuntimes() }
                    .onChange(of: window.activePaneId) { _, activeId in
                        if let activeId,
                           let runtime = store.existingRuntime(for: activeId) {
                            onFocusedBoxChanged(runtime.box)
                        }
                    }
                    .onChange(of: compactPaneGeometryKey) { _, _ in
                        // `%layout-change` updates the SwiftUI frame, but the
                        // pane sink still contains the capture from before the
                        // compact client expanded. Repaint on the next runloop
                        // after the new bounds reach SwiftTerm; otherwise the
                        // first pane stays half-width until focus changes.
                        // While a peer holds the grid the controller owes it
                        // instead (P7): its every relayout would cost a deep
                        // capture here.
                        guard let paneID = window.activePaneId else { return }
                        DispatchQueue.main.async {
                            guard tmux.activePaneId == paneID else { return }
                            tmux.refreshPaneAfterCompactGeometryChange(paneId: paneID)
                        }
                    }
            } else {
                let frames = paneFrames
                let layoutBounds = paneLayoutBounds(frames)

                ZStack(alignment: .topLeading) {
                    if terminalBackground == nil {
                        backgroundColor
                    }

                    // Hairline dividers in the 1-cell gutters between split panes.
                    // Drawn under the panes/headers (they only fill gutter gaps, so
                    // they never underlap a surface) and under the focus ring.
                    ForEach(paneDividers, id: \.self) { line in
                        Rectangle()
                            .fill(chrome.border)
                            .frame(width: line.width, height: line.height)
                            .offset(x: line.minX, y: line.minY)
                            .allowsHitTesting(false)
                    }

                    // Pane surfaces, positioned by `.offset` (render-only, so it
                    // doesn't disturb the layout the way an explicit position
                    // would). Header chrome and focus rings stack above them.
                    ForEach(frames) { frame in
                        let surfaceSize = TerminalCellMetrics.surfaceSize(
                            for: frame.surfaceFrame.size,
                            cellSize: cellSize
                        )
                        paneSurface(
                            paneId: frame.paneId,
                            isFocused: frame.paneId == window.activePaneId
                        )
                        .frame(width: surfaceSize.width, height: surfaceSize.height, alignment: .topLeading)
                        .frame(width: frame.surfaceFrame.width, height: frame.surfaceFrame.height, alignment: .topLeading)
                        .clipped()
                        .contentShape(Rectangle())
                        .offset(x: frame.surfaceFrame.minX, y: frame.surfaceFrame.minY)
                    }

                    // One continuous header bar per row of panes (segments merge
                    // across the gutters), shared with the mosh chrome overlay.
                    if showsHeaders {
                        PaneHeaderBarLayer(
                            frames: frames,
                            titles: Dictionary(uniqueKeysWithValues: frames.map {
                                ($0.paneId, paneTitle($0.paneId))
                            }),
                            activePaneId: window.activePaneId,
                            chrome: chrome,
                            baseColor: backgroundColor,
                            hasImageBackground: terminalBackground != nil,
                            layoutBounds: layoutBounds,
                            containerSize: geo.size,
                            cellWidth: cellSize.width,
                            onClose: { paneId in
                                onUserActivity?()
                                _ = sessionCommands.dispatch(
                                    .closeTmuxPane(paneId.description)
                                )
                            },
                            sessionID: sessionID,
                            sessionIsActive: sessionIsActive
                        )
                    }

                    ForEach(frames) { frame in
                        if frame.paneId == window.activePaneId, frames.count > 1 {
                            PaneGridFocusRing(
                                frame: frame,
                                layoutBounds: layoutBounds,
                                containerSize: geo.size,
                                color: chrome.accent.opacity(0.9)
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onAppear {
                    installPaneRefreshHook()
                    pushGridSize(geo.size)
                }
                .onChange(of: geo.size) { _, newSize in pushGridSize(newSize) }
                .onChange(of: reservedHeaderRows) { _, _ in
                    if let size = lastGridSize { pushGridSize(size) }
                }
                .onChange(of: pruneKey) { _, _ in pruneRuntimes() }
                .onChange(of: window.activePaneId) { _, activeId in
                    if let activeId, let runtime = store.existingRuntime(for: activeId) {
                        onFocusedBoxChanged(runtime.box)
                    }
                }
            }
        }
        .onDisappear {
            for paneId in store.paneIds {
                onPaneSurfaceRetired?(paneId)
            }
            store.unregisterAll(from: renderDropSummary)
        }
        .onChange(of: inputSuppressed) { _, suppressed in
            // Typing the gate now drops at apply time already sits in the
            // panes' UIKit input mirrors; later edits must not delete it
            // remotely (S5′).
            guard suppressed else { return }
            for paneId in store.paneIds {
                store.existingRuntime(for: paneId)?.box.noteOutOfBandInput()
            }
        }
    }

    @ViewBuilder
    private func compactPaneGrid(in viewport: CGSize) -> some View {
        if let paneID = window.activePaneId,
           let rect = compactPaneRect(paneID),
           rect.width > 0,
           rect.height > 0 {
            let paneSize = CGSize(
                width: CGFloat(rect.width) * cellSize.width,
                height: CGFloat(rect.height) * cellSize.height
            )
            let surfaceSize = TerminalCellMetrics.surfaceSize(for: paneSize, cellSize: cellSize)
            let scale = min(
                viewport.width / paneSize.width,
                viewport.height / paneSize.height
            )

            ZStack {
                if terminalBackground == nil { backgroundColor }
                paneSurface(paneId: paneID, isFocused: true)
                    .frame(width: surfaceSize.width, height: surfaceSize.height, alignment: .topLeading)
                    .frame(width: paneSize.width, height: paneSize.height, alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())
                    .scaleEffect(scale)
                    .position(x: viewport.width / 2, y: viewport.height / 2)
                    .id(paneID)
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
        } else {
            backgroundColor
        }
    }

    private func compactPaneRect(_ paneID: PaneId) -> CellRect? {
        window.panes.first(where: { $0.id == paneID })?.contentRect
            ?? window.layout?.leaves.first(where: { $0.paneId == paneID })?.rect
    }

    private var compactPaneGeometryKey: String {
        guard let paneID = window.activePaneId,
              let rect = compactPaneRect(paneID)
        else { return "nil" }
        return "\(paneID.description):\(rect.width)x\(rect.height)+\(rect.x)+\(rect.y)"
    }

    // MARK: - Pane surface

    @ViewBuilder
    private func paneSurface(paneId: PaneId, isFocused: Bool) -> some View {
        let runtime = store.runtime(for: paneId, renderDropSummary: renderDropSummary)
        let agentScrollPrevention = agentScrollPreventionForPane(paneId)

        ZStack {
            TerminalSurfaceBound(
                initialData: [],
                onMade: { view in runtime.box.attach(view) },
                onReady: {
                    runtime.box.markRenderReady()
                    // Register this pane's sink and rebuild it from capture.
                    // The sink intentionally does NOT feed the SwipePad shell-
                    // integration tracker: in grid mode (always -CC) the magic-
                    // puck resolves the focused process via a pane-scoped tmux
                    // `display-message` query, never shellIntegration's OSC
                    // markers, so feeding it per-pane output would be dead work
                    // (and feeding ALL panes would interleave its parsing). It
                    // is fed only on the shared single-pane / passthrough path.
                    tmux.setPaneRenderSurface(
                        paneId,
                        legacyFeed: { [box = runtime.box] slice in
                            box.feed(slice)
                        },
                        bind: { [box = runtime.box] owner, scrollbackLimit in
                            guard let windowID = owner.windowID,
                                  let ownerPaneID = owner.paneID,
                                  ownerPaneID == paneId
                            else { return }
                            // A deepen rebinds this exact window/pane under a
                            // new owner epoch; only a real identity change
                            // invalidates the pane's credited history depth.
                            let previousOwner = box.boundOwner
                            onPaneSurfaceRebound?(
                                paneId,
                                previousOwner?.windowId != windowID
                                    || previousOwner?.paneId != ownerPaneID
                            )
                            box.bind(
                                owner: TerminalRenderOwner(
                                    windowId: windowID,
                                    paneId: ownerPaneID,
                                    epoch: owner.epoch
                                ),
                                restoringScrollbackLimit: scrollbackLimit
                            )
                        },
                        feed: { [box = runtime.box] owner, slice in
                            guard let windowID = owner.windowID,
                                  let ownerPaneID = owner.paneID,
                                  ownerPaneID == paneId
                            else { return }
                            box.feed(
                                owner: TerminalRenderOwner(
                                    windowId: windowID,
                                    paneId: ownerPaneID,
                                    epoch: owner.epoch
                                ),
                                slice
                            )
                        },
                        state: { [box = runtime.box] in
                            guard let terminal = box.view?.getTerminal() else { return nil }
                            return (
                                altScreen: terminal.isCurrentBufferAlternate,
                                mouseMode: terminal.mouseMode == .off ? .off : .tracking,
                                columns: terminal.cols,
                                rows: terminal.rows
                            )
                        }
                    )
                    onPaneSurfaceReady?(paneId, runtime.box)
                    tmux.refreshPane(paneId: paneId, deep: isFocused)
                    if isFocused { onFocusedBoxChanged(runtime.box) }
                },
                onSend: { [box = runtime.box] bytes in
                    guard !inputSuppressed else {
                        // Dropped bytes never reached the PTY: the UIKit
                        // editing mirror must not believe they did (L10).
                        box.noteOutOfBandInput()
                        return
                    }
                    onUserActivity?()
                    // A receipt would make this authority-neutral; grid typing stays gated.
                    _ = sessionCommands.dispatch(.sendTmuxPaneInput(
                        data: Data(bytes),
                        paneID: paneId.description,
                        receipt: nil
                    ))
                },
                onResize: { _, _ in
                    // Grid mode is size-authoritative via pushGridSize; per-pane
                    // SwiftTerm sizeChanged callbacks are inert here.
                },
                onTitle: { _ in },
                onUserActivity: onUserActivity,
                // A reader who typed or scrolled since a rebuild has moved
                // on: its deep capture must not put them back.
                onReaderInput: { [box = runtime.box] in box.noteReaderInput() },
                focusOnlyTap: isFocused ? nil : {
                    onUserActivity?()
                    modifierState.requestSoftwareKeyboardOnTerminalTap()
                    _ = sessionCommands.dispatch(.selectTmuxPane(paneId.description))
                },
                onBell: { [paneId] in onPaneBell(paneTitle(paneId)) },
                onOpenLink: { link in
                    guard onOpenLink?(link) == true else { return false }
                    _ = runtime.box.view?.resignFirstResponder()
                    return true
                },
                onPrimaryScrollbackUnderflow: { [paneId] view, pointsY, proposedOffsetY, maxOffsetY in
                    onPanePrimaryScrollbackUnderflow?(
                        paneId,
                        view,
                        pointsY,
                        proposedOffsetY,
                        maxOffsetY
                    )
                },
                agentScrollBlockingActive: agentScrollPrevention != nil,
                onAgentScrollBlocked: { [paneId] in onAgentScrollBlocked(paneId) },
                mouseReportingImpliesAltScreen: false,
                suppressDirectColorQueryResponses: true,
                softwareModifierState: modifierState,
                tmuxShortcutsEnabled: tmuxShortcutsEnabled,
                onTmuxShortcut: onTmuxShortcut,
                onFindShortcut: onFindShortcut,
                onSwitcherShortcut: onSwitcherShortcut,
                onOpenSettings: onOpenSettings,
                onOpenAgentCenter: onOpenAgentCenter,
                // Structural single-claimant: only the focused pane reclaims
                // first responder (and not while the find bar holds it).
                suppressFirstResponderReclaim: !isFocused || suppressFindReclaim,
                forceResignFirstResponder: forceResignFirstResponder,
                coveringSheetPresented: coveringSheetPresented,
                onHardwareKey: nil,
                refusesInput: inputSuppressed,
                onTerminalScrolled: { [paneId] view in
                    onPaneScrolled?(paneId, view)
                },
                onNativeScrollFrame: { [paneId] view, previousOffsetY in
                    onPaneNativeScrollFrame?(paneId, view, previousOffsetY)
                },
                onScrollDiagnostic: { [paneId] message in
                    onScrollDiagnostic(paneId, message)
                },
                onSelectionPathAction: onSelectionPathAction,
                // Bare ⌘[/⌘] cycle panes only while a grid is mounted.
                paneCycleEnabled: true,
                terminalBackground: terminalBackground
            )
        }
        // Deep-on-first-focus: a pane mounted as a background sibling gets a
        // shallow refresh; when it becomes the active pane, pull its full
        // scrollback so scroll/find never hit an empty buffer.
        .onChange(of: window.activePaneId) { _, activeId in
            if activeId == paneId {
                tmux.refreshPane(paneId: paneId, deep: true)
            }
        }
        .onDisappear {
            // Snapshot kitty/2004 before the surface is torn down (window swap,
            // zoom collapse) so it restores on the next swap-in repaint.
            if let terminal = runtime.box.view?.getTerminal() {
                kittyPaneModes.snapshot(paneId, from: terminal)
            }
            tmux.setPaneSink(paneId, nil)
            // Clearing the sink undeclares this render surface, so nothing
            // credited for it survives.
            onPaneSurfaceRetired?(paneId)
        }
    }

    // MARK: - Titles

    /// The label shown in a pane's header. Mirrors the tab's `displayName`
    /// policy, per pane: prefer an app-SET (non-default) `pane_title` — tmux's
    /// `pane_title` defaults to the hostname, which is useless as a label — and
    /// otherwise fall back to the pane's foreground command (`pane_current_command`,
    /// the per-pane analog of the window name that the tab shows: "htop", "vim",
    /// "zsh"). Window name / pane id are last-ditch fallbacks.
    private func paneTitle(_ paneId: PaneId) -> String {
        let pane = window.panes.first(where: { $0.id == paneId })
        if let pane, !pane.titleIsDefault,
           let title = nonEmpty(pane.title) {
            return title
        }
        if let command = nonEmpty(pane?.currentCommand) {
            return command
        }
        if let name = nonEmpty(window.windowName) {
            return name
        }
        return paneId.description
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - paneDidRefresh hook

    /// On every per-pane capture-repaint: restore that pane's kitty/2004 modes
    /// and, if it's the focused pane, re-run any open find against it.
    ///
    /// Installed on appear and deliberately NOT cleared on disappear: a window
    /// switch recreates this view via `.id(window.id)`, and onAppear(new) /
    /// onDisappear(old) ordering is unspecified — clearing on disappear could
    /// nil out the hook the incoming grid just installed. The incoming grid's
    /// onAppear overwrites it instead. `tmux` is captured weakly so the hook
    /// (stored on `tmux`) doesn't retain it; the single-pane path never fires
    /// `refreshPane`, so a stale hook is inert until the next grid overwrites it.
    private func installPaneRefreshHook() {
        // Truthful local-buffer state for repaint assembly (same stale-hook
        // reasoning as below: gated on this grid's store, overwritten by the
        // incoming grid). Without it, refocusing a pane whose TUI is live on
        // the alt screen prints the saved-primary rows INTO that alt screen.
        tmux.paneLocalAltScreenProbe = { [store] paneId in
            store.existingRuntime(for: paneId)?.box.view?
                .getTerminal().isCurrentBufferAlternate ?? false
        }
        tmux.paneDidRefresh = { [weak tmux, store, kittyPaneModes, onFocusedPaneRefreshed, onScrollDiagnostic] paneId in
            guard let tmux else { return }
            // Gate the ENTIRE hook on this grid owning a runtime for the pane.
            // The closure captures THIS grid's `store`, which can only reach
            // this grid's boxes — so a stale hook (fired in the unspecified
            // gap between an outgoing grid's onDisappear and the incoming
            // grid's onAppear-overwrite, or under pane-id reuse) can never
            // touch another window's panes; it simply no-ops here. This also
            // keeps the find re-search scoped to a pane this grid renders.
            guard let runtime = store.existingRuntime(for: paneId) else { return }
            kittyPaneModes.restore(paneId, into: runtime.box)
            // Post-repaint local-terminal snapshot: pairs with TmuxControlDiag's
            // repaint-width line (capture rows / client size) so a mismatch
            // between what tmux painted and what the local surface holds —
            // wrong row count, unexpected buffer, off-bottom offset — is
            // visible in one log read.
            if let view = runtime.box.view {
                let terminal = view.getTerminal()
                let maxOffsetY = max(0, view.contentSize.height - view.bounds.height)
                onScrollDiagnostic(
                    paneId,
                    "pane-repaint-applied cols=\(terminal.cols) rows=\(terminal.rows) alt=\(terminal.isCurrentBufferAlternate) mouse=\(terminal.mouseMode != .off) off=\(String(format: "%.1f", view.contentOffset.y))/\(String(format: "%.1f", maxOffsetY)) content=\(String(format: "%.1f", view.contentSize.height)) bounds=\(String(format: "%.1f", view.bounds.height)) focused=\(paneId == tmux.activePaneId)"
                )
            }
            if paneId == tmux.activePaneId {
                onFocusedPaneRefreshed()
            }
        }
    }

    // MARK: - Runtime lifecycle

    /// A value that changes whenever the FULL pane set changes, so we can prune
    /// runtimes for panes that no longer exist (killed).
    private var pruneKey: String {
        (window.layout?.paneIds ?? []).map(\.description).joined(separator: ",")
    }

    private func pruneRuntimes() {
        let liveIds = Set(window.layout?.paneIds ?? [])
        for paneId in store.paneIds where !liveIds.contains(paneId) {
            onPaneSurfaceRetired?(paneId)
        }
        store.prune(
            keeping: liveIds,
            controller: tmux,
            kitty: kittyPaneModes,
            renderDropSummary: renderDropSummary
        )
    }

    // MARK: - Size authority

    private func pushGridSize(_ size: CGSize) {
        guard cellSize.width > 0, cellSize.height > 0 else { return }
        // Ignore SwiftUI's pre-layout zero/sub-cell passes — pushing 1×1 would
        // make tmux reflow every pane to a single cell and the refreshPane
        // captures would paint that tiny layout until a real size arrives.
        guard size.width >= cellSize.width, size.height >= cellSize.height else { return }
        lastGridSize = size
        let cols = max(1, Int(size.width / cellSize.width))
        // Reserve rows for the deepest header stack so per-pane surfaces stay
        // exact cell multiples (parity) and the grid still fits the bounds.
        let rows = max(1, Int(size.height / cellSize.height) - reservedHeaderRows)
        if let last = lastPushedSize, last.cols == cols, last.rows == rows { return }
        lastPushedSize = (cols, rows)
        sessionCommands.resize(columns: cols, rows: rows)
    }

}

/// Small transient toast for a failed pane operation (e.g. tmux refusing a
/// split because a pane would be too small).
struct PaneCommandToast: View {
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    let message: String
    let T: DesignTokens

    var body: some View {
        Text(verbatim: message)
            .font(Typography.ui(size: 13, weight: .medium))
            .foregroundStyle(T.fg)
            .lineLimit(2)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .floatingGlass((appearance?.chromeMaterial ?? .highestSupported), tint: T.sidebarBg, solidFill: T.chromeSolidBg,
                           in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(T.amber.opacity(0.55), lineWidth: 1))
            .padding(.horizontal, 24)
    }
}
