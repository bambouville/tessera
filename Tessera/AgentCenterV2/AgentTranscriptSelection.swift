// Tessera/AgentCenterV2/AgentTranscriptSelection.swift
//
// "Open in Artifacts" and "Reveal in Files" on text selected in an Agent
// Center thread transcript: the terminal selection menu's two path actions,
// with the same gates, resolution and miss messages. The decision and the
// actions live here; `AgentTranscriptEditMenuHook` adds the items to the
// system edit menu, scoped by the marker below to the transcript's scroll
// view. Nothing here connects or reconnects a session: Files work needs the
// thread's bound session to be connected already.

import SwiftUI
import UIKit
import TesseraArtifactsCore
import TesseraCore

// MARK: - Decision

/// What a thread offers its transcript's selection menu. Read when the menu
/// opens and again when an item fires, so a session that dropped in between
/// gets a miss rather than a connection.
struct AgentTranscriptSelectionThread: Equatable {
    /// The thread's host. Artifact tabs belong to it, as edit cards' do.
    let hostID: UUID
    /// The bound live session, when the thread has a terminal binding.
    var boundSessionID: UUID?
    /// That session's transport is connected. Resolving over Files and
    /// revealing in its Files panel both need it.
    var sessionConnected: Bool
    /// The bound pane's current directory, when the app knows it.
    var directory: String?
    /// An artifacts opener is installed (none in previews and extensions).
    var canOpenArtifacts: Bool

    var revealSessionID: UUID? { sessionConnected ? boundSessionID : nil }
}

enum AgentTranscriptSelectionItem: String, CaseIterable {
    case openInArtifacts
    case revealInFiles
    case openInSafari

    /// The terminal's own menu titles.
    var title: String {
        switch self {
        case .openInArtifacts: return String(localized: "Open in Artifacts")
        case .openInSafari: return String(localized: "Open in Safari")
        case .revealInFiles: return String(localized: "Reveal in Files")
        }
    }
}

enum AgentTranscriptSelectionPolicy {
    enum Kind: Equatable {
        /// A link to a port on the host's own loopback.
        case link
        /// Plausibly a remote path, by the terminal's gate.
        case path
        case other
    }

    /// Longest selection worth classifying. Paths and links are short; a
    /// swipe over a whole reply must stay as cheap as an ordinary copy.
    static let maximumSelectionUTF8 = 4_096

    static func kind(of selection: String) -> Kind {
        guard selection.utf8.count <= maximumSelectionUTF8 else { return .other }
        let trimmed = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .other }
        switch ArtifactsLinkClassifier.classify(trimmed) {
        case .remoteLoopback, .external:
            return ArtifactsWebPolicy.valid(trimmed) ? .link : .other
        case .refused:
            // A link is never a path, even though it contains slashes.
            return .other
        case .unsupported:
            break
        }
        // Other schemes (file://, ftp://, ssh://) are links too.
        guard trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*://"#, options: .regularExpression) == nil,
              RemotePathResolver.isPlausiblePath(trimmed) else { return .other }
        return .path
    }

    /// The items for one selection, in menu order. Empty keeps the system
    /// menu exactly as it was.
    static func items(
        for selection: String, thread: AgentTranscriptSelectionThread?
    ) -> [AgentTranscriptSelectionItem] {
        guard let thread else { return [] }
        switch kind(of: selection) {
        case .link:
            var items: [AgentTranscriptSelectionItem] = thread.canOpenArtifacts ? [.openInArtifacts] : []
            if !ArtifactsWebPolicy.isLoopback(selection) { items.append(.openInSafari) }
            return items
        case .path:
            var items: [AgentTranscriptSelectionItem] = []
            if thread.canOpenArtifacts { items.append(.openInArtifacts) }
            if thread.revealSessionID != nil { items.append(.revealInFiles) }
            return items
        case .other:
            return []
        }
    }
}

/// Markdown destinations have a broader grammar than selected prose. Keep
/// this in parity with Android's agentTranscriptLinkPath, without widening
/// the selection gate (ordinary text must never acquire a link).
enum AgentTranscriptLinkDestination {
    private static let editorLocation = #":[0-9]+(?::[0-9]+)?$"#
    private static let scheme = #"^[A-Za-z][A-Za-z0-9+.-]*:"#
    private static let internalScheme = "tessera-agent-file"

    static func path(_ destination: String) -> String? {
        var path = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path.utf16.count <= 4_096,
              !path.hasPrefix("#"), !path.hasPrefix("?") else { return nil }
        let prefix = path.prefix(while: { $0 != ":" }).lowercased()
        guard prefix != "mailto", prefix != "tel" else { return nil }
        if path.lowercased().hasPrefix("file:") {
            // URLComponents repairs malformed percent escapes; validate the
            // original first, as java.net.URI does on Android.
            guard validFileURI(path),
                  let url = URLComponents(string: path),
                  url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
                  url.user == nil, url.password == nil, url.port == nil,
                  url.percentEncodedPath.hasPrefix("/") else { return nil }
            path = url.percentEncodedPath
        } else {
            path = String(path.prefix(while: { $0 != "?" && $0 != "#" }))
        }
        // Strip only raw URL components and editor suffixes. Encoded #, ?
        // and : are filename characters, even when they decode to #L12/:12.
        path = path.replacingOccurrences(of: editorLocation, with: "", options: .regularExpression)
        guard path.range(of: scheme, options: .regularExpression) == nil,
              let decoded = percentDecoded(path) else { return nil }
        path = decoded
        guard !path.isEmpty, !path.unicodeScalars.contains(where: {
            $0.value <= 0x1F || (0x7F...0x9F).contains($0.value)
        }) else { return nil }
        return path
    }

    /// Foundation repairs characters which java.net.URI rejects. Validate
    /// the original file URI, including the fragment we later discard.
    private static func validFileURI(_ value: String) -> Bool {
        let ascii = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'();/?:@&=+$,%#[]")
        guard value.unicodeScalars.allSatisfy({ scalar in
            if scalar.value < 128 { return ascii.contains(scalar) }
            return !(0x7F...0x9F).contains(scalar.value) && !scalar.properties.isWhitespace
        }), value.filter({ $0 == "#" }).count <= 1,
        value.range(of: #"%(?![0-9A-Fa-f]{2})"#, options: .regularExpression) == nil else { return false }
        var rawPath = String(value.dropFirst(5).prefix(while: { $0 != "#" && $0 != "?" }))
        if rawPath.hasPrefix("//") {
            let authorityAndPath = rawPath.dropFirst(2)
            rawPath = authorityAndPath.firstIndex(of: "/").map { String(authorityAndPath[$0...]) } ?? ""
        }
        return !rawPath.contains("[") && !rawPath.contains("]")
    }

    /// URLDecoder on Android replaces malformed UTF-8, rejects malformed
    /// percent escapes, and (with its + protection) preserves literal pluses.
    private static func percentDecoded(_ value: String) -> String? {
        let bytes = Array(value.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: return nil
            }
        }
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count, let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) else { return nil }
                decoded.append(high * 16 + low)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    static func url(_ destination: String?) -> URL? {
        guard let destination else { return nil }
        if path(destination) != nil {
            // Preserve the original spelling across SwiftUI URL handling,
            // including relative paths and literal percent signs. This URL
            // is consumed only by the transcript, never the system opener.
            var url = URLComponents()
            url.scheme = internalScheme
            url.host = "open"
            url.queryItems = [URLQueryItem(name: "destination", value: destination)]
            return url.url
        }
        guard let url = URL(string: destination),
              ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    static func destination(_ url: URL) -> String {
        if url.scheme == internalScheme, url.host == "open",
           let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "destination" })?.value { return value }
        return url.absoluteString
    }

    static func filePath(_ url: URL) -> String? { path(destination(url)) }
}

/// UIKit's link menu classifies the destination, never the displayed label.
@MainActor
enum AgentTranscriptFileLinkMenu {
    static func menu(for url: URL, in view: UIView) -> UIMenu? {
        guard AgentTranscriptLinkDestination.filePath(url) != nil,
              let context = AgentTranscriptSelectionRegistry.context(enclosing: view),
              context.thread()?.canOpenArtifacts == true else { return nil }
        let action = UIAction(title: AgentTranscriptSelectionItem.openInArtifacts.title) { [weak context] _ in
            context?.openLinkPath(AgentTranscriptLinkDestination.destination(url))
        }
        return UIMenu(children: [action])
    }
}

// MARK: - Actions

/// Runs a chosen item. Every dependency is injected so the routing is
/// testable without a session, and so the host-free fixture can stand in a
/// mock Files bridge.
@MainActor
struct AgentTranscriptSelectionPerformer {
    /// The thread as it is now.
    var thread: () -> AgentTranscriptSelectionThread?
    var openArtifact: ((ArtifactOpenRequest) -> Void)?
    /// The Files bridge the bound session's own panel uses (the terminal
    /// connects it on a selection action the same way).
    var bridge: (_ sessionID: UUID) -> (any FileBridging)?
    /// Asks that session to reveal `directory` in its Files panel and
    /// switches to it, as Agent Center's "open terminal" does.
    var reveal: (_ sessionID: UUID, _ directory: String) -> Void
    /// Agent Center's notice surface.
    var report: (String) -> Void
    /// Ends the text selection once an item has acted. It runs after the
    /// action because resigning can rebuild the input views synchronously
    /// (1.8 s on a fresh simulator process), and it resigns only a
    /// transcript's read-only selection: a reveal may already have moved
    /// focus to the terminal.
    var clearSelection: () -> Void = {
        guard let responder = UIResponder.agentSelectionFirstResponder() as? UIView,
              AgentTranscriptSelectionRegistry.context(enclosing: responder) != nil,
              AgentTranscriptEditMenuHook.selectedText(of: responder) != nil else { return }
        responder.resignFirstResponder()
    }

    func perform(_ item: AgentTranscriptSelectionItem, selection raw: String) async {
        guard let thread = thread() else { return }
        let selection = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if item == .openInSafari {
            guard ArtifactsWebPolicy.valid(selection), !ArtifactsWebPolicy.isLoopback(selection), let url = URL(string: selection) else { return }
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            clearSelection()
            return
        }
        switch AgentTranscriptSelectionPolicy.kind(of: selection) {
        case .link:
            // Exactly the terminal's page request; the store plans the
            // forward over a session that is already connected, or shows
            // the tab offline. Nothing connects here.
            guard item == .openInArtifacts, let openArtifact,
                  let request = ArtifactTerminalLinkRouting.request(
                      for: selection, hostID: thread.hostID,
                      sessionID: thread.boundSessionID, canOpenArtifact: true
                  ) else { return }
            openArtifact(request)
            clearSelection()
        case .path:
            await performPath(item, selection: selection, thread: thread)
        case .other:
            return
        }
    }

    /// A structured destination uses exact resolution, never prose cleanup
    /// or whitespace guessing. Relative destinations anchor as Android's do.
    @discardableResult
    func openLinkPath(_ destination: String) async -> Bool {
        guard var path = AgentTranscriptLinkDestination.path(destination) else { return false }
        guard let thread = thread() else { return true }
        if !path.hasPrefix("/"), !path.hasPrefix("~") {
            guard let absolute = RemotePathResolver.expandExactPath(path, home: nil, cwd: thread.directory) else {
                report(RemotePathResolver.noDirectorySignalMessage(for: path))
                return true
            }
            path = absolute
        }
        await performPath(.openInArtifacts, selection: path, thread: thread, exact: true)
        return true
    }

    private func performPath(_ item: AgentTranscriptSelectionItem, selection: String,
                             thread: AgentTranscriptSelectionThread, exact: Bool = false) async {
        if let sessionID = thread.revealSessionID, let bridge = bridge(sessionID) {
            await resolveOverFiles(item, selection: selection, thread: thread, sessionID: sessionID, bridge: bridge, exact: exact)
        } else {
            openWithoutFiles(item, selection: selection, thread: thread, exact: exact)
        }
    }

    /// Connected session: the terminal's route, over the same bridge.
    private func resolveOverFiles(
        _ item: AgentTranscriptSelectionItem, selection: String,
        thread: AgentTranscriptSelectionThread, sessionID: UUID, bridge: any FileBridging, exact: Bool
    ) async {
        let resolution: RemotePathResolution
        do {
            try await bridge.connect()
            if exact {
                guard let absolute = RemotePathResolver.expandExactPath(
                    selection, home: bridge.homeDirectory, cwd: thread.directory
                ) else {
                    report(RemotePathResolver.noDirectorySignalMessage(for: selection))
                    return
                }
                resolution = try await RemotePathResolver.resolve(absolute: absolute, bridge: bridge)
            } else {
                resolution = try await RemotePathResolver.resolveSelection(
                    selection, bridge: bridge, cwd: thread.directory)
            }
        } catch {
            report((error as? FileBridgeError)?.errorDescription ?? error.localizedDescription)
            return
        }
        switch (resolution, item) {
        case (.file(let entry), .openInArtifacts):
            guard let openArtifact else { return }
            openArtifact(ArtifactOpenRequest(
                hostID: thread.hostID, target: .file(path: entry.path),
                origin: .terminalSelection, sessionID: sessionID
            ))
            clearSelection()
        case (.file(let entry), .revealInFiles):
            reveal(sessionID, (entry.path as NSString).deletingLastPathComponent)
            clearSelection()
        case (.directory(let path), .openInArtifacts), (.directory(let path), .revealInFiles):
            // A directory opens in Files, as the terminal's does.
            reveal(sessionID, path)
            clearSelection()
        case (.file, .openInSafari), (.directory, .openInSafari):
            // Safari handles validated web links above, never remote Files paths.
            return
        }
    }

    /// No connected session: only the host-level opener, which never
    /// connects. An absolute path opens as the host's file tab (it loads
    /// once Files is connected); anything that needs the host to anchor it
    /// is a miss.
    private func openWithoutFiles(
        _ item: AgentTranscriptSelectionItem, selection: String, thread: AgentTranscriptSelectionThread, exact: Bool
    ) {
        guard item == .openInArtifacts, let openArtifact else {
            report(FileBridgeError.notConnected.errorDescription ?? "")
            return
        }
        let candidates = exact ? [selection] : RemotePathResolver.pathCandidates(from: selection)
        guard let candidate = candidates.first else {
            report(String(localized: "Selection doesn't look like a path."))
            return
        }
        // No bridge, so no home: `~` can't anchor without the host.
        guard let absolute = candidates.lazy
            .compactMap({ exact
                ? RemotePathResolver.expandExactPath($0, home: nil, cwd: thread.directory)
                : RemotePathResolver.expand($0, home: nil, cwd: thread.directory) }).first else {
            report(candidate.hasPrefix("~")
                ? FileBridgeError.notConnected.errorDescription ?? ""
                : RemotePathResolver.noDirectorySignalMessage(for: candidate))
            return
        }
        openArtifact(ArtifactOpenRequest(
            hostID: thread.hostID, target: .file(path: absolute),
            origin: .terminalSelection, sessionID: thread.boundSessionID
        ))
        clearSelection()
    }

    /// The live thread, read from the presentation model and the sessions.
    static func liveThread(
        _ threadID: AgentThreadID,
        model: AgentCenterV2PresentationModel,
        sessions: SessionRegistry?,
        canOpenArtifacts: Bool
    ) -> AgentTranscriptSelectionThread? {
        let detail = model.selectedThreadForDetail
        guard let snapshot = model.threadSnapshots[threadID]
                ?? (detail?.summary.id == threadID ? detail : nil) else { return nil }
        let binding = snapshot.binding
        let live = binding.flatMap { sessions?.session(for: $0.liveSessionID) }
        return AgentTranscriptSelectionThread(
            hostID: threadID.hostID,
            boundSessionID: binding?.liveSessionID,
            sessionConnected: live?.session.terminalSession.state == .connected,
            directory: AgentRailPolicy.threadWorkingDirectory(
                snapshot, hostID: threadID.hostID, sessions: sessions, known: model.threadFilesDirectories),
            canOpenArtifacts: canOpenArtifacts
        )
    }
}

// MARK: - Transcript marker

/// One transcript's menu context. The marker owns it and registers it
/// against the transcript's `UIScrollView` weakly on both sides, so it
/// neither retains nor outlives the view.
@MainActor
final class AgentTranscriptSelectionContext: NSObject {
    var threadID: AgentThreadID?
    var openLinkPath: (String) -> Void = { _ in }
    var thread: () -> AgentTranscriptSelectionThread? = { nil }
    var perform: (AgentTranscriptSelectionItem, String) -> Void = { _, _ in }
}

@MainActor
enum AgentTranscriptSelectionRegistry {
    private static let contexts = NSMapTable<UIScrollView, AgentTranscriptSelectionContext>.weakToWeakObjects()
    private static var registered = 0

    /// The edit-menu hook bails out on this before any other work.
    static var hasTranscripts: Bool { registered > 0 }

    static func register(_ context: AgentTranscriptSelectionContext, for scrollView: UIScrollView) {
        if contexts.object(forKey: scrollView) == nil { registered += 1 }
        contexts.setObject(context, forKey: scrollView)
    }

    static func unregister(_ context: AgentTranscriptSelectionContext, from scrollView: UIScrollView) {
        guard contexts.object(forKey: scrollView) === context else { return }
        contexts.removeObject(forKey: scrollView)
        registered = max(0, registered - 1)
    }

    /// The background marker owns the same live performer as the selection
    /// menu. A URL tap must use that scope rather than reconstruct session state.
    static func openLinkPath(_ url: URL, threadID: AgentThreadID) -> Bool {
        guard AgentTranscriptLinkDestination.filePath(url) != nil else { return false }
        guard let enumerator = contexts.objectEnumerator() else { return false }
        for case let context as AgentTranscriptSelectionContext in enumerator {
            if context.threadID == threadID {
                context.openLinkPath(AgentTranscriptLinkDestination.destination(url))
                return true
            }
        }
        return false
    }

    /// The context of the first marked scroll view above `view`. Every
    /// superview is walked: an inner scroll view (a code block) may come
    /// before the transcript's own.
    static func context(enclosing view: UIView?) -> AgentTranscriptSelectionContext? {
        var ancestor = view
        while let current = ancestor {
            if let scrollView = current as? UIScrollView, let context = contexts.object(forKey: scrollView) {
                return context
            }
            ancestor = current.superview
        }
        return nil
    }
}

// MARK: - Clearing a selection

/// A transcript selection used to stay until its own text was tapped again: a
/// tap or click on another paragraph, a blank row or the sidebar left the
/// words highlighted (device report 2026-11-29). SwiftUI lays one
/// `TextSelectionInteractionView` over a transcript's selectable text and
/// keeps its selection wherever a tap lands. One observer per window clears a
/// transcript selection when a single tap or click ends outside its highlight.
///
/// It waits out a double tap, which selects a word by itself: clearing on its
/// first tap would reset that gesture on the shared view. It watches only the
/// app's own views, so a tap on the edit menu, a popover or a sheet never
/// clears what the menu acts on. Like the link recovery it claims nothing: it
/// cancels and delays no touch and recognizes alongside every other gesture,
/// so the tap still does whatever it does.
@MainActor
enum AgentTranscriptSelectionClearing {
    static func install(in window: UIWindow) {
        #if DEBUG
        guard mode != .absent else { return }
        #endif
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is AgentTranscriptSelectionClearer }) else { return }
        let doubleTap = AgentTranscriptDoubleTapObserver()
        let clearer = AgentTranscriptSelectionClearer()
        clearer.require(toFail: doubleTap)
        window.addGestureRecognizer(doubleTap)
        window.addGestureRecognizer(clearer)
    }

    /// Clears the read-only transcript selection in `window` unless `point`,
    /// in window coordinates, is on its highlight. Returns whether it did.
    @discardableResult
    static func clear(in window: UIWindow, unlessAt point: CGPoint) -> Bool {
        guard AgentTranscriptSelectionRegistry.hasTranscripts, mode != .off,
              let text = UIResponder.agentSelectionFirstResponder() as? (UIView & UITextInput),
              text.window === window, AgentTranscriptSelectionRegistry.context(enclosing: text) != nil,
              AgentTranscriptEditMenuHook.selectedText(of: text) != nil,
              let range = text.selectedTextRange else { return false }
        let local = text.convert(point, from: window)
        // A tap on the highlight is the system's: it shows or hides the menu.
        if text.selectionRects(for: range).contains(where: { $0.rect.insetBy(dx: -6, dy: -6).contains(local) }) {
            return false
        }
        if mode != .resign { text.selectedTextRange = nil }
        if mode != .range { _ = text.resignFirstResponder() }
        return true
    }

    enum Mode: String { case off = "0", both = "1", range, resign, absent }

    #if DEBUG
    /// The selection probe: `TESSERA_TRANSCRIPT_SELECTION_CLEAR` = 0 (never
    /// clear), range, resign, absent (no observers installed at all) or 1
    /// (both, the default).
    static let mode = Mode(rawValue: ProcessInfo.processInfo.environment["TESSERA_TRANSCRIPT_SELECTION_CLEAR"] ?? "1") ?? .both
    #else
    static let mode = Mode.both
    #endif
}

/// Recognizes a double tap anywhere, only so the clearer can wait for it to fail.
final class AgentTranscriptDoubleTapObserver: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        numberOfTapsRequired = 2
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

final class AgentTranscriptSelectionClearer: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(clear))
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The app's own views only: the edit menu, popovers and sheets sit
        // beside the root view controller's view, not inside it.
        guard AgentTranscriptSelectionRegistry.hasTranscripts, let window = view as? UIWindow,
              let root = window.rootViewController?.view, let hit = touch.view else { return false }
        return hit.isDescendant(of: root)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func clear() {
        guard state == .ended, let window = view as? UIWindow else { return }
        AgentTranscriptSelectionClearing.clear(in: window, unlessAt: location(in: window))
    }
}

// MARK: - Hit shape

#if DEBUG
/// The selection probe turns the shape off to show the failure it prevents.
private let transcriptTextShapeOff = ProcessInfo.processInfo.environment["TESSERA_TRANSCRIPT_TEXT_SHAPE"] == "off"
#endif

extension View {
    /// On iPadOS 27 a selectable `Text` claims presses up to about 15 pt above
    /// its frame. A long press, double tap or double click low on a line with
    /// more selectable text just below went to that text, found no word under
    /// the point and selected nothing: most of every list item but the last,
    /// and the last line of most paragraphs (device report 2026-11-29). On the
    /// iPadOS 27.2 simulator all 4 such presses failed without this shape and
    /// selected the pressed word with it. The text's own frame as its
    /// interaction shape keeps each press on the text under it.
    @ViewBuilder
    func transcriptTextHitShape() -> some View {
        #if DEBUG
        if transcriptTextShapeOff { self } else { contentShape(.interaction, Rectangle()) }
        #else
        contentShape(.interaction, Rectangle())
        #endif
    }
}

/// Marks the enclosing transcript scroll view, the same one
/// `AgentTranscriptScrollProbe` observes, and installs the menu hook.
private struct AgentTranscriptSelectionMarker: UIViewRepresentable {
    var threadID: AgentThreadID
    var openLinkPath: (String) -> Void
    var thread: () -> AgentTranscriptSelectionThread?
    var perform: (AgentTranscriptSelectionItem, String) -> Void

    func makeUIView(context: Context) -> MarkerView { MarkerView() }

    func updateUIView(_ view: MarkerView, context: Context) {
        view.context.threadID = threadID
        view.context.openLinkPath = openLinkPath
        view.context.thread = thread
        view.context.perform = perform
        view.attach()
    }

    static func dismantleUIView(_ view: MarkerView, coordinator: ()) { view.detach() }

    final class MarkerView: UIView {
        let context = AgentTranscriptSelectionContext()
        private weak var scrollView: UIScrollView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        func attach() {
            guard let window else { detach(); return }
            AgentTranscriptEditMenuHook.installIfNeeded()
            AgentTranscriptSelectionClearing.install(in: window)
            var ancestor = superview
            var found: UIScrollView?
            while let view = ancestor {
                if let candidate = view as? UIScrollView { found = candidate; break }
                ancestor = view.superview
            }
            guard found !== scrollView else { return }
            detach()
            scrollView = found
            if let found { AgentTranscriptSelectionRegistry.register(context, for: found) }
        }

        func detach() {
            if let scrollView { AgentTranscriptSelectionRegistry.unregister(context, from: scrollView) }
            scrollView = nil
        }
    }
}

#if DEBUG
/// Host-free fixture stand-ins: a connected session with a known directory
/// and a mock Files bridge. Production never sets it.
struct AgentTranscriptSelectionFixture {
    var sessionConnected = true
    var directory: String?
    var bridge: (any FileBridging)?
}

private struct AgentTranscriptSelectionFixtureKey: EnvironmentKey {
    static let defaultValue: AgentTranscriptSelectionFixture? = nil
}

extension EnvironmentValues {
    var agentTranscriptSelectionFixture: AgentTranscriptSelectionFixture? {
        get { self[AgentTranscriptSelectionFixtureKey.self] }
        set { self[AgentTranscriptSelectionFixtureKey.self] = newValue }
    }
}
#endif

/// Placed behind the transcript's rows. Reads the app's sessions, Files
/// bridges and artifacts opener only when the menu opens or an item fires.
struct AgentTranscriptSelectionScope: View {
    let model: AgentCenterV2PresentationModel
    let threadID: AgentThreadID
    @Environment(SessionRegistry.self) private var sessions: SessionRegistry?
    @Environment(FileBridgeRegistry.self) private var fileBridges: FileBridgeRegistry?
    @Environment(\.openArtifact) private var openArtifact
    #if DEBUG
    @Environment(\.agentTranscriptSelectionFixture) private var fixture
    #endif

    var body: some View {
        let performer = makePerformer()
        AgentTranscriptSelectionMarker(threadID: threadID, openLinkPath: { destination in
            Task { @MainActor in await performer.openLinkPath(destination) }
        }, thread: performer.thread) { item, text in
            #if DEBUG
            NSLog("TESSERA_AGENT_SELECTION action=%@ selectionLength=%ld", item.rawValue, text.count)
            #endif
            Task { @MainActor in await performer.perform(item, selection: text) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func makePerformer() -> AgentTranscriptSelectionPerformer {
        let model = model
        let threadID = threadID
        let sessions = sessions
        let fileBridges = fileBridges
        let opener = openArtifact.map { action in { (request: ArtifactOpenRequest) in action(request) } }
        var performer = AgentTranscriptSelectionPerformer(
            thread: {
                AgentTranscriptSelectionPerformer.liveThread(
                    threadID, model: model, sessions: sessions, canOpenArtifacts: opener != nil)
            },
            openArtifact: opener,
            bridge: { sessionID in
                guard let fileBridges, let live = sessions?.session(for: sessionID) else { return nil }
                switch live.session {
                case .ssh(let session):
                    return fileBridges.bridge(for: session.host, requireBiometric: session.requireBiometric,
                                              isSecureEnclave: session.isSecureEnclave)
                case .mosh(let session):
                    return fileBridges.bridge(for: session.host, requireBiometric: session.requireBiometric,
                                              isSecureEnclave: session.isSecureEnclave)
                }
            },
            reveal: { sessionID, directory in
                sessions?.requestFilesReveal(sessionID: sessionID, directory: directory)
                model.onAction?(.openTerminal(threadID))
            },
            report: { model.reportUnavailable($0) }
        )
        #if DEBUG
        if let fixture {
            performer.thread = {
                guard var thread = AgentTranscriptSelectionPerformer.liveThread(
                    threadID, model: model, sessions: nil, canOpenArtifacts: opener != nil) else { return nil }
                thread.sessionConnected = fixture.sessionConnected && thread.boundSessionID != nil
                thread.directory = fixture.directory
                return thread
            }
            performer.bridge = { _ in fixture.bridge }
            performer.reveal = { sessionID, directory in
                NSLog("TESSERA_AGENT_SELECTION reveal session=%@ directory=%@", sessionID.uuidString, directory)
                model.reportUnavailable("fixture: reveal \(directory) in Files")
            }
        }
        #endif
        return performer
    }
}
