import Foundation
import Observation
import UIKit
import TesseraAgentCore
import TesseraArtifactsCore

struct DocumentReviewSnapshot: Sendable {
    var identity: ReviewDocumentIdentity
    var contents: Data
    var blocks: [ReviewRenderedBlock] = []
    var elements: [ReviewMarkedElement] = []
}

enum DocumentReviewError: LocalizedError {
    case unavailable, changed, limit, persistence, uncertainDelivery, notWritten, saveLimit, needsHost, loading, retryNotWritten
    /// The host copy was written, but the agent's terminal refused the
    /// one-line pointer before typing anything.
    case notSent(AgentActionError)
    var isNotWritten: Bool {
        switch self {
        case .notWritten, .notSent: return true
        default: return false
        }
    }
    /// A document that could not be read for comments. Never a raw core error.
    static func loadMessage(for error: Error) -> String {
        if let error = error as? DocumentReviewError { return error.localizedDescription }
        return String(localized: "This document couldn't be read for comments")
    }
    /// A reading/anchoring failure while commenting: a core parse error reads
    /// as the load message; anything else keeps its own description.
    static func display(_ error: Error) -> String {
        error is ChangesetError ? loadMessage(for: error) : error.localizedDescription
    }
    /// Never show a raw core error ("ChangesetError error 0") in the review UI.
    static func message(for error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        if error is ChangesetError { return String(localized: "The review could not be saved; try again") }
        return String(localized: "The review was not sent; try again")
    }
    var errorDescription: String? {
        switch self {
        case .notSent(.inputNotReady): return String(localized: "The review was saved but not sent: the agent's input wasn't ready; try again")
        case .notSent(.terminalDraft): return String(localized: "The review was saved but not sent: the agent's prompt already has unsent text; clear it and try again")
        case .notSent(.staleBinding): return String(localized: "The review was saved but not sent: the terminal changed; try again")
        case .notSent(.cancelled): return String(localized: "The review was saved but not sent: the send was cancelled; try again")
        case .notSent: return String(localized: "The review was saved but not sent: this terminal can't take verified input right now; try again")
        case .retryNotWritten: return String(localized: "The retry was not sent; the earlier delivery is still uncertain")
        case .saveLimit: return String(localized: "This review is too large to save; send or remove comments first")
        case .needsHost: return String(localized: "Saving needs the host connection")
        case .loading: return String(localized: "Loading saved comments…")
        case .notWritten: return String(localized: "The review was not sent; try again")
        case .unavailable: return String(localized: "Review is not available for this document")
        case .changed: return String(localized: "The document changed; open the review again")
        case .limit: return String(localized: "This document exceeds the review limit")
        case .persistence: return String(localized: "Could not save the device copy")
        case .uncertainDelivery: return String(localized: "Check the agent queue before sending this review again")
        }
    }
}

/// Why comments can't attach to a document that still displays normally.
/// The document shows in the plain viewer; the comment control shows only
/// this quiet line. Any other attach failure is a real error with Retry.
enum DocumentReviewUnavailable: Error, Equatable, Sendable {
    case fileTooLarge, tooLong
    var message: String {
        switch self {
        case .fileTooLarge: return String(localized: "Comments aren't available for files over 256 KB")
        case .tooLong: return String(localized: "This document is too long to comment on")
        }
    }
    /// `sourceBytes` is the size read for the document when known (a read
    /// stops one byte past the limit, so larger files report limit + 1).
    static func reason(for error: Error, sourceBytes: Int? = nil) -> Self? {
        if let sourceBytes, sourceBytes > DocumentReviewLimits.sourceBytes { return .fileTooLarge }
        if let reason = error as? Self { return reason }
        if let error = error as? DocumentReviewError, case .limit = error { return .tooLong }
        if isPageScriptCountLimit(error) { return .tooLong }
        return nil
    }
    /// The page script stops at 1,024 blocks or marked elements (or 256 KiB of
    /// text) with `Error('projection limit')` / `Error('element limit')`; WebKit
    /// delivers it as a JavaScript-exception WKError.
    static func isPageScriptCountLimit(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == "WKErrorDomain" else { return false }
        let message = (error.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? error.localizedDescription
        return message.contains("projection limit") || message.contains("element limit")
    }
}

/// The page script's refusals of a selection. None is a page failure: the
/// page still reads, and the next selection can take a comment.
enum DocumentReviewSelectionRefusal: Equatable {
    /// The selection collapsed before Comment, or lies outside the reviewed text.
    case nothingSelected
    case inFrame
    case tooLong
    /// The core refused the anchor for another reason (logged as "document-review
    /// comment refused"). A comment that can't start isn't an unreadable page.
    case refused
    init?(_ error: Error) {
        let error = error as NSError
        guard error.domain == "WKErrorDomain" else { return nil }
        let message = (error.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? ""
        if message.contains("selection in frame") { self = .inFrame }
        else if message.contains("selection limit") { self = .tooLong }
        else if message.contains("no selection") || message.contains("selection outside document") { self = .nothingSelected }
        else { return nil }
    }
    var hint: String? {
        switch self {
        case .nothingSelected: nil
        case .inFrame: String(localized: "Can't comment on text inside an embedded frame.")
        case .tooLong: String(localized: "This selection can't take a comment; try selecting less")
        case .refused: String(localized: "This selection can't take a comment; try selecting again")
        }
    }
}

/// Send and Copy validate their own recipient metadata against the save limit.
struct DocumentReviewSendPreview: Sendable {
    let text: String?
    let canCopy: Bool

    static func prepare(_ document: DocumentReviewDocument, drafts: DocumentReviewDeviceDrafts,
                        saved: DocumentReviewSavedReview?, status: DocumentReviewSavedStatus) -> Self {
        let copy = try? DocumentReviewCodec.prepareSave(drafts: drafts, saved: saved, status: status,
            savedAt: document.savedAt, recipient: nil, summary: document.summary)
        return Self(text: try? DocumentReviewCodec.readablePreview(document), canCopy: copy != nil)
    }
}

/// App-owned delivery journal. Draft bytes remain the exact core drafts format;
/// the small companion journal is committed before any Agent Center admission.
struct DocumentReviewPendingDelivery: Codable, Equatable, Sendable {
    var version = 1
    var deliveryID: UUID
    var recipient: String
    var recipientID: String
    var pointer: String
    var savedAt: String
    var commentIDs: [String]
    var outgoingID: UUID? = nil
    var accepted: Bool? = nil
}

actor DocumentReviewFile {
    let url: URL
    private var refused = false
    private var revision: UInt64 = 0
    init(url: URL) { self.url = url }
    private var deliveryURL: URL { url.appendingPathExtension("delivery") }
    func load(host: String, identity: ReviewDocumentIdentity) throws -> DocumentReviewDeviceDrafts? {
        do {
            let bytes = try boundedRead(url, maximum: DocumentReviewLimits.draftBytes)
            // Only this branch's recognized, unshipped format is discarded.
            if let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               object["kind"] as? String == "tessera.document-review-state", object["version"] as? Int == 1 {
                try FileManager.default.removeItem(at: url)
                let directory = url.appendingPathExtension("snapshots")
                for entry in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                where entry.pathExtension == "snapshot" { try FileManager.default.removeItem(at: entry) }
                return nil
            }
            let drafts = try DocumentReviewCodec.decodeDrafts(bytes, host: host, document: identity)
            refused = false; return drafts
        } catch {
            let e = error as NSError
            if e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code) { return nil }
            refused = true; throw error
        }
    }
    private func boundedRead(_ target: URL, maximum: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: target); defer { try? file.close() }
        let bytes = try file.read(upToCount: maximum + 1) ?? Data()
        guard bytes.count <= maximum else { throw DocumentReviewError.persistence }; return bytes
    }
    func loadDelivery() throws -> DocumentReviewPendingDelivery? {
        guard FileManager.default.fileExists(atPath: deliveryURL.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(DocumentReviewPendingDelivery.self, from: boundedRead(deliveryURL, maximum: 196_608))
            let time = ISO8601DateFormatter(); time.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard value.savedAt.utf8.count <= 64,
                  time.date(from: value.savedAt) != nil || ISO8601DateFormatter().date(from: value.savedAt) != nil else { throw DocumentReviewError.persistence }
            guard value.version == 1, value.pointer.utf8.count <= 32_768, value.pointer.hasPrefix("Review comments: "), !value.pointer.contains("\n"), !value.pointer.contains("\r"), !value.pointer.utf8.contains(0),
              !value.recipient.isEmpty, value.recipient.utf8.count <= 256,
              !value.recipientID.isEmpty, value.recipientID.utf8.count <= 1024, value.commentIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              value.commentIDs.count <= DocumentReviewLimits.comments,
              Set(value.commentIDs).count == value.commentIDs.count else { refused = true; throw DocumentReviewError.persistence }
            return value
        } catch { refused = true; throw error }
    }
    private func write(_ bytes: Data, to target: URL) throws {
        guard !refused else { throw DocumentReviewError.persistence }
        try ArtifactsStateFile.prepareDirectory(url.deletingLastPathComponent())
        try bytes.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try ArtifactsStateFile.protect(target)
    }
    func saveDelivery(_ value: DocumentReviewPendingDelivery?) throws {
        if let value { try write(JSONEncoder().encode(value), to: deliveryURL) }
        else if FileManager.default.fileExists(atPath: deliveryURL.path) { try FileManager.default.removeItem(at: deliveryURL) }
    }
    func save(_ drafts: DocumentReviewDeviceDrafts, revision: UInt64) throws {
        guard !refused else { throw DocumentReviewError.persistence }
        guard revision >= self.revision else { return }
        try write(drafts.json(), to: url); self.revision = revision
    }
}

/// All page observations, including direct JavaScript return values, go through
/// this one-shot gate before the pure, strict core decoder. IDs authorize no action.
struct DocumentReviewPageGate {
    enum Action: Equatable { case selection, element }
    struct Request: Equatable { var id: String; var generation: UUID; var action: Action }
    private(set) var generation = UUID()
    private(set) var pending: Request?
    private(set) var latest: Request?
    mutating func invalidate() { generation = UUID(); pending = nil; latest = nil }
    mutating func begin(_ action: Action, enabled: Bool, marking: Bool, gesture: Bool) -> Request? {
        guard enabled, gesture, action != .element || marking else { return nil }
        let request = Request(id: UUID().uuidString, generation: generation, action: action)
        pending = request; latest = request
        return request
    }
    mutating func authorize(request: Request, mainFrame: Bool, ownOrigin: Bool, enabled: Bool, marking: Bool) throws {
        guard pending == request, request.generation == generation, mainFrame, ownOrigin, enabled,
              request.action != .element || marking else { throw DocumentReviewError.changed }
        pending = nil
    }
    mutating func consume(_ bytes: Data, request: Request, mainFrame: Bool, ownOrigin: Bool,
                          enabled: Bool, marking: Bool) throws -> ReviewPageMessage {
        try authorize(request: request, mainFrame: mainFrame, ownOrigin: ownOrigin, enabled: enabled, marking: marking)
        return try Self.decode(bytes, request: request)
    }
    func isCurrent(_ request: Request) -> Bool { latest == request && generation == request.generation }
    static func decode(_ bytes: Data, request: Request) throws -> ReviewPageMessage {
        let message = try DocumentReviewPageContract.decode(bytes, expectedRequestID: request.id)
        guard message.type == (request.action == .selection ? "selection" : "element") || (request.action == .element && message.type == "noTarget") else { throw DocumentReviewError.changed }
        return message
    }

}

@MainActor @Observable
final class DocumentReviewModel {
    let hostID: String
    let resource: ReviewDocumentIdentity
    let key: String
    private(set) var snapshot: DocumentReviewSnapshot?
    var composerSelectionRect: CGRect?
    var rendererCurrent: Bool
    /// An HTML page still loading or being read. Not a problem yet: the page's
    /// progress bar shows it, and a failure clears this.
    var rendererReading: Bool
    private(set) var state: DocumentReviewDeviceDrafts {
        didSet {
            if oldValue.composer?.id != state.composer?.id { composerTextTooLong = false }
            let displayChanged = oldValue.comments != state.comments || oldValue.document != state.document
            if displayChanged || oldValue.composer?.id != state.composer?.id || oldValue.composer?.anchor != state.composer?.anchor {
                anchorRevision &+= 1
            }
            if displayChanged { rebuildDisplay() }
        }
    }
    private(set) var restored = false
    private(set) var sending = false {
        didSet {
            if !sending {
                sendWaiters.forEach { $0.resume() }
                sendWaiters.removeAll()
            }
        }
    }
    private(set) var baseline: Data?
    private(set) var saved: DocumentReviewSavedReview?
    private(set) var savedStatus: DocumentReviewSavedStatus = .notLoaded { didSet { if oldValue != savedStatus { rebuildDisplay() } } }
    private(set) var loadFailure: String?
    private(set) var loadingSaved = false
    private(set) var connected = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledSavedLoad = false
    @ObservationIgnored private var loadEpoch = UUID()
    @ObservationIgnored private var loadTaskID = UUID()
    @ObservationIgnored private var reloadID = UUID()
    @ObservationIgnored private var comparisonRequest = UUID()
    private(set) var displaySaved: DocumentReviewSavedReview? { didSet { if oldValue != displaySaved { rebuildDisplay() } } }
    private var summaryEdit: String?
    var showComparison = false
    var changedSinceReview: Bool { saved.map { $0.review.document.revision != snapshot?.identity.revision } ?? false }
    private(set) var generation = UUID()
    // Session-only interaction state. Draft persistence deliberately excludes this toggle.
    var reviewAvailable = false { didSet { synchronizeCommentMode() } }
    var commentMode = false { didSet { synchronizeCommentMode() } }
    private func synchronizeCommentMode() {
        let active = reviewAvailable && commentMode
        if enabled != active || !reviewAvailable { enabled = active }
        if !active, selectionHint != nil { hintSelection(nil) }
        marking = active && marksByDefault
        if active { railVisible = true }
        if reviewAvailable { scheduleLoad() }
        updatePage?()
    }
    /// Set when the document is shown without review for a size reason.
    var unavailable: DocumentReviewUnavailable? {
        didSet {
            guard oldValue != unavailable else { return }
            if unavailable != nil { marking = false; showList = false; failure = nil }
            updatePage?()
        }
    }
    /// Whether the review (rail, bar, Send) shows. Past a size limit only the quiet line
    /// does, unless there is something to send: drafts are keyed by path, so they outlive
    /// a file growing past the limit, and a delivery may still wait to be confirmed.
    var showsReview: Bool { unavailable == nil || draftCount > 0 || pendingDelivery != nil }
    /// Whether Send or Copy Review is offered. A review carries the document it reviewed;
    /// past a size limit with no copy read in this session there is none, so the drafts
    /// wait until the file fits (peer r8: the button showed, disabled, with no reason).
    // An HTML page that grew past the limit while open keeps its older snapshot but is no
    // longer the rendered page: no Send then either, rather than a disabled one.
    static var staleSaveFailure: String { String(localized: "Another review was saved; comments reloaded, try again") }
    var offersSend: Bool { unavailable == nil || (snapshot != nil && rendererCurrent) }
    /// Send (and the conflict's Send Again, which opens the same sheet) waits for a
    /// readable page, the saved comments and any earlier delivery.
    var sendBlocked: Bool {
        snapshot == nil || !rendererCurrent || sending || loadingSaved || persistenceFailure != nil
            || savedStatus == .notLoaded || pendingDelivery != nil
    }
    enum ChromeProblem: Equatable { case pendingDelivery, conflict, unreadable, changed, loading }
    var chromeProblem: ChromeProblem? {
        if pendingDelivery != nil { return .pendingDelivery }
        // A size limit is not a problem to fix: the quiet line explains it.
        if unavailable != nil { return nil }
        // A save conflict reloaded the comments and the page is readable: not "Can't Read
        // This Page" (peer r9), but the way back to Send, with the reason in the list.
        if failure == Self.staleSaveFailure && persistenceFailure == nil && loadFailure == nil && (rendererCurrent || !commentMode) { return .conflict }
        if failure != nil || persistenceFailure != nil || loadFailure != nil { return .unreadable }
        if !rendererCurrent && commentMode { return rendererReading ? nil : .unreadable }
        if changedSinceReview { return .changed }
        if loadingSaved || savedStatus == .notLoaded { return .loading }
        return nil
    }
    var hasProblem: Bool { chromeProblem != nil }
    var commentModeValue: String {
        let mode = commentMode ? String(localized: "On") : String(localized: "Off")
        let count = String(localized: "\(draftCount) unsent comments")
        return [mode, count, unavailable?.message, hasProblem ? String(localized: "Review needs attention") : nil].compactMap { $0 }.joined(separator: ", ")
    }
    var enabled = false {
        didSet {
            if enabled { scheduleLoad() }
            else {
                marking = false; pageGate.invalidate()
                if !reviewAvailable { showSend = false; showList = false; showComparison = false }
                if !reviewAvailable {
                    loadEpoch = UUID(); loadTaskID = UUID(); loadTask?.cancel(); loadTask = nil; loadingSaved = false; scheduledSavedLoad = false
                }
            }
        }
    }
    var marking = false { didSet { if oldValue != marking { pageGate.invalidate() } } }
    var railVisible = true
    var sourceMode = false { didSet { marking = enabled && marksByDefault; updatePage?() } }
    /// Rendered Markdown marks elements in its own text view, beside native
    /// selection. A page marks through a shield that takes every touch, so it
    /// starts in text selection and marks one element only when asked.
    private var marksByDefault: Bool { resource.kind == .markdown && !sourceMode }
    var marksOnRequest: Bool { enabled && resource.kind == .html && !sourceMode }
    var showList = false
    var showSend = false
    var selectedAgent: String?
    var focusedComment: String?
    var pageOrder: [String: Double] = [:] { didSet { if oldValue != pageOrder { rebuildOrdering() } } }
    var notice: String?
    /// Why a selection couldn't take a comment, for a few seconds. Not a
    /// problem with the page, so it never asks for Retry.
    private(set) var selectionHint: String?
    @ObservationIgnored private var selectionHintClear: Task<Void, Never>?
    func hintSelection(_ hint: String?) {
        selectionHintClear?.cancel(); selectionHintClear = nil
        if selectionHint != hint { selectionHint = hint }
        guard let hint else { return }
        UIAccessibility.post(notification: .announcement, argument: hint)
        selectionHintClear = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.selectionHint = nil
        }
    }
    /// A comment the document can't take: one Diagnostics line naming the check, and a
    /// hint. Never a failed page (peer r7 R-13).
    func refuseComment(step: String, _ detail: String, error: Error) {
        DiagnosticLogStore.appendApp("document-review comment refused step=\(step) \(detail) errorType=\(type(of: error)) case=\(DiagnosticLogStore.caseName(of: error))")
        hintSelection(DocumentReviewSelectionRefusal.refused.hint)
    }
    var menuBackstop = false
    @ObservationIgnored private var menuOpen = false
    @ObservationIgnored private var backstopRelease: Task<Void, Never>?
    func menuPresence(_ present: Bool) {
        menuOpen = present
        if present { armMenuBackstop() } else { releaseMenuBackstop() }
    }
    func armMenuBackstop() {
        backstopRelease?.cancel(); backstopRelease = nil
        if !menuBackstop { menuBackstop = true }
    }
    func releaseMenuBackstop() {
        backstopRelease?.cancel()
        backstopRelease = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard let self, !menuOpen else { return }; menuBackstop = false
        }
    }
    var failure: String?
    var persistenceFailure: String?
    var pageGate = DocumentReviewPageGate()
    @ObservationIgnored var scrollToAnchor: ((ReviewAnchor) -> Void)?
    @ObservationIgnored var updatePage: (() -> Void)?
    @ObservationIgnored private let file: DocumentReviewFile?
    @ObservationIgnored private let execute: DocumentReviewExecute
    @ObservationIgnored private var saveRevision: UInt64 = 0
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var anchorRevision: UInt64 = 0
    @ObservationIgnored private var restoreAfter: Task<Void, Never>?
    @ObservationIgnored private var retirement: Task<Void, Never>?
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var pendingDelivery: DocumentReviewPendingDelivery?
    private(set) var retryingDelivery = false
    init(hostID: String, identity: ReviewDocumentIdentity, persistenceURL: URL? = nil,
         restoreAfter: Task<Void, Never>? = nil, execute: @escaping DocumentReviewExecute) throws {
        self.hostID = hostID; resource = identity; rendererCurrent = identity.kind != .html
        rendererReading = identity.kind == .html
        key = try DocumentReviewCodec.storageKey(host: hostID, document: identity)
        state = .init(host: hostID, document: identity)
        file = persistenceURL.map(DocumentReviewFile.init)
        self.execute = execute
        self.restoreAfter = restoreAfter
    }
    private nonisolated static func anchorSaved(_ value: DocumentReviewSavedReview?, to snapshot: DocumentReviewSnapshot?) throws -> DocumentReviewSavedReview? {
        guard var value, let snapshot else { return value }
        value.review.comments = try DocumentReviewAnchoring.reanchorComments(value.review.comments, document: snapshot.identity,
            contents: snapshot.contents, blocks: snapshot.blocks, elements: snapshot.elements)
        return value
    }
    private(set) var comments: [ReviewComment] = []
    /// This review's drafts in page order: numbered, pinned and sent.
    private(set) var orderedComments: [ReviewComment] = []
    /// Comments from earlier saves: listed apart, never numbered, pinned or sent again.
    private(set) var earlierComments: [ReviewComment] = []
    private var commentNumbers: [String: Int] = [:]
    private(set) var displayRevision = 0
    private func rebuildDisplay() {
        // The composer is not part of the displayed collection. Typing must not
        // revalidate/encode every existing comment or rebuild its numbering.
        var drafts = state; drafts.composer = nil
        comments = (try? DocumentReviewCodec.merge(drafts, saved: displaySaved, status: savedStatus).comments) ?? state.comments
        displayRevision += 1
        rebuildOrdering()
    }
    var showsConnectionHint: Bool { !connected || savedStatus == .notLoaded }
    var draftCount: Int { state.comments.count }
    var composer: ReviewComment? { state.composer }
    private(set) var composerTextTooLong = false
    var composerText: String {
        get { state.composer?.text ?? "" }
        set {
            guard !retired, state.composer != nil, !sending else { return }
            composerTextTooLong = newValue.utf8.count > DocumentReviewLimits.quoteBytes
            guard !composerTextTooLong, newValue != state.composer?.text else { return }
            state.composer?.text = newValue; edited()
        }
    }
    var summary: String {
        // Each review has its own note; an earlier review's stays with it on the host.
        get { summaryEdit ?? "" }
        set { guard !sending else { return }; summaryEdit = newValue }
    }
    /// Send and Copy need a new comment or a note: earlier comments are never sent again.
    var nothingToSend: Bool { state.comments.isEmpty && summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func rebuildOrdering() {
        let sorted = comments.enumerated().sorted { lhs, rhs in
            let l = lhs.element, r = rhs.element
            if (l.placement == "noLongerOnPage") != (r.placement == "noLongerOnPage") { return l.placement != "noLongerOnPage" }
            if resource.kind == .html {
                let lp = pageOrder[l.id] ?? Double(l.anchor.document?.position ?? 0), rp = pageOrder[r.id] ?? Double(r.anchor.document?.position ?? 0)
                return lp == rp ? lhs.offset < rhs.offset : lp < rp
            }
            if l.anchor.startLine != r.anchor.startLine { return l.anchor.startLine < r.anchor.startLine }
            if l.anchor.document?.kind == r.anchor.document?.kind {
                let lp = l.anchor.document?.position ?? 0, rp = r.anchor.document?.position ?? 0
                if lp != rp { return lp < rp }
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        // Merged drafts carry no save time; saved comments are earlier reviews'.
        orderedComments = sorted.filter { $0.firstSavedAt == nil }
        earlierComments = sorted.filter { $0.firstSavedAt != nil }
        commentNumbers = Dictionary(uniqueKeysWithValues: orderedComments.enumerated().map { ($0.element.id, $0.offset + 1) })
    }
    func number(_ comment: ReviewComment) -> Int { commentNumbers[comment.id] ?? 1 }
    func restore() async {
        if restored { return }
        if let restoreTask { await restoreTask.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            await restoreAfter?.value; restoreAfter = nil
            do {
                if let saved = try await file?.load(host: hostID, identity: resource) {
                    state = saved
                }
                pendingDelivery = try await file?.loadDelivery()
            } catch { persistenceFailure = DocumentReviewError.persistence.localizedDescription }
            restored = true
        }
        restoreTask = task
        await task.value
        restoreTask = nil
    }
    /// Reconcile off-main and publish only while the source and edits still match.
    func reload(_ fresh: DocumentReviewSnapshot, current: () -> Bool = { true }) async throws {
        let token = UUID(); reloadID = token
        await restore()
        while true {
            try Task.checkCancellation()
            guard !retired, reloadID == token, current() else { throw CancellationError() }
            let previous = state, saved = saved, status = savedStatus, revision = anchorRevision
            let unchanged = snapshot?.identity == fresh.identity && snapshot?.blocks == fresh.blocks && snapshot?.elements == fresh.elements
            guard unchanged || !sending else { throw DocumentReviewError.changed }
            let result = await Task.detached(priority: .userInitiated) {
                try DocumentReviewCodec.verifyContents(fresh.contents, document: fresh.identity)
                if unchanged { return (previous, saved) }
                var reconciled = previous
                reconciled.document = fresh.identity
                reconciled.comments = try DocumentReviewAnchoring.reanchorComments(previous.comments, document: fresh.identity,
                    contents: fresh.contents, blocks: fresh.blocks, elements: fresh.elements)
                if var composer = previous.composer {
                    let result = try DocumentReviewAnchoring.reanchor(composer.anchor, document: fresh.identity,
                        contents: fresh.contents, blocks: fresh.blocks, elements: fresh.elements)
                    composer.anchor = result.anchor; composer.placement = result.state == "missing" ? "noLongerOnPage" : "onPage"
                    reconciled.composer = composer
                }
                _ = try reconciled.json()
                let projected = try Self.anchorSaved(saved, to: fresh)
                _ = try DocumentReviewCodec.merge(reconciled, saved: projected, status: status)
                return (reconciled, projected)
            }.result
            try Task.checkCancellation()
            guard !retired, reloadID == token, current() else { throw CancellationError() }
            guard unchanged || !sending else { throw DocumentReviewError.changed }
            if !unchanged, revision != anchorRevision || saved != self.saved || status != savedStatus { continue }
            let (prepared, projected) = try result.get()
            if unchanged { unavailable = nil; return }
            var reconciled = prepared
            if let text = state.composer?.text { reconciled.composer?.text = text }
            generation = UUID(); pageGate.invalidate()
            snapshot = fresh; state = reconciled; displaySaved = projected
            failure = nil; unavailable = nil; edited(); updatePage?()
            return
        }
    }
    /// The page bridge supplies its navigation/activity fence; request identity
    /// is checked before parsing so a duplicate cannot turn into a review error.
    func receivePageObservation(_ body: Any?, selectionRect: CGRect? = nil, request: DocumentReviewPageGate.Request,
                                mainFrame: Bool, ownOrigin: Bool, current: () -> Bool) async {
        guard current(), pageGate.pending == request else { return }
        do {
            try pageGate.authorize(request: request, mainFrame: mainFrame, ownOrigin: ownOrigin,
                enabled: enabled, marking: marking)
            guard let snapshot else { throw DocumentReviewError.unavailable }
            let observationGeneration = generation
            // JSONSerialization raises (not throws) for non-container values.
            guard let body, JSONSerialization.isValidJSONObject(body) else { throw DocumentReviewError.changed }
            let anchor = try await Task.detached { () throws -> ReviewAnchor? in
                let observed = try DocumentReviewPageGate.decode(JSONSerialization.data(withJSONObject: body), request: request)
                if observed.type == "noTarget" { return nil }
                return try DocumentReviewPageContract.anchor(observed, document: snapshot.identity, contents: snapshot.contents)
            }.value
            guard current(), observationGeneration == generation, pageGate.isCurrent(request),
                  self.snapshot?.identity == snapshot.identity, request.action != .element || marking else { return }
            if let anchor {
                composerSelectionRect = selectionRect
                begin(anchor)
                // One element per request: hand the page back to text selection.
                if request.action == .element, marksOnRequest { marking = false }
            }
        } catch {
            guard current(), pageGate.isCurrent(request) else { return }
            // The page script refuses empty and over-long quotes itself. A rejection
            // left here hints (too long, or refused and logged); whitespace does nothing.
            if error is ChangesetError {
                let quote = (body as? [String: Any])?["quote"] as? String
                if request.action != .element && (quote?.utf8.count ?? 0) > DocumentReviewLimits.quoteBytes {
                    hintSelection(DocumentReviewSelectionRefusal.tooLong.hint)
                } else if request.action != .element, quote.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) == true {
                    hintSelection(nil)
                } else {
                    refuseComment(step: "page", "action=\(request.action) quoteBytes=\(quote?.utf8.count ?? -1)", error: error)
                }
                return
            }
            failure = error.localizedDescription
        }
    }

    /// The store lets the user's own review actions (comment mode, commenting,
    /// Retry, Send) open a Mosh session's auxiliary route, with a prompt if its
    /// key needs one. Loads without a user action stay quiet.
    @ObservationIgnored var onUserAction: (() -> Void)?
    func userAction() { onUserAction?() }
    /// Bumped when a person puts the comment somewhere (Comment on a
    /// selection, another line); a re-anchor after a re-layout doesn't count.
    private(set) var composerMoves = 0
    func begin(_ anchor: ReviewAnchor) {
        onUserAction?()
        guard !retired, enabled, rendererCurrent, restored, !sending, snapshot != nil else { return }
        var step = "anchor"
        do {
            try DocumentReviewCodec.validateAnchor(anchor)
            var next = state
            if var composer = state.composer, !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composer.anchor = anchor; composer.placement = "onPage"; next.composer = composer
            } else { next.composer = .init(id: UUID().uuidString, anchor: anchor, text: "") }
            step = "json"; _ = try next.json()
            step = "merge"; _ = try DocumentReviewCodec.merge(next, saved: displaySaved, status: savedStatus)
            state = next; railVisible = true; composerMoves &+= 1; edited(); scrollToAnchor?(anchor)
            if selectionHint != nil { hintSelection(nil) }
        } catch {
            // Peer r7 R-13 refused a comment with no Diagnostics; say which check refused it.
            DiagnosticLogStore.appendApp("document-review comment refused step=\(step) anchor=\(anchor.document?.kind ?? "none") lines=\(anchor.startLine)-\(anchor.endLine) composer=\(state.composer == nil ? "none" : "open") drafts=\(state.comments.count) saved=\(savedStatus) savedLoaded=\(displaySaved != nil) errorType=\(type(of: error)) case=\(DiagnosticLogStore.caseName(of: error))")
            // step=json: the drafts no longer fit the device's store, and selecting again can't help.
            if error is ChangesetError { hintSelection(step == "json" ? DocumentReviewError.saveLimit.localizedDescription : DocumentReviewSelectionRefusal.refused.hint) }
            else { failure = error.localizedDescription }
        }
    }
    func selectLines(_ range: ReviewSourceRange, extend: Bool = false) async {
        guard enabled, rendererCurrent, let snapshot, !sending else { return }
        let token = generation
        var range = range
        if extend, let current = composer, current.anchor.document?.kind == "lines" {
            range.startLine = min(range.startLine, current.anchor.startLine); range.endLine = max(range.endLine, current.anchor.endLine)
        }
        // A file has as many lines as it has newline-terminated runs, plus an unterminated
        // tail. A tap below the last line used to ask for one past it (line 20 of a
        // 19-line file), which the core refused, and the page read "Can't Read This
        // Page" (peer r7 R-13).
        do {
            let anchor = try await Task.detached { [range] () throws -> ReviewAnchor? in
                let lines = DocumentReviewModel.lineCount(snapshot.contents)
                guard lines > 0 else { return nil }
                var clamped = range
                clamped.startLine = min(max(1, range.startLine), lines); clamped.endLine = min(max(clamped.startLine, range.endLine), lines)
                return try DocumentReviewAnchoring.lines(document: snapshot.identity, contents: snapshot.contents, range: clamped)
            }.value
            guard token == generation, let anchor else { return }; begin(anchor)
        } catch is ChangesetError where Self.lineBytes(snapshot.contents, range) > DocumentReviewLimits.quoteBytes {
            // Over the quote limit: a hint, never a failed page (as for a text selection).
            guard token == generation else { return }
            hintSelection(DocumentReviewSelectionRefusal.tooLong.hint)
        } catch {
            DiagnosticLogStore.appendApp("document-review comment refused step=lines lines=\(range.startLine)-\(range.endLine) extend=\(extend) bytes=\(snapshot.contents.count) errorType=\(type(of: error)) case=\(DiagnosticLogStore.caseName(of: error))")
            guard token == generation else { return }
            if error is ChangesetError { hintSelection(DocumentReviewSelectionRefusal.refused.hint) } else { failure = error.localizedDescription }
        }
    }
    nonisolated static func lineCount(_ contents: Data) -> Int {
        let newlines = contents.withUnsafeBytes { raw -> Int in
            guard var p = raw.baseAddress else { return 0 }
            let end = p + raw.count; var count = 0
            while p < end, let hit = memchr(p, 10, end - p) { count += 1; p = UnsafeRawPointer(hit) + 1 }
            return count
        }
        return newlines + (contents.last.map { $0 == 10 ? 0 : 1 } ?? 0)
    }
    /// The bytes of lines `range`, newlines included: what a line comment would quote.
    nonisolated static func lineBytes(_ contents: Data, _ range: ReviewSourceRange) -> Int {
        var line = 1, count = 0
        for byte in contents {
            if line > range.endLine { break }
            if line >= range.startLine { count += 1 }
            if byte == 10 { line += 1 }
        }
        return count
    }
    func select(_ selection: ReviewTextSelection) async {
        guard enabled, rendererCurrent, let snapshot, !sending else { return }
        let token = generation
        do {
            let anchor = try await Task.detached {
                try DocumentReviewAnchoring.selection(document: snapshot.identity, blocks: snapshot.blocks,
                    selection: selection, contents: snapshot.contents)
            }.value
            guard token == generation else { return }; begin(anchor)
        } catch let error as ChangesetError {
            // Empty, over the quote limit, or refused: a hint, never a failed page.
            guard token == generation else { return }
            let bytes = Self.selectedBytes(selection, in: snapshot.blocks)
            if bytes > DocumentReviewLimits.quoteBytes { hintSelection(DocumentReviewSelectionRefusal.tooLong.hint) }
            // Only whitespace does nothing, as before.
            else if Self.selectionIsBlank(selection, in: snapshot.blocks) { hintSelection(nil) }
            else { refuseComment(step: "selection", "blocks=\(selection.start.blockID)-\(selection.end.blockID) bytes=\(bytes)", error: error) }
        } catch { failure = error.localizedDescription }
    }
    private nonisolated static func selectionIsBlank(_ selection: ReviewTextSelection, in blocks: [ReviewRenderedBlock]) -> Bool {
        guard let a = blocks.firstIndex(where: { $0.id == selection.start.blockID }),
              let b = blocks.firstIndex(where: { $0.id == selection.end.blockID }), a <= b else { return false }
        return (a...b).allSatisfy { i in
            let bytes = Array(blocks[i].text.bytes), count = bytes.count
            let lower = i == a ? min(max(0, selection.start.offset), count) : 0
            let upper = i == b ? min(max(lower, selection.end.offset), count) : count
            return String(decoding: bytes[lower..<upper], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    /// The selection's raw size, at least its normalized quote's.
    private nonisolated static func selectedBytes(_ selection: ReviewTextSelection, in blocks: [ReviewRenderedBlock]) -> Int {
        guard let a = blocks.firstIndex(where: { $0.id == selection.start.blockID }),
              let b = blocks.firstIndex(where: { $0.id == selection.end.blockID }), a <= b else { return 0 }
        return (a...b).reduce(0) { total, i in
            let count = blocks[i].text.bytes.count
            let lower = i == a ? min(max(0, selection.start.offset), count) : 0
            let upper = i == b ? min(max(0, selection.end.offset), count) : count
            return total + max(0, upper - lower)
        }
    }
    func cancelComposer() { guard !retired, !sending else { return }; state.composer = nil; edited() }
    func addComment() {
        onUserAction?()
        guard !retired, enabled, !sending, !composerTextTooLong, let composer, composer.placement != "noLongerOnPage",
              !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var next = state; next.comments.append(composer); next.composer = nil
        do {
            _ = try next.json()
            _ = try DocumentReviewCodec.merge(next, saved: displaySaved, status: savedStatus)
            // Unknown host history cannot be size-checked offline; bound the
            // known local review now and recheck the cumulative review after load.
            do {
                _ = try DocumentReviewCodec.prepareSave(drafts: next, saved: displaySaved,
                    status: savedStatus == .notLoaded ? .none : savedStatus,
                    savedAt: provisionalSaveTime())
            } catch { throw DocumentReviewError.saveLimit }
            state = next; failure = nil; edited(); updatePage?()
        }
        catch { failure = error.localizedDescription }
    }
    func remove(_ id: String) {
        onUserAction?()
        guard !retired, (reviewAvailable || enabled), !sending else { return }
        state.comments.removeAll { $0.id == id }; edited(); updatePage?()
    }
    func focus(_ comment: ReviewComment, compact: Bool) {
        focusedComment = comment.id
        if comment.placement != "noLongerOnPage" { scrollToAnchor?(comment.anchor) }
        if compact { showList = true }
    }
    /// Existing raw-exec route only. No model operation creates a connection.
    func connectionChanged(_ available: Bool) {
        guard connected != available else { return }
        connected = available; loadEpoch = UUID(); loadTaskID = UUID(); loadTask?.cancel(); loadTask = nil
        loadingSaved = false; scheduledSavedLoad = false
        if available { scheduleLoad() }
    }
    func waitForSavedLoad() async { await loadTask?.value }
    func scheduleLoad() {
        #if DEBUG
        if harnessSetup != nil { return }
        #endif
        guard !retired, (reviewAvailable || enabled), connected, loadTask == nil, !scheduledSavedLoad else { return }
        scheduledSavedLoad = true
        let taskID = UUID(); loadTaskID = taskID
        loadTask = Task { [weak self] in
            guard let self else { return }
            await loadSaved()
            if loadTaskID == taskID { loadTask = nil }
        }
    }
    func loadSaved(afterStale: Bool = false) async {
        guard !retired, (reviewAvailable || enabled), connected, !sending || afterStale else { return }
        await restore()
        guard !retired, (reviewAvailable || enabled), connected, !Task.isCancelled, !sending || afterStale else { return }
        let epoch = UUID(); loadEpoch = epoch
        loadingSaved = true
        defer { if epoch == loadEpoch { loadingSaved = false } }
        // Which step failed, for Settings > Diagnostics: no paths or text.
        var step = "plan"
        do {
            let plan = try DocumentReviewDelivery.load(document: resource)
            step = "execute"
            let output = try await execute(plan.shell, Data(), plan.maximumOutputBytes)
            step = "decode exit=\(output.exitCode)"
            let resource = resource
            let result = try await Task.detached(priority: .userInitiated) {
                try DocumentReviewDelivery.decodeLoad(stdout: output.stdout, exitCode: output.exitCode, document: resource)
            }.value
            let status: DocumentReviewSavedStatus = result.saved == nil ? .none : .loaded
            while epoch == loadEpoch, connected, !Task.isCancelled {
                // A new snapshot needs new placements. Local edits are merged only
                // after the placements return, using the current drafts.
                let snapshot = snapshot, generation = generation
                step = "anchor saved=\(result.saved?.review.comments.count ?? 0) page=\(snapshot == nil ? "none" : "read")"
                let projection = await Task.detached(priority: .userInitiated) {
                    try Self.anchorSaved(result.saved, to: snapshot)
                }.result
                guard epoch == loadEpoch, connected, !Task.isCancelled else { return }
                guard generation == self.generation else { continue }
                let projected = try projection.get()
                step = "merge"
                _ = try DocumentReviewCodec.merge(state, saved: projected, status: status)
                let comparisonChanged = saved != result.saved
                saved = result.saved; displaySaved = projected; savedStatus = status
                if comparisonChanged { baseline = nil; comparisonRequest = UUID(); showComparison = false }
                loadFailure = nil; updatePage?()
                return
            }
        } catch {
            guard epoch == loadEpoch, !Task.isCancelled else { return }
            // `error=` is a redacted field (its values can carry text); the type
            // and case name carry none (peer H-05 got `error=<redacted>`).
            DiagnosticLogStore.appendApp("document-review load failed step=\(step) kind=\(resource.kind.rawValue) errorType=\(type(of: error)) case=\(DiagnosticLogStore.caseName(of: error))")
            loadFailure = String(localized: "Could not load saved comments; previous comments kept")
        }
    }
    func openComparison() async {
        onUserAction?()
        guard (reviewAvailable || enabled), let saved else { return }
        let token = UUID(); comparisonRequest = token
        showComparison = true; baseline = nil
        do {
            let plan = try DocumentReviewDelivery.snapshot(saved)
            let output = try await execute(plan.shell, Data(), plan.maximumOutputBytes)
            let bytes = try DocumentReviewDelivery.decodeSnapshot(stdout: output.stdout, exitCode: output.exitCode, saved: saved)
            guard self.saved == saved, showComparison, (reviewAvailable || enabled), token == comparisonRequest else { return }; baseline = bytes
        } catch {
            guard showComparison, (reviewAvailable || enabled), token == comparisonRequest else { return }
            failure = error.localizedDescription; showComparison = false
        }
    }
    private func provisionalSaveTime() -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = Date()
        if let time = saved?.review.savedAt {
            let previous = formatter.date(from: time) ?? ISO8601DateFormatter().date(from: time)
            if let previous { date = max(date, previous.addingTimeInterval(0.01)) }
        }
        return formatter.string(from: date)
    }
    func document(recipient: String? = nil, includingSummaryEdit: Bool = true) throws -> DocumentReviewDocument {
        if loadingSaved { throw DocumentReviewError.loading }
        guard restored, rendererCurrent, snapshot != nil, connected, savedStatus != .notLoaded else { throw DocumentReviewError.needsHost }
        guard persistenceFailure == nil else { throw DocumentReviewError.persistence }
        _ = try DocumentReviewCodec.merge(state, saved: displaySaved, status: savedStatus)
        let time = provisionalSaveTime()
        // Let core validate recipient metadata separately. A malformed agent
        // name must never be reported as a saved-review size failure.
        _ = try DocumentReviewCodec.prepareSave(drafts: .init(host: hostID, document: state.document),
            status: .none, savedAt: time, recipient: recipient)
        do {
            return try DocumentReviewCodec.prepareSave(drafts: state, saved: displaySaved, status: savedStatus,
                savedAt: time, recipient: recipient, summary: includingSummaryEdit ? summaryEdit : nil)
        } catch { throw DocumentReviewError.saveLimit }
    }
    func deliver(_ document: DocumentReviewDocument, recipientID: String?,
                 enqueue: (@Sendable (String, UUID) async throws -> Void)?, copy: @MainActor (String) -> Void) async throws {
        onUserAction?()
        guard !retired, (reviewAvailable || enabled), rendererCurrent, !sending, pendingDelivery == nil,
              document.document == snapshot?.identity, !loadingSaved, let snapshot else { throw DocumentReviewError.changed }
        if enqueue != nil {
            guard recipientID != nil, document.recipient != nil else { throw DocumentReviewError.changed }
        } else {
            guard recipientID == nil, document.recipient == nil else { throw DocumentReviewError.changed }
        }
        let expected = try DocumentReviewCodec.prepareSave(drafts: state, saved: displaySaved, status: savedStatus,
            savedAt: document.savedAt, recipient: document.recipient, summary: document.summary)
        guard expected == document, summary == (document.summary ?? "") else { throw DocumentReviewError.changed }
        sending = true; loadEpoch = UUID()
        defer { sending = false; updatePage?() }
        let ids = state.comments.map(\.id)
        let plan = try DocumentReviewDelivery.write(document, contents: snapshot.contents, nonce: UUID().uuidString, saved: saved)
        let output = try await execute(plan.shell, plan.stdin ?? Data(), 4096)
        if output.exitCode == 3 {
            await loadSaved(afterStale: true)
            showSend = false
            failure = Self.staleSaveFailure
            throw DocumentReviewError.changed
        }
        let path = try DocumentReviewDelivery.receipt(stdout: output.stdout, exitCode: output.exitCode, filename: plan.filename)
        let pointer = try DocumentReviewDelivery.pointer(path: path)
        saved = .init(review: document, bundlePath: (path as NSString).deletingLastPathComponent)
        displaySaved = saved
        // The host took the review on the base it was given, so a concurrent save's
        // refusal and a failed saved-comments load no longer apply. Left set, they kept
        // "Another review was saved" and "Can't Read This Page" beside "Review copied"
        // after a successful retry (peer r9). Any other failure, such as a page reload
        // refused during the write, still stands.
        // The note stays until an agent or the clipboard takes it: a refused hand-off
        // keeps the drafts, so it keeps their note too.
        savedStatus = .loaded; baseline = nil; loadFailure = nil
        if failure == Self.staleSaveFailure { failure = nil }
        if let enqueue, let recipientID {
            let pending = DocumentReviewPendingDelivery(deliveryID: UUID(), recipient: document.recipient ?? recipientID,
                recipientID: recipientID, pointer: pointer, savedAt: document.savedAt, commentIDs: ids)
            // Persist both the current drafts and journal before submitting any bytes.
            try await persistNow()
            try await file?.saveDelivery(pending); pendingDelivery = pending
            guard reviewAvailable || enabled else { throw DocumentReviewError.unavailable }
            do { try await enqueue(pointer, pending.deliveryID) }
            catch let error as DocumentReviewError where error.isNotWritten {
                try await file?.saveDelivery(nil); pendingDelivery = nil; throw error
            }
            try await finishAcceptedDelivery(pending)
        } else {
            let previous = state
            state.comments.removeAll { ids.contains($0.id) }
            do { try await persistNow() } catch { state = previous; throw error }
            copy(pointer)
            clearNote(sent: document)
        }
        showSend = false
        notice = enqueue == nil ? String(localized: "Review copied") : String(localized: "Review handed to the agent send queue")
    }
    /// The send coordinator awaits this before the lease can type the pointer.
    func recordOutgoing(deliveryID: UUID, outgoingID: UUID) async throws {
        guard sending, var pending = pendingDelivery, pending.deliveryID == deliveryID, pending.accepted != true else {
            throw DocumentReviewError.changed
        }
        pending.outgoingID = outgoingID
        try await file?.saveDelivery(pending)
        pendingDelivery = pending
    }
    private func finishAcceptedDelivery(_ pending: DocumentReviewPendingDelivery) async throws {
        var accepted = pendingDelivery ?? pending
        accepted.accepted = true
        pendingDelivery = accepted
        try await file?.saveDelivery(accepted)
        try await finishDelivery(accepted)
    }
    private func finishDelivery(_ pending: DocumentReviewPendingDelivery) async throws {
        let previous = state
        state.comments.removeAll { pending.commentIDs.contains($0.id) }
        do { try await persistNow() } catch { state = previous; throw error }
        try await file?.saveDelivery(nil); pendingDelivery = nil; failure = nil
        if let sent = saved?.review, sent.savedAt == pending.savedAt { clearNote(sent: sent) }
        updatePage?()
    }
    /// Each review has its own note: once it has gone out, the next review starts
    /// empty. A note edited after that review was prepared is the next review's.
    private func clearNote(sent: DocumentReviewDocument) {
        if (summaryEdit ?? "") == (sent.summary ?? "") { summaryEdit = nil }
    }
    func deliveryArrived() async {
        guard !retired, (reviewAvailable || enabled), !sending, let pending = pendingDelivery else { return }
        sending = true; defer { sending = false }
        do { try await finishAcceptedDelivery(pending) } catch { failure = error.localizedDescription }
    }
    func sendAgain(_ enqueue: @Sendable (String, UUID) async throws -> Void, acceptedOutgoing: UUID? = nil) async throws {
        onUserAction?()
        guard !retired, (reviewAvailable || enabled), !sending, !retryingDelivery, let pending = pendingDelivery else { return }
        retryingDelivery = true; sending = true
        defer { retryingDelivery = false; sending = false }
        if pending.accepted != true, let outgoingID = pending.outgoingID {
            // An absent receipt after restart does not establish that no bytes were typed.
            guard acceptedOutgoing == outgoingID else { throw DocumentReviewError.uncertainDelivery }
        } else if pending.accepted != true {
            do { try await enqueue(pending.pointer, pending.deliveryID) }
            catch let error as DocumentReviewError where error.isNotWritten {
                // A refused retry says nothing about the original uncertain attempt.
                throw DocumentReviewError.retryNotWritten
            }
        }
        try await finishAcceptedDelivery(pending)
    }
    private func edited() {
        saveTask?.cancel()
        guard !retired else { return }
        guard restored else { return }
        saveRevision &+= 1
        let state = state, revision = saveRevision
        saveTask = Task { [weak self, file] in
            do {
                try await Task.sleep(for: .milliseconds(200))
                try await file?.save(state, revision: revision)
                self?.persistenceFailure = nil
            } catch is CancellationError { } catch { self?.persistenceFailure = DocumentReviewError.persistence.localizedDescription }
        }
    }
    func persistNow() async throws {
        guard !retired || sending else { return }
        await restore()
        guard !retired || sending else { return }
        try await writeDrafts()
    }
    /// A replacement model waits for the admitted delivery and last device write.
    func retire() -> Task<Void, Never> {
        if let retirement { return retirement }
        retired = true
        pageGate.invalidate()
        reloadID = UUID(); loadEpoch = UUID(); loadTaskID = UUID()
        loadTask?.cancel(); saveTask?.cancel()
        let task = Task<Void, Never> {
            await restore()
            if sending { await withCheckedContinuation { sendWaiters.append($0) } }
            try? await writeDrafts()
        }
        retirement = task
        return task
    }
    private func writeDrafts() async throws {
        saveTask?.cancel(); saveRevision &+= 1
        do { try await file?.save(state, revision: saveRevision); persistenceFailure = nil }
        catch { persistenceFailure = DocumentReviewError.persistence.localizedDescription; throw error }
    }
    #if DEBUG
    var harnessAgentCenter: Bool?
    var harnessAgents: [ChangesetAgentChoice]?
    var harnessSend: (@Sendable (String, UUID) async throws -> Void)?
    var harnessScene: String?
    var harnessSetup: (() async -> Void)?
    func harnessLoadFailure() { loadFailure = String(localized: "Could not load saved comments; previous comments kept") }
    var outlinedElement: String?
    func seed(_ snapshot: DocumentReviewSnapshot, state: DocumentReviewDeviceDrafts, saved: DocumentReviewSavedReview? = nil,
              status: DocumentReviewSavedStatus = .none, pending: DocumentReviewPendingDelivery? = nil) {
        self.snapshot = snapshot; self.state = state; self.saved = saved; displaySaved = try? Self.anchorSaved(saved, to: snapshot); savedStatus = status; connected = status != .notLoaded; pendingDelivery = pending
        restored = true; rendererCurrent = true
    }
    #endif
}

/// A linear, bounded comparison: one changed region between shared prefix and
/// suffix. The existing change-set parser/full-file renderer owns row policy.
enum DocumentReviewComparison {
    static func rows(old: Data, new: Data) throws -> [ChangesetDisplayRow] {
        let before = ChangesetPresentation.contentLines(old), after = ChangesetPresentation.contentLines(new)
        guard before.count + after.count < ChangesetPresentation.maximumRows else { throw DocumentReviewError.limit }
        func equal(_ a: Int, _ b: Int) -> Bool { before[a].bytes == after[b].bytes && before[a].hasNewline == after[b].hasNewline }
        var prefix = 0, suffix = 0
        while prefix < min(before.count, after.count), equal(prefix, prefix) { prefix += 1 }
        while suffix < min(before.count, after.count) - prefix, equal(before.count - suffix - 1, after.count - suffix - 1) { suffix += 1 }
        let oldCount = before.count - prefix - suffix, newCount = after.count - prefix - suffix
        var patch = Data("diff --git a/document b/document\n--- a/document\n+++ b/document\n".utf8)
        if oldCount + newCount > 0 {
            patch.append(Data("@@ -\(oldCount == 0 ? prefix : prefix + 1),\(oldCount) +\(newCount == 0 ? prefix : prefix + 1),\(newCount) @@\n".utf8))
            for (parts, count, marker) in [(before, oldCount, UInt8(45)), (after, newCount, UInt8(43))] {
                for line in parts[prefix..<(prefix + count)] {
                    patch.append(marker); patch.append(line.bytes); patch.append(10)
                    if !line.hasNewline { patch.append(Data("\\ No newline at end of file\n".utf8)) }
                }
            }
        }
        guard let file = ChangesetParsers.diff(patch).files.first,
              let full = ChangesetLoadedFile.make(file, old: old, new: new).full else { throw DocumentReviewError.limit }
        return full
    }
}
