import Foundation
import SwiftUI
import JavaScriptCore
import TesseraCore
import NIOCore
import XCTest
import UIKit
import WebKit
@testable import Tessera

@MainActor
final class DocumentReviewTests: XCTestCase {
    /// r23: an iPad review of a forwarded page saved WebKit's serialized DOM (2,330 bytes)
    /// where Android and the agent read the served file (2,304), so Android showed
    /// "Page changed". The refetch keeps only the exact body the page displayed.
    func testForwardedPageRefetchKeepsOnlyTheDisplayedBodyFromItsOrigin() async {
        let origin = URL(string: "http://localhost:41974/")!
        let page = URL(string: "http://localhost:41974/r22-review.html#checkpoint-02")!
        let body = Data("<!doctype html><title>r</title><p>marker</p>".utf8)
        func fetch(_ address: URL = page, size: Int, status: Int = 200, type: String = "text/html; charset=utf-8") async -> Data? {
            RefetchStub.reply = (status, type, body); RefetchStub.requested = []
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RefetchStub.self]
            return await DocumentReviewPageRefetch.fetch(address, origin: origin, displayedSize: size, configuration: configuration,
                                                         cookies: [], userAgent: "probe")
        }
        let exact = await fetch(size: body.count)
        XCTAssertEqual(exact, body)
        XCTAssertEqual(RefetchStub.requested.map(\.absoluteString), ["http://localhost:41974/r22-review.html"], "no fragment")
        XCTAssertEqual(RefetchStub.headers?["Accept-Encoding"], "identity")
        XCTAssertEqual(RefetchStub.headers?["User-Agent"], "probe")
        // Another revision than the one displayed: the page keeps its last-resort snapshot.
        let shorter = await fetch(size: body.count + 1)
        XCTAssertNil(shorter)
        let longer = await fetch(size: body.count - 1)
        XCTAssertNil(longer)
        let missing = await fetch(size: body.count, status: 404)
        XCTAssertNil(missing)
        let plain = await fetch(size: body.count, type: "text/plain")
        XCTAssertNil(plain)
        // Never fetched: an unknown displayed size, or another origin.
        let unknown = await fetch(size: 0)
        XCTAssertNil(unknown)
        XCTAssertTrue(RefetchStub.requested.isEmpty)
        let foreign = await fetch(URL(string: "http://localhost:41975/r22-review.html")!, size: body.count)
        XCTAssertNil(foreign)
        XCTAssertTrue(RefetchStub.requested.isEmpty)
    }

    func testDocumentCommentCardFitsBelowOrFlipsAboveTheSelection() {
        let selection = CGRect(x: 690, y: 250, width: 20, height: 30)
        let page = CGRect(x: 8, y: 80, width: 704, height: 500)
        let width = ReviewComposerLayout.cardWidth(in: 720)
        XCTAssertEqual(width, 420)
        XCTAssertEqual(ReviewComposerLayout.documentCardOrigin(selection: selection, page: page, width: width, height: 140),
                       CGPoint(x: 292, y: 288))

        let aboveKeyboard = CGRect(x: 8, y: 80, width: 704, height: 260)
        XCTAssertEqual(ReviewComposerLayout.documentCardOrigin(selection: selection, page: aboveKeyboard, width: width, height: 140),
                       CGPoint(x: 292, y: 102))

        let clippedSelection = CGRect(x: -40, y: 10, width: 20, height: 30)
        XCTAssertEqual(ReviewComposerLayout.documentCardOrigin(selection: clippedSelection, page: page, width: width, height: 140),
                       CGPoint(x: 8, y: 80))
    }

    /// With the keyboard up neither side may fit a full card: the composer's
    /// budget is the larger gap, so it trims its field there instead of
    /// covering the selection (review: page 80–440, selection 232–260).
    func testDocumentCardBudgetIsTheLargerGapBesideTheSelection() {
        let page = CGRect(x: 8, y: 80, width: 704, height: 360)
        let selection = CGRect(x: 100, y: 232, width: 200, height: 28)
        XCTAssertEqual(ReviewComposerLayout.documentCardBudget(selection: selection, page: page), 172)
        let high = CGRect(x: 100, y: 100, width: 200, height: 20)
        XCTAssertEqual(ReviewComposerLayout.documentCardBudget(selection: high, page: page), 312)
        // No gap fits a composer: the page is the budget, as before.
        let tall = CGRect(x: 100, y: 120, width: 200, height: 260)
        XCTAssertEqual(ReviewComposerLayout.documentCardBudget(selection: tall, page: page), 360)
        // At accessibility text sizes the minimum scales up: a 172 pt gap no
        // longer holds the composer, so the whole page is the budget.
        XCTAssertEqual(ReviewComposerLayout.documentCardBudget(selection: selection, page: page, minimum: 300), 360)
        // A selection scrolled below a short visible page: its gap runs past
        // the page, but the card can't be taller than what's visible.
        let shortPage = CGRect(x: 8, y: 80, width: 704, height: 180)
        let belowPage = CGRect(x: 100, y: 700, width: 200, height: 20)
        XCTAssertEqual(ReviewComposerLayout.documentCardBudget(selection: belowPage, page: shortPage), 180)
        let card = ReviewComposerLayout.documentCardOrigin(selection: selection, page: page, width: 420, height: 172)
        XCTAssertGreaterThanOrEqual(card.y, selection.maxY)
    }

    func testComposerCollapsesChromeOnlyForFocusedCompactPhoneOutsideRails() {
        for phone in [false, true] {
            for compactHeight in [false, true] {
                for focused in [false, true] {
                    for rail in [false, true] {
                        XCTAssertEqual(ReviewComposerLayout.collapsesBrowserChrome(isPhone: phone, compactHeight: compactHeight,
                            composerFocused: focused, usesRail: rail), phone && compactHeight && focused && !rail)
                    }
                }
            }
        }
    }

    /// The page script's count limits arrive as a WebKit JavaScript exception:
    /// they read as "too long" with the quiet line, never a Retry that can't work.
    /// Peer H-05 r5: the load-failure line reached Diagnostics as
    /// `error=<redacted>`. The type and case name survive redaction; an
    /// error's text payload is never logged.
    func testLoadFailureDiagnosticNamesTheCaseWithoutItsPayload() {
        XCTAssertEqual(DiagnosticLogStore.caseName(of: FileBridgeError.notConnected), "notConnected")
        XCTAssertEqual(DiagnosticLogStore.caseName(of: FileBridgeError.network("ssh to 192.0.2.7 failed: secret")), "network")
        XCTAssertEqual(DiagnosticLogStore.caseName(of: CocoaError(.fileReadNoSuchFile)), "NSCocoaErrorDomain#260")
        let line = "document-review load failed step=execute kind=html errorType=FileBridgeError case=network"
        XCTAssertEqual(DiagnosticLogStore.sanitizedMessageForTesting(line), line)
    }

    func testPageScriptCountLimitsReadAsTooLongNotAFailure() {
        for message in ["Error: projection limit", "Error: element limit"] {
            let error = NSError(domain: "WKErrorDomain", code: 4, userInfo: ["WKJavaScriptExceptionMessage": message,
                                                                             NSLocalizedDescriptionKey: "A JavaScript exception occurred"])
            XCTAssertEqual(DocumentReviewUnavailable.reason(for: error), .tooLong, message)
            XCTAssertEqual(DocumentReviewFileView.outcome(for: error, attached: false), .plainViewer(.tooLong), message)
        }
        let other = NSError(domain: "WKErrorDomain", code: 4, userInfo: ["WKJavaScriptExceptionMessage": "TypeError: x is undefined"])
        XCTAssertNil(DocumentReviewUnavailable.reason(for: other))
        // The same words from anywhere else are not a page-script limit.
        XCTAssertNil(DocumentReviewUnavailable.reason(for: NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: "projection limit"])))
    }

    /// A selection the page script refuses (inside an iframe, collapsed, too
    /// long) explains itself for a moment and never marks the page unreadable
    /// (peer H-04: an iframe selection showed "Can't Read This Page · Retry").
    func testRefusedSelectionsHintInsteadOfFailingThePage() {
        func exception(_ message: String) -> Error {
            NSError(domain: "WKErrorDomain", code: 4, userInfo: ["WKJavaScriptExceptionMessage": "Error: " + message])
        }
        XCTAssertEqual(DocumentReviewSelectionRefusal(exception("selection in frame")), .inFrame)
        XCTAssertEqual(DocumentReviewSelectionRefusal(exception("selection limit")), .tooLong)
        XCTAssertEqual(DocumentReviewSelectionRefusal(exception("no selection")), .nothingSelected)
        XCTAssertEqual(DocumentReviewSelectionRefusal(exception("selection outside document")), .nothingSelected)
        XCTAssertNil(DocumentReviewSelectionRefusal(exception("projection limit")), "a page limit stays a page reason")
        XCTAssertNil(DocumentReviewSelectionRefusal(NSError(domain: NSURLErrorDomain, code: -1, userInfo: [
            "WKJavaScriptExceptionMessage": "selection in frame"])))
        XCTAssertNil(DocumentReviewSelectionRefusal.nothingSelected.hint)
        XCTAssertEqual(DocumentReviewSelectionRefusal.inFrame.hint, "Can't comment on text inside an embedded frame.")
        XCTAssertNotNil(DocumentReviewSelectionRefusal.tooLong.hint)
    }

    /// A rendered Markdown selection over the quote limit hints, as an HTML
    /// page's does, and one of only whitespace does nothing; neither marks the
    /// page unreadable (review finding: iOS showed a raw core error).
    func testNativeSelectionOverTheLimitHintsAndWhitespaceIsIgnored() async throws {
        let big = String(repeating: "a", count: DocumentReviewLimits.quoteBytes + 10)
        let contents = Data("# Title\n\n\(big)\n\nfoo bar\n".utf8)
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes("/long.md"), kind: .markdown, contents: contents)
        let fresh = DocumentReviewSnapshot(identity: identity, contents: contents,
            blocks: [.init(id: "big", text: ReviewBytes(big), source: .init(startLine: 3, endLine: 3)),
                     .init(id: "words", text: ReviewBytes("foo bar"), source: .init(startLine: 5, endLine: 5))])
        let host = ReviewTestHost()
        let model = try DocumentReviewModel(hostID: "host", identity: identity, persistenceURL: nil, execute: { try await host.execute($0, stdin: $1, maximum: $2) })
        await model.restore()
        model.enabled = true; try await model.reload(fresh); model.rendererCurrent = true
        await model.select(.init(start: .init(blockID: "words", offset: 3), end: .init(blockID: "words", offset: 4)))
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint); XCTAssertNil(model.composer)
        await model.select(.init(start: .init(blockID: "big", offset: 0), end: .init(blockID: "big", offset: big.utf8.count)))
        XCTAssertNil(model.failure, "an over-long selection never fails the page")
        XCTAssertEqual(model.selectionHint, DocumentReviewSelectionRefusal.tooLong.hint)
        XCTAssertNil(model.composer)
        // Any other refusal (here a range that runs backwards) hints and is logged; the page still reads.
        await model.select(.init(start: .init(blockID: "words", offset: 0), end: .init(blockID: "big", offset: 1)))
        XCTAssertNil(model.failure); XCTAssertEqual(model.selectionHint, DocumentReviewSelectionRefusal.refused.hint)
        XCTAssertNil(model.composer)
        await model.select(.init(start: .init(blockID: "words", offset: 0), end: .init(blockID: "words", offset: 3)))
        XCTAssertNotNil(model.composer); XCTAssertNil(model.selectionHint, "a selection that comments clears the hint")
    }

    /// A review that can't attach for a size reason keeps the document in the
    /// plain viewer with a quiet line; other failures offer Retry, never a raw
    /// core error and never an endless spinner.
    func testReviewAttachFallsBackToThePlainViewerForLimitsAndRetriesOtherErrors() throws {
        XCTAssertEqual(DocumentReviewFileView.outcome(for: DocumentReviewUnavailable.fileTooLarge, attached: false), .plainViewer(.fileTooLarge))
        XCTAssertEqual(DocumentReviewUnavailable.reason(for: ChangesetError.invalidArgument, sourceBytes: DocumentReviewLimits.sourceBytes + 1), .fileTooLarge)
        XCTAssertNil(DocumentReviewUnavailable.reason(for: ChangesetError.invalidArgument, sourceBytes: DocumentReviewLimits.sourceBytes))
        // 1,100 Markdown blocks exceed the review block limit.
        let long = Data((1...1_100).map { "Paragraph \($0)." }.joined(separator: "\n\n").utf8)
        XCTAssertThrowsError(try DocumentReviewTextProjection.make(contents: long, markdown: true)) { error in
            XCTAssertEqual(DocumentReviewFileView.outcome(for: error, attached: false), .plainViewer(.tooLong))
            XCTAssertEqual(DocumentReviewFileView.outcome(for: error, attached: true), .plainViewer(.tooLong))
        }
        XCTAssertNoThrow(try DocumentReviewTextProjection.make(contents: Data((1...1_000).map { "Paragraph \($0)." }.joined(separator: "\n\n").utf8), markdown: true))
        // A core refusal is never shown raw.
        let big = Data(repeating: 0x61, count: DocumentReviewLimits.sourceBytes + 1)
        XCTAssertThrowsError(try DocumentReviewCodec.identity(path: ReviewBytes("/a.log"), kind: .text, contents: big)) { error in
            guard case let .failed(message) = DocumentReviewFileView.outcome(for: error, attached: false) else { return XCTFail("\(error)") }
            XCTAssertFalse(message.contains("ChangesetError")); XCTAssertFalse(message.contains("error 0"))
        }
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        let readable = String(localized: "This document couldn't be read for comments")
        XCTAssertEqual(DocumentReviewFileView.outcome(for: missing, attached: false), .failed(readable))
        XCTAssertEqual(DocumentReviewFileView.outcome(for: missing, attached: true), .attachedFailure(readable))
        XCTAssertEqual(DocumentReviewUnavailable.fileTooLarge.message, String(localized: "Comments aren't available for files over 256 KB"))
        XCTAssertEqual(DocumentReviewUnavailable.tooLong.message, String(localized: "This document is too long to comment on"))

        // The quiet line is not a problem to fix: no Retry chip, no red dot.
        let identity = ReviewDocumentIdentity(path: ReviewBytes("/fixture/build.log"), kind: .text, revision: "sha256:" + String(repeating: "0", count: 64))
        let model = try DocumentReviewModel(hostID: "D0C5A11E-0000-4000-8000-00000000D0C5", identity: identity, execute: { _, _, _ in throw FileBridgeError.notConnected })
        model.reviewAvailable = true; model.commentMode = true
        model.failure = "earlier"
        model.unavailable = .fileTooLarge
        XCTAssertNil(model.failure)
        XCTAssertNil(model.chromeProblem)
        XCTAssertFalse(model.marking)
        XCTAssertTrue(model.commentModeValue.contains(DocumentReviewUnavailable.fileTooLarge.message))
        XCTAssertFalse(model.showsReview, "nothing to send: only the quiet line")
    }

    /// Drafts are keyed by path, so they outlive a file growing past a size limit. Past
    /// it, drafts or a delivery waiting to be confirmed keep the review (rail, bar, Send)
    /// on screen (review finding: on iPad they became unreachable).
    func testUnavailableDocumentWithSomethingToSendKeepsTheReview() throws {
        for (scene, expected) in [("drafts", true), ("pending-delivery", true), ("empty", false)] {
            let model = try DocumentReviewHarness.make(scene: scene, kind: "markdown").model
            XCTAssertTrue(model.showsReview, scene)
            model.unavailable = .tooLong
            XCTAssertEqual(model.showsReview, expected, scene)
            model.unavailable = nil
            XCTAssertTrue(model.showsReview, scene)
        }
    }

    /// A review carries the document it reviewed. Past a size limit with a copy read
    /// earlier, Send stays; with none (the file grew past the limit, then reopened) there is
    /// nothing to send, so no button is offered (peer r8: it showed disabled, unexplained).
    func testUnavailableDocumentOffersSendOnlyWithACopyToReview() throws {
        let read = try DocumentReviewHarness.make(scene: "drafts", kind: "markdown").model
        XCTAssertNotNil(read.snapshot); XCTAssertTrue(read.offersSend)
        read.unavailable = .fileTooLarge
        XCTAssertTrue(read.offersSend, "the copy read before the file grew can still be reviewed")

        let unread = try DocumentReviewHarness.make(scene: "drafts", kind: "large-log").model
        XCTAssertNil(unread.snapshot); XCTAssertTrue(unread.offersSend, "before the limit is known")
        unread.unavailable = .fileTooLarge
        XCTAssertFalse(unread.offersSend)
        unread.unavailable = nil
        XCTAssertTrue(unread.offersSend)
    }

    func testCompactComposerScrollsWholeEditorBeforeViolatingActionBudget() {
        let actions: CGFloat = 44, field: CGFloat = 40, context: CGFloat = 70
        let exactFit = actions + field + context + 36
        XCTAssertFalse(ReviewComposerLayout.scrollsEditor(compactHeight: true, maximumHeight: exactFit,
            actionsHeight: actions, fieldLine: field, minimumContext: context))
        XCTAssertFalse(ReviewComposerLayout.scrollsEditor(compactHeight: true, maximumHeight: exactFit - 0.25,
            actionsHeight: actions, fieldLine: field, minimumContext: context))
        XCTAssertTrue(ReviewComposerLayout.scrollsEditor(compactHeight: true, maximumHeight: exactFit - 1,
            actionsHeight: actions, fieldLine: field, minimumContext: context))
        // The original 90 pt remainder cannot hold a field plus actions. The
        // scrolling editor still keeps every point of its actions above the IME.
        for available in [CGFloat(90), 178] {
            let editor = ReviewComposerLayout.scrollingEditorHeight(maximumHeight: available, actionsHeight: actions)
            XCTAssertEqual(editor + actions + 30, available)
            XCTAssertTrue(ReviewComposerLayout.scrollsEditor(compactHeight: true, maximumHeight: available,
                actionsHeight: actions, fieldLine: field, minimumContext: context))
            XCTAssertFalse(ReviewComposerLayout.scrollsEditor(compactHeight: false, maximumHeight: available,
                actionsHeight: actions, fieldLine: field, minimumContext: context), "portrait and iPad retain their existing layout")
            XCTAssertFalse(ReviewComposerLayout.scrollsEditor(compactHeight: true, usesRail: true, maximumHeight: available,
                actionsHeight: actions, fieldLine: field, minimumContext: context), "unfolded rail layout stays unchanged")
        }
        XCTAssertEqual(ReviewComposerLayout.scrollingEditorHeight(maximumHeight: 178, actionsHeight: 100), 48)
        XCTAssertEqual(ReviewComposerLayout.scrollingEditorHeight(maximumHeight: 20, actionsHeight: 44), 0)
    }

    func testComposerBudgetReservesMeasuredActionsAndScaledLineBeforeContext() {
        XCTAssertEqual(ReviewComposerLayout.minimumContextHeight(header: 14, quoteLine: 16), 36)
        XCTAssertEqual(ReviewComposerLayout.minimumContextHeight(header: 0, quoteLine: 16), 16)
        // A location, outdated notice and error contribute their actual combined height.
        XCTAssertEqual(ReviewComposerLayout.minimumContextHeight(header: 130, quoteLine: 32), 168)
        XCTAssertEqual(ReviewComposerLayout.maximumHeight(availableHeight: 400, actionsHeight: 44, fieldLine: 16, minimumContext: 36), 260)
        XCTAssertEqual(ReviewComposerLayout.maximumHeight(availableHeight: 175, actionsHeight: 100, fieldLine: 40, minimumContext: 70), 175)
        XCTAssertEqual(ReviewComposerLayout.maximumHeight(availableHeight: 400, actionsHeight: 100, fieldLine: 40, minimumContext: 168), 344)
        XCTAssertEqual(ReviewComposerLayout.maximumHeight(availableHeight: 100, actionsHeight: 100, fieldLine: 40, minimumContext: 70), 100)
        XCTAssertEqual(ReviewComposerLayout.maximumHeight(availableHeight: -10, actionsHeight: 44, fieldLine: 16, minimumContext: 36), 0)
        XCTAssertEqual(ReviewComposerLayout.editorHeight(maximumHeight: 300, actionsHeight: 44, lineHeight: 16), 226)
        XCTAssertEqual(ReviewComposerLayout.editorHeight(maximumHeight: 170, actionsHeight: 100, lineHeight: 40), 40)
        XCTAssertEqual(ReviewComposerLayout.editorHeight(maximumHeight: 100, actionsHeight: 100, lineHeight: 40), 40)
        // The quote's viewport is what the field leaves; an unmeasured field counts as one line.
        XCTAssertEqual(ReviewComposerLayout.contextHeight(editorHeight: 120, field: 40, lineHeight: 30), 74)
        XCTAssertEqual(ReviewComposerLayout.contextHeight(editorHeight: 120, field: 0, lineHeight: 30), 84)
        XCTAssertEqual(ReviewComposerLayout.contextHeight(editorHeight: 50, field: 60, lineHeight: 30), 0)
        // Content-sized up to the cap; taller content scrolls inside the cap.
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: 40, cap: 74), 40)
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: 200, cap: 74), 74)
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: 40, cap: 0), 0)
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: 0, cap: 74), 0)
        XCTAssertEqual(ReviewComposerLayout.fieldLineLimit(editorHeight: 400, lineHeight: 16), 5)
        XCTAssertEqual(ReviewComposerLayout.fieldLineLimit(editorHeight: 100, lineHeight: 40), 2)
        XCTAssertEqual(ReviewComposerLayout.fieldLineLimit(editorHeight: 40, lineHeight: 40), 1)
        XCTAssertEqual(ReviewComposerLayout.fieldLineLimit(editorHeight: 40, lineHeight: 0), 1)
    }

    func testComposerAX5ShortWindowBorrowsDocumentSpaceForLocationAndFirstQuoteLine() {
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let quoteLine = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits).lineHeight
        let fieldLine = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).lineHeight
        let minimumContext = ReviewComposerLayout.minimumContextHeight(header: quoteLine, quoteLine: quoteLine)
        let required = 44 + fieldLine + minimumContext + 36
        // The window fits both context lines, but its 65% cap does not.
        let available = required + 10
        let maximum = ReviewComposerLayout.maximumHeight(availableHeight: available, actionsHeight: 44,
            fieldLine: fieldLine, minimumContext: minimumContext)
        XCTAssertGreaterThan(maximum, available * 0.65)
        XCTAssertEqual(maximum, required, accuracy: 0.001)
        let editor = ReviewComposerLayout.editorHeight(maximumHeight: maximum, actionsHeight: 44, lineHeight: fieldLine)
        XCTAssertFalse(ReviewComposerLayout.quoteFirst(editorHeight: editor, fieldLine: fieldLine, minimumContext: minimumContext))
        let viewport = ReviewComposerLayout.contextHeight(editorHeight: editor, field: fieldLine, lineHeight: fieldLine)
        XCTAssertEqual(viewport, minimumContext, accuracy: 0.001)
        XCTAssertEqual(ReviewComposerLayout.fieldLineLimit(editorHeight: editor - minimumContext - 6, lineHeight: fieldLine), 1)
        // A short quote is content-sized; a long quote scrolls from the same first line.
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: minimumContext, cap: viewport), minimumContext, accuracy: 0.001)
        XCTAssertEqual(ReviewComposerLayout.contextViewport(content: minimumContext + quoteLine * 2, cap: viewport), minimumContext, accuracy: 0.001)
    }

    func testComposerPutsQuoteFirstOnlyWhenTheFullWindowCannotFitItsHeader() {
        let fieldLine: CGFloat = 40, quoteLine: CGFloat = 32, header: CGFloat = 32
        let minimumContext = ReviewComposerLayout.minimumContextHeight(header: header, quoteLine: quoteLine)
        let minimumWithHeader = 44 + fieldLine + minimumContext + 36
        for (available, quoteFirst) in [(minimumWithHeader, false), (minimumWithHeader - 1, true), (44 + fieldLine + quoteLine + 36, true)] {
            let maximum = ReviewComposerLayout.maximumHeight(availableHeight: available, actionsHeight: 44,
                fieldLine: fieldLine, minimumContext: minimumContext)
            let editor = ReviewComposerLayout.editorHeight(maximumHeight: maximum, actionsHeight: 44, lineHeight: fieldLine)
            XCTAssertEqual(ReviewComposerLayout.quoteFirst(editorHeight: editor, fieldLine: fieldLine, minimumContext: minimumContext), quoteFirst)
            let viewport = ReviewComposerLayout.contextHeight(editorHeight: editor, field: fieldLine, lineHeight: fieldLine)
            XCTAssertGreaterThanOrEqual(viewport, quoteLine)
            XCTAssertLessThanOrEqual(viewport + 6 + fieldLine, editor)
        }
        let quoteOnly = ReviewComposerLayout.minimumContextHeight(header: 0, quoteLine: quoteLine)
        XCTAssertFalse(ReviewComposerLayout.quoteFirst(editorHeight: fieldLine + 6 + quoteLine, fieldLine: fieldLine, minimumContext: quoteOnly))
        // Real font measurements are fractional. Treat a subpixel difference as
        // a fit so cancellation cannot flip the context ordering at the boundary.
        let fractionalField: CGFloat = 42.234, fractionalContext: CGFloat = 65.875
        let exactEditor = fractionalField + 6 + fractionalContext
        XCTAssertFalse(ReviewComposerLayout.quoteFirst(editorHeight: exactEditor, fieldLine: fractionalField, minimumContext: fractionalContext))
        XCTAssertFalse(ReviewComposerLayout.quoteFirst(editorHeight: exactEditor - 0.25, fieldLine: fractionalField, minimumContext: fractionalContext))
        XCTAssertTrue(ReviewComposerLayout.quoteFirst(editorHeight: exactEditor - 1, fieldLine: fractionalField, minimumContext: fractionalContext))
        // In an impossible window context yields before the field or the actions.
        XCTAssertTrue(ReviewComposerLayout.quoteFirst(editorHeight: fieldLine, fieldLine: fieldLine, minimumContext: minimumContext))
        XCTAssertEqual(ReviewComposerLayout.contextHeight(editorHeight: fieldLine, field: fieldLine, lineHeight: fieldLine), 0)
    }

    func testPagePaletteResolvesTraitsAndCombinesOpacity() {
        let dynamic = UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor.white : UIColor.black
        }
        XCTAssertEqual(DocumentReviewPagePalette.css(dynamic, traits: .init(userInterfaceStyle: .dark)), "rgba(255,255,255,1.0)")
        XCTAssertEqual(DocumentReviewPagePalette.css(dynamic, traits: .init(userInterfaceStyle: .light)), "rgba(0,0,0,1.0)")
        XCTAssertEqual(DocumentReviewPagePalette.css(UIColor(red: 1, green: 0.5, blue: 0, alpha: 0.5),
            traits: .init(userInterfaceStyle: .light), alpha: 0.5), "rgba(255,127,0,0.25)")
    }

    func testPagePaletteRefreshKeepsDOMSelectionAndExistingOverlays() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("<html><body style='color:rgb(30,40,50);min-height:3000px'><p id='words'>selected words</p><svg id='chart' width='100' height='100'></svg></body></html>", baseURL: URL(string: "https://fixture.invalid/"))
        // The first WebContent process can take several seconds to launch on a busy host.
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let value = try await view.evaluateJavaScript("""
          (() => {
            const text=document.querySelector('#words').firstChild,range=document.createRange();
            range.setStart(text,0);range.setEnd(text,8);getSelection().removeAllRanges();getSelection().addRange(range);
            tesseraDocumentReview.pins({pins:[{token:1,locator:'p#words'}]});
            const r=document.querySelector('#chart').getBoundingClientRect();
            tesseraDocumentReview.preview(r.left+5,r.top+5);
            const layers=Array.from(document.querySelectorAll('div[data-tessera-review-overlay]'));
            const y=scrollY,selection=getSelection().toString();
            tesseraDocumentReview.setTheme({highlight:'rgba(0,100,200,0.16)',border:'rgb(0,100,200)',outline:'rgb(10,20,30)'});
            return {connected:layers.every(e=>e.isConnected),count:layers.length,
              selection:getSelection().toString(),originalSelection:selection,offset:scrollY,originalOffset:y,
              ink:getComputedStyle(document.body).color,background:layers[0].style.backgroundColor,
              outline:layers[1].style.borderColor};
          })()
        """)
        let result = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(result["connected"] as? Bool, true)
        XCTAssertEqual(result["count"] as? Int, 2)
        XCTAssertEqual(result["selection"] as? String, "selected")
        XCTAssertEqual(result["selection"] as? String, result["originalSelection"] as? String)
        XCTAssertEqual(result["offset"] as? Double, result["originalOffset"] as? Double)
        XCTAssertEqual(result["ink"] as? String, "rgb(30, 40, 50)")
        XCTAssertEqual(result["background"] as? String, "rgba(0, 100, 200, 0.16)")
        XCTAssertEqual(result["outline"] as? String, "rgb(10, 20, 30)")
        view.stopLoading()
    }

    func testNativeThemeRefreshPreservesSelectionViewportAndComposer() async throws {
        let model = try await fixture()
        await model.selectLines(.init(startLine: 1, endLine: 1))
        model.composerText = "keep this unfinished comment"
        let composer = model.composer?.id, generation = model.generation
        let contents = Data(("# heading\n\n" + String(repeating: "body text\n\n", count: 100)).utf8)
        let projection = try DocumentReviewTextProjection.make(contents: contents, markdown: true)
        let native = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let coordinator = DocumentReviewNativeText.Coordinator()
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let dark = DesignTokens.make(mode: .dark, accent: .blue)
        let light = DesignTokens.make(mode: .light, accent: .green)
        native.update(view, coordinator: coordinator, tokens: dark, colorScheme: .dark)
        view.layoutIfNeeded()
        view.selectedRange = NSRange(location: 12, length: 4)
        view.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        let selection = view.selectedRange, offset = view.contentOffset
        let oldInk = view.attributedText.attribute(.foregroundColor, at: 12, effectiveRange: nil) as? UIColor
        native.update(view, coordinator: coordinator, tokens: light, colorScheme: .light)
        let ink = view.attributedText.attribute(.foregroundColor, at: 12, effectiveRange: nil) as? UIColor
        XCTAssertNotEqual(oldInk, ink)
        XCTAssertEqual(ink, UIColor(light.fgMuted))
        XCTAssertEqual(view.lineNumberColor, UIColor(light.fgDim))
        XCTAssertEqual(view.tableBorderColor, UIColor(light.border))
        XCTAssertEqual(view.selectedRange, selection)
        XCTAssertEqual(view.contentOffset, offset)
        XCTAssertEqual(model.composer?.id, composer)
        XCTAssertEqual(model.composerText, "keep this unfinished comment")
        XCTAssertEqual(model.generation, generation)
    }

    func testReviewModeKeepsCommentsWhenAgentCenterIsDisabled() async throws {
        let model = try await fixture()
        await model.selectLines(.init(startLine: 1, endLine: 1))
        model.composerText = "keep this"
        model.addComment()
        model.marking = true; model.showList = true; model.showSend = true
        model.enabled = false
        XCTAssertFalse(model.marking); XCTAssertFalse(model.showList); XCTAssertFalse(model.showSend)
        XCTAssertEqual(model.comments.count, 1)
        await model.selectLines(.init(startLine: 2, endLine: 2))
        XCTAssertNil(model.composer)
        model.enabled = true
        XCTAssertEqual(model.comments.first?.text, "keep this")
    }

    func testNewRendererMustCompleteBeforeSelectionOrSending() async throws {
        let model = try await fixture()
        model.rendererCurrent = false
        await model.selectLines(.init(startLine: 1, endLine: 1))
        XCTAssertNil(model.composer)
        XCTAssertThrowsError(try model.document())
        model.rendererCurrent = true
        XCTAssertNoThrow(try model.document())
    }

    /// Peer r7 R-13, exactly: lines 18–19 added as one comment, the long press's tap
    /// opens line 18, then the edit menu's Comment on "café, 日本" inside line 18.
    /// It failed with ChangesetError 0 and "Can't Read This Page" instead of moving
    /// the composer to the selected line.
    func testSelectionCommentInsideALineBesideAnEarlierRangeComment() async throws {
        let (model, bytes) = try await codeFixture()
        await model.selectLines(.init(startLine: 18, endLine: 18))
        await model.selectLines(.init(startLine: 19, endLine: 19), extend: true)
        model.composerText = "Fixture exact Unicode range"; model.addComment()
        XCTAssertEqual(model.comments.map { [$0.anchor.startLine, $0.anchor.endLine] }, [[18, 19]])
        XCTAssertNil(model.failure)
        await model.selectLines(.init(startLine: 18, endLine: 18), extend: true)
        XCTAssertEqual(model.composer?.anchor.startLine, 18); XCTAssertNil(model.failure)

        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: false)
        let range = (projection.text as NSString).range(of: "café, 日本")
        XCTAssertEqual(projection.lines(range), .init(startLine: 18, endLine: 18))
        await model.selectLines(projection.lines(range))
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint, "a refused comment now hints instead of failing the page")
        XCTAssertEqual(model.composer?.anchor.startLine, 18); XCTAssertEqual(model.composer?.anchor.endLine, 18)
        XCTAssertEqual(model.composer?.anchor.quotedLines.map(\.text), [Self.codeLines[17]])
        XCTAssertEqual(model.comments.count, 1)
    }

    /// The same steps through the text view itself: its line tap and its edit menu's
    /// Comment read UIKit's UTF-16 selection, which must land on line 18.
    func testTextViewCommentOnASelectionInsideALineOpensThatLine() async throws {
        let (model, bytes) = try await codeFixture()
        await model.selectLines(.init(startLine: 18, endLine: 19))
        model.composerText = "Fixture exact Unicode range"; model.addComment()
        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: false)
        let native = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let coordinator = DocumentReviewNativeText.Coordinator()
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        native.update(view, coordinator: coordinator, tokens: DesignTokens.make(mode: .light, accent: .blue), colorScheme: .light)
        view.layoutIfNeeded()
        XCTAssertEqual(view.textStorage.string, projection.text)
        await model.selectLines(.init(startLine: 18, endLine: 18), extend: true)
        let moves = model.composerMoves
        view.selectedRange = (view.textStorage.string as NSString).range(of: "café, 日本")
        coordinator.comment()
        for _ in 0..<100 where model.composerMoves == moves && model.failure == nil && model.selectionHint == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint)
        XCTAssertEqual(model.composer?.anchor.startLine, 18); XCTAssertEqual(model.composer?.anchor.endLine, 18)
        XCTAssertEqual(model.comments.count, 1)
    }

    /// A tap below the last line of a file ending in a newline lands at its end
    /// offset; that is the last line, not one past it (the core refuses line 20 of 19).
    func testTapBelowTheLastLineCommentsOnTheLastLine() async throws {
        let (model, bytes) = try await codeFixture()
        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: false)
        XCTAssertEqual(projection.text.last, "\n")
        let end = (projection.text as NSString).length
        XCTAssertEqual(projection.lines(NSRange(location: end, length: 0)), .init(startLine: 19, endLine: 19))
        XCTAssertEqual(DocumentReviewModel.lineCount(bytes), 19)
        await model.selectLines(.init(startLine: 20, endLine: 20))
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint)
        XCTAssertEqual(model.composer?.anchor.startLine, 19); XCTAssertEqual(model.composer?.anchor.endLine, 19)
        XCTAssertEqual(DocumentReviewModel.lineCount(Data("a\nb".utf8)), 2)
        XCTAssertEqual(DocumentReviewModel.lineCount(Data()), 0)
    }

    /// The same through the text view's line tap (peer r8 R-13 follow-up): a tap on the
    /// empty line after the final newline comments on line 19, and a tap further down is
    /// on no line, so the composer stays where it is.
    func testTextViewLineTapOnTheEmptyLastLineAndBelowTheText() async throws {
        let (model, bytes) = try await codeFixture()
        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: false)
        let native = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let coordinator = DocumentReviewNativeText.Coordinator()
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 900, height: 1200)
        native.update(view, coordinator: coordinator, tokens: DesignTokens.make(mode: .light, accent: .blue), colorScheme: .light)
        view.layoutIfNeeded()
        let text = view.textStorage.string as NSString
        let lastLine = text.range(of: "print(message)")
        let lastStart = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: lastLine.location))
        let row19 = view.caretRect(for: lastStart), end = view.caretRect(for: view.endOfDocument)
        // Caret rects overshoot their line by a point or two, so compare the end caret's middle.
        XCTAssertGreaterThan(end.midY, row19.maxY, "the end of the document is on its own empty line below line 19")
        let x = row19.minX + 40
        func settle(_ moves: Int) async throws {
            for _ in 0..<100 where model.composerMoves == moves && model.failure == nil && model.selectionHint == nil { try await Task.sleep(for: .milliseconds(20)) }
        }

        var moves = model.composerMoves
        coordinator.lineTap(at: CGPoint(x: x, y: end.midY))
        try await settle(moves)
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint)
        XCTAssertEqual(model.composer?.anchor.startLine, 19); XCTAssertEqual(model.composer?.anchor.endLine, 19)

        await model.selectLines(.init(startLine: 17, endLine: 17))
        XCTAssertEqual(model.composer?.anchor.startLine, 17)
        moves = model.composerMoves
        coordinator.lineTap(at: CGPoint(x: x, y: end.maxY + 40))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.composerMoves, moves, "a tap below the text moves no comment")
        XCTAssertEqual(model.composer?.anchor.startLine, 17); XCTAssertEqual(model.composer?.anchor.endLine, 17)
        XCTAssertNil(model.failure); XCTAssertNil(model.selectionHint)
    }

    private static let codeLines = [
        "import Foundation", "", "/// A fixture source file for line comments in the text viewer.", "struct AttemptCounter {",
        "    var failures = 0", "    var windowStart = Date.distantPast", "",
        "    mutating func record(failure: Bool, now: Date) -> Bool {", "        if now.timeIntervalSince(windowStart) > 15 * 60 {",
        "            failures = 0", "            windowStart = now", "        }", "        failures = failure ? failures + 1 : 0",
        "        return failures >= 10", "    }", "}", "",
        "let message = \"Line comments should quote this exact line, including non-ASCII: café, 日本\"", "print(message)",
    ]
    private func codeFixture() async throws -> (DocumentReviewModel, Data) {
        let bytes = Data((Self.codeLines.joined(separator: "\n") + "\n").utf8)
        let fresh = try snapshot(bytes, hostPath: "/home/fixture/text/code.swift")
        let host = ReviewTestHost()
        let model = try DocumentReviewModel(hostID: "host", identity: fresh.identity, execute: { try await host.execute($0, stdin: $1, maximum: $2) })
        model.enabled = true; try await model.reload(fresh)
        model.connectionChanged(true); await model.waitForSavedLoad()
        return (model, bytes)
    }

    func testUTF16SelectionBecomesExactUTF8AnchorWithParserSourceRanges() async throws {
        let bytes = Data("# Plan\n\nA **🙂 café** and café.\n\n| key | value |\n| --- | --- |\n| a | yes |\n".utf8)
        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: true)
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes("/plan.md"), kind: .markdown, contents: bytes)
        let model = try DocumentReviewModel(hostID: "host", identity: identity, execute: { _, _, _ in throw DocumentReviewError.unavailable })
        model.enabled = true
        try await model.reload(.init(identity: identity, contents: bytes, blocks: projection.spans.map(\.block)))
        let range = (projection.text as NSString).range(of: "🙂 café")
        await model.select(try projection.selection(range))
        let anchor = try XCTUnwrap(model.composer?.anchor)
        XCTAssertEqual(anchor.document?.quote.text, "🙂 café")
        XCTAssertEqual(anchor.startLine, 3)
        XCTAssertEqual(anchor.document?.blocks.first?.headingPath, ["Plan"])
        XCTAssertEqual(projection.quotedRange(anchor), range)
        let cells = projection.spans.filter { $0.block.source?.startLine == 7 }
        XCTAssertEqual(cells.map { $0.block.text.text }, ["a", "yes"])
        XCTAssertTrue(projection.runs.contains { $0.bold })
    }

    func testCrossParagraphAndTableCellSelectionsKeepEveryTouchedSourceRange() throws {
        let bytes = Data("# Plan\n\nfirst paragraph\n\nsecond paragraph\n\n| a | b |\n| - | - |\n| c | d |\n".utf8)
        let p = try DocumentReviewTextProjection.make(contents: bytes, markdown: true)
        let first = try XCTUnwrap(p.spans.first { $0.block.text.text == "first paragraph" })
        let last = try XCTUnwrap(p.spans.last)
        let selection = try p.selection(NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location))
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes("/plan.md"), kind: .markdown, contents: bytes)
        let anchor = try DocumentReviewAnchoring.selection(document: identity, blocks: p.spans.map(\.block), selection: selection, contents: bytes)
        XCTAssertEqual(anchor.startLine, 3); XCTAssertEqual(anchor.endLine, 9)
        XCTAssertEqual(anchor.document?.quote.text, "first paragraph second paragraph a b c d")
    }

    func testInlineImagesAndLinksRetainTheirReadingPositionAndWholeMarkTargets() throws {
        let p = try DocumentReviewTextProjection.make(contents: Data("before ![flow](flow.png) after [details](next.md)\n".utf8), markdown: true)
        XCTAssertEqual(p.text, "before \u{fffc} after details")
        XCTAssertEqual(p.marks.map { $0.element.tag }, ["img", "a"])
        XCTAssertEqual(p.marks.first?.range.location, 7)
        XCTAssertTrue(p.runs.contains { $0.link == "next.md" })
        XCTAssertEqual(p.spans.map { $0.block.text.text }, ["before ", " after details"])
    }

    func testPageGateRequiresExplicitGestureFrameOriginModeGenerationAndOneUse() throws {
        var gate = DocumentReviewPageGate()
        XCTAssertNil(gate.begin(.selection, enabled: true, marking: false, gesture: false))
        XCTAssertNil(gate.begin(.element, enabled: true, marking: false, gesture: true))
        let request = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: false, gesture: true))
        let bytes = try pageMessage(request.id)
        XCTAssertThrowsError(try gate.consume(bytes, request: request, mainFrame: false, ownOrigin: true, enabled: true, marking: false))
        XCTAssertThrowsError(try gate.consume(bytes, request: request, mainFrame: true, ownOrigin: false, enabled: true, marking: false))
        XCTAssertThrowsError(try gate.consume(bytes, request: request, mainFrame: true, ownOrigin: true, enabled: false, marking: false))
        let message = try gate.consume(bytes, request: request, mainFrame: true, ownOrigin: true, enabled: true, marking: false)
        XCTAssertEqual(message.quote, "hello")
        XCTAssertThrowsError(try gate.consume(bytes, request: request, mainFrame: true, ownOrigin: true, enabled: true, marking: false))
        let stale = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: false, gesture: true))
        gate.invalidate()
        XCTAssertThrowsError(try gate.consume(try pageMessage(stale.id), request: stale, mainFrame: true, ownOrigin: true, enabled: true, marking: false))
    }

    func testNoTargetFinishesOnlyAnElementRequestAndAllowsTheNextObservation() throws {
        var gate = DocumentReviewPageGate()
        let empty = try XCTUnwrap(gate.begin(.element, enabled: true, marking: true, gesture: true))
        let bytes = try JSONEncoder().encode(ReviewPageMessage(type: "noTarget", requestID: empty.id))
        XCTAssertEqual(try gate.consume(bytes, request: empty, mainFrame: true, ownOrigin: true, enabled: true, marking: true).type, "noTarget")
        XCTAssertNil(gate.pending)
        XCTAssertThrowsError(try gate.consume(bytes, request: empty, mainFrame: true, ownOrigin: true, enabled: true, marking: true))
        let next = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: true, gesture: true))
        XCTAssertThrowsError(try DocumentReviewPageGate.decode(bytes, request: next))
        let wrongType = try JSONEncoder().encode(ReviewPageMessage(type: "noTarget", requestID: next.id))
        XCTAssertThrowsError(try DocumentReviewPageGate.decode(wrongType, request: next))
        XCTAssertEqual(try gate.consume(pageMessage(next.id), request: next, mainFrame: true, ownOrigin: true, enabled: true, marking: true).quote, "hello")
        XCTAssertFalse(gate.isCurrent(empty))
        let older = try XCTUnwrap(gate.begin(.element, enabled: true, marking: true, gesture: true))
        let latest = try XCTUnwrap(gate.begin(.element, enabled: true, marking: true, gesture: true))
        let stale = try JSONEncoder().encode(ReviewPageMessage(type: "noTarget", requestID: older.id))
        XCTAssertThrowsError(try gate.consume(stale, request: older, mainFrame: true, ownOrigin: true, enabled: true, marking: true))
        XCTAssertEqual(gate.pending, latest)
        let latestBytes = try JSONEncoder().encode(ReviewPageMessage(type: "noTarget", requestID: latest.id))
        XCTAssertEqual(try gate.consume(latestBytes, request: latest, mainFrame: true, ownOrigin: true, enabled: true, marking: true).type, "noTarget")
        XCTAssertNil(gate.pending)
    }

    func testNoTargetKeepsComposerAndIgnoresMalformedSecondObservation() async throws {
        let model = try DocumentReviewHarness.make(scene: "composer", kind: "html").model
        model.reviewAvailable = true; model.commentMode = true
        // A page's marking shield takes every touch, so pages start in text
        // selection and mark elements only on request.
        XCTAssertFalse(model.marking); XCTAssertTrue(model.marksOnRequest)
        XCTAssertNil(model.pageGate.begin(.element, enabled: model.enabled, marking: model.marking, gesture: true))
        model.marking = true
        let original = model.state
        let request = try XCTUnwrap(model.pageGate.begin(.element, enabled: model.enabled, marking: model.marking, gesture: true))
        let body: [String: Any] = ["version": 1, "type": "noTarget", "requestID": request.id]
        await model.receivePageObservation(body, request: request, mainFrame: true, ownOrigin: true, current: { true })
        XCTAssertNil(model.pageGate.pending)
        XCTAssertEqual(model.state, original); XCTAssertNil(model.failure)
        // Submit the malformed duplicate unconditionally through the same handler.
        // Decoding it would set failure, so this catches a missing identity fence.
        await model.receivePageObservation([:], request: request, mainFrame: true, ownOrigin: true, current: { true })
        XCTAssertEqual(model.state, original); XCTAssertNil(model.failure)
        let next = try XCTUnwrap(model.pageGate.begin(.element, enabled: model.enabled, marking: model.marking, gesture: true))
        let nextBody: [String: Any] = ["version": 1, "type": "noTarget", "requestID": next.id]
        await model.receivePageObservation(nextBody, request: next, mainFrame: true, ownOrigin: true, current: { false })
        XCTAssertEqual(model.pageGate.pending, next, "inactive/navigated pages cannot consume a request")
        await model.receivePageObservation(nextBody, request: next, mainFrame: true, ownOrigin: true, current: { true })
        XCTAssertNil(model.pageGate.pending)
        XCTAssertEqual(model.state, original); XCTAssertNil(model.failure)
        XCTAssertTrue(model.marking, "a tap on no element keeps the request armed")
        let selection = try XCTUnwrap(model.pageGate.begin(.selection, enabled: model.enabled, marking: model.marking, gesture: true))
        let selected = ReviewPageMessage(type: "selection", requestID: selection.id,
            blocks: [.init(id: "fixture", text: ReviewBytes("Count attempts per account."))],
            selection: .init(start: .init(blockID: "fixture", offset: 0), end: .init(blockID: "fixture", offset: 14)), quote: "Count attempts")
        let selectedBody = try JSONSerialization.jsonObject(with: JSONEncoder().encode(selected))
        await model.receivePageObservation(selectedBody, request: selection, mainFrame: true, ownOrigin: true, current: { true })
        XCTAssertNil(model.failure); XCTAssertNil(model.pageGate.pending)
        XCTAssertEqual(model.composer?.id, original.composer?.id)
        XCTAssertEqual(model.composerText, original.composer?.text)
        XCTAssertEqual(model.composer?.anchor.document?.quote.text, "Count attempts")
    }

    func testPageGateRejectsForgedNotesAndWrongMessageType() throws {
        var gate = DocumentReviewPageGate()
        let request = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: true, gesture: true))
        var object = try JSONSerialization.jsonObject(with: pageMessage(request.id)) as! [String: Any]
        object["comment"] = "a page cannot open a composer with its own note"
        XCTAssertThrowsError(try gate.consume(JSONSerialization.data(withJSONObject: object), request: request, mainFrame: true, ownOrigin: true, enabled: true, marking: true))
        let elementRequest = try XCTUnwrap(gate.begin(.element, enabled: true, marking: true, gesture: true))
        XCTAssertThrowsError(try gate.consume(try pageMessage(elementRequest.id), request: elementRequest, mainFrame: true, ownOrigin: true, enabled: true, marking: true))
    }

    func testReloadReanchorsEmptyComposerAndRetainsMissingCommentsAtomically() async throws {
        let model = try await fixture()
        await model.selectLines(.init(startLine: 2, endLine: 2))
        let moved = Data("zero\none\ntwo\nthree\n".utf8)
        try await model.reload(snapshot(moved))
        XCTAssertEqual(model.composer?.anchor.startLine, 3)
        model.composerText = "keep two"; model.addComment()
        let removed = Data("zero\none\nthree\n".utf8)
        try await model.reload(snapshot(removed))
        XCTAssertEqual(model.comments.first?.placement, "noLongerOnPage")
        XCTAssertEqual(model.comments.first?.anchor.document?.quote.text, "two\n")
        let kept = model.state, before = model.snapshot?.identity
        var invalid = try snapshot(Data("bad\n".utf8)); invalid.identity.revision = before!.revision
        do { try await model.reload(invalid); XCTFail("mixed revision accepted") } catch { }
        XCTAssertEqual(model.state, kept); XCTAssertEqual(model.snapshot?.identity, before)
        try await model.reload(snapshot(moved))
        XCTAssertEqual(model.comments.first?.placement, "onPage")
    }

    func testKeyboardLayoutReloadOfIdenticalDocumentKeepsComposerAndGeneration() async throws {
        let model = try await fixture()
        await model.selectLines(.init(startLine: 2, endLine: 2)); model.composerText = "half typed"
        let generation = model.generation, composer = model.composer
        try await model.reload(snapshot(Data("one\ntwo\nthree\n".utf8)))
        XCTAssertEqual(model.generation, generation); XCTAssertEqual(model.composer, composer)
        XCTAssertNil(model.failure)
    }

    func testReloadDoesNotPublishAfterSourceBecomesInactive() async throws {
        let model = try await fixture()
        let previous = model.snapshot?.identity
        let generation = model.generation
        var checks = 0
        do {
            try await model.reload(snapshot(Data("changed\n".utf8)), current: { checks += 1; return checks == 1 })
            XCTFail("published after losing the renderer")
        } catch is CancellationError { }
        XCTAssertEqual(model.snapshot?.identity, previous)
        XCTAssertEqual(model.generation, generation)
    }

    func testReloadKeepsComposerTextEditedDuringReanchoring() async throws {
        let model = try await fixture()
        await model.selectLines(.init(startLine: 2, endLine: 2))
        model.composerText = "first"
        var checks = 0
        try await model.reload(snapshot(Data("zero\none\ntwo\nthree\n".utf8)), current: {
            checks += 1
            if checks == 2 { model.composerText = "latest text" }
            return true
        })
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(model.composer?.anchor.startLine, 3)
        XCTAssertEqual(model.composerText, "latest text")
    }

    func testRetiredDocumentFlushesDraftBeforeReplacementRestores() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drafts.json")
        let model = try await fixture(url: url)
        await model.selectLines(.init(startLine: 1, endLine: 1))
        model.composerText = "just typed"
        let retired = model.retire()
        model.composerText = "stale editor event"
        let replacement = try DocumentReviewModel(hostID: model.hostID, identity: model.resource, persistenceURL: url,
            restoreAfter: retired, execute: { _, _, _ in throw DocumentReviewError.unavailable })
        await replacement.restore()
        XCTAssertEqual(replacement.composerText, "just typed")
    }

    func testComposerRejectsOversizeUTF8PasteAndRestoresLastAcceptedText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drafts.json")
        let model = try await fixture(url: url)
        await model.selectLines(.init(startLine: 1, endLine: 1))
        let valid = String(repeating: "🙂", count: DocumentReviewLimits.quoteBytes / 4)
        model.composerText = valid
        model.composerText = valid + "🙂"
        XCTAssertTrue(model.composerTextTooLong)
        XCTAssertEqual(model.composerText, valid)
        model.addComment()
        XCTAssertNotNil(model.composer)
        try await model.persistNow()
        let replacement = try DocumentReviewModel(hostID: model.hostID, identity: model.resource, persistenceURL: url,
            execute: { _, _, _ in throw DocumentReviewError.unavailable })
        await replacement.restore()
        XCTAssertEqual(replacement.composerText, valid)
        XCTAssertFalse(replacement.composerTextTooLong)
    }

    func testDeviceCopyRoundTripThroughArtifactsStoreWithoutAConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = UUID(), request = ArtifactOpenRequest(hostID: host, target: .file(path: "/rollout.txt"), origin: .files)
        let first = ArtifactsStore(stateFile: ArtifactsStateFile(directory: root))
        first.syncHosts([.init(id: host, label: "fixture")])
        let id = try XCTUnwrap(first.open(request)), model = try XCTUnwrap(first.documentReview(id))
        model.enabled = true; try await model.reload(snapshot(Data("one\ntwo\nthree\n".utf8), hostPath: "/rollout.txt"))
        await model.selectLines(.init(startLine: 2, endLine: 2)); model.composerText = "persisted"; model.addComment()
        model.summary = "overall"
        await model.selectLines(.init(startLine: 3, endLine: 3)); model.composerText = "half typed"
        try await model.persistNow(); first.flush()
        let second = ArtifactsStore(stateFile: ArtifactsStateFile(directory: root))
        let restoredID = try XCTUnwrap(second.state.tabs.first?.id)
        let restored = try XCTUnwrap(second.documentReview(restoredID))
        await restored.restore()
        XCTAssertEqual(restored.state, model.state)
        XCTAssertEqual(restored.comments.first?.text, "persisted")
        XCTAssertEqual(restored.composerText, "half typed")
        XCTAssertEqual(restored.savedStatus, .notLoaded)
        XCTAssertEqual(restored.summary, "") // the saved note belongs only to the host
        let other = try DocumentReviewModel(hostID: "other", identity: model.resource, execute: { _, _, _ in throw DocumentReviewError.unavailable })
        XCTAssertNotEqual(other.key, model.key)
    }

    func testRestartWithModeOffFlushAndModeTogglesKeepExactDeviceDrafts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("review.json")
        let first = try await fixture(url: url)
        await addNote(first, line: 1, text: "saved on device")
        await first.selectLines(.init(startLine: 3, endLine: 3)); first.composerText = "unfinished"
        try await first.persistNow()
        let expected = first.state, disk = try Data(contentsOf: url)
        let restored = try DocumentReviewModel(hostID: first.hostID, identity: first.resource, persistenceURL: url,
            execute: { _, _, _ in throw DocumentReviewError.unavailable })
        await restored.restore()
        XCTAssertFalse(restored.commentMode); XCTAssertFalse(restored.enabled)
        XCTAssertEqual(restored.state, expected); XCTAssertEqual(restored.comments, expected.comments)
        restored.reviewAvailable = true
        for active in [false, true, false, true, false] {
            restored.commentMode = active
            try await restored.persistNow()
            XCTAssertEqual(restored.state, expected); XCTAssertEqual(restored.composer, expected.composer)
            XCTAssertEqual(restored.comments, expected.comments); XCTAssertEqual(restored.draftCount, expected.comments.count)
            XCTAssertEqual(try Data(contentsOf: url), disk)
            let decoded = try DocumentReviewCodec.decodeDrafts(Data(contentsOf: url), host: first.hostID, document: first.resource)
            XCTAssertEqual(decoded, expected)
        }
    }

    func testModeOffCanCopyTheFullCumulativeReviewAndKeepsUnfinishedComposer() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "host comment")
        try await model.deliver(try model.document(), recipientID: nil, enqueue: nil, copy: { _ in })
        await addNote(model, line: 2, text: "device comment")
        await model.selectLines(.init(startLine: 3, endLine: 3)); model.composerText = "unfinished"
        let composer = model.composer, comments = model.comments
        model.reviewAvailable = true; model.commentMode = true; model.commentMode = false
        XCTAssertEqual(model.comments, comments); XCTAssertEqual(model.composer, composer)
        model.showList = true
        let document = try model.document()
        XCTAssertEqual(document.comments.count, 2)
        try await model.deliver(document, recipientID: nil, enqueue: nil, copy: { _ in })
        XCTAssertEqual(model.comments.count, 2); XCTAssertEqual(model.draftCount, 0)
        XCTAssertEqual(model.composer, composer); XCTAssertFalse(model.commentMode)
    }

    func testFutureDeviceBlobIsRetainedAndCannotBeOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("review.json"), bytes = Data("{\"version\":99,\"kind\":\"future\"}".utf8)
        try bytes.write(to: url)
        let identity = try snapshot(Data("one\n".utf8)).identity
        let file = DocumentReviewFile(url: url)
        do { _ = try await file.load(host: "host", identity: identity); XCTFail("future blob accepted") } catch { }
        do { try await file.save(.init(host: "host", document: identity), revision: 1); XCTFail("future blob replaced") } catch { }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testLoadSchedulesOnlyForExistingRoutesAndFailureKeepsPreviousHostState() async throws {
        let host = ReviewTestHost()
        let fresh = try snapshot(Data("one\ntwo\nthree\n".utf8))
        let model = try DocumentReviewModel(hostID: "host", identity: fresh.identity, execute: { try await host.execute($0, stdin: $1, maximum: $2) })
        model.enabled = true; try await model.reload(fresh)
        await model.selectLines(.init(startLine: 1, endLine: 1)); model.composerText = "offline"; model.addComment()
        model.scheduleLoad(); await model.waitForSavedLoad()
        let offlineReads = await host.reads
        XCTAssertEqual(offlineReads, 0); XCTAssertEqual(model.savedStatus, .notLoaded)
        XCTAssertThrowsError(try model.document())
        model.connectionChanged(true); await model.waitForSavedLoad()
        let openedReads = await host.reads
        XCTAssertEqual(openedReads, 1); XCTAssertEqual(model.savedStatus, .none)
        model.connectionChanged(false); XCTAssertTrue(model.showsConnectionHint)
        model.connectionChanged(true); await model.waitForSavedLoad()
        try await model.deliver(try model.document(), recipientID: nil, enqueue: nil, copy: { _ in })
        let prior = model.saved
        await host.setLoadFailure(true)
        model.connectionChanged(false); model.connectionChanged(true); await model.waitForSavedLoad()
        XCTAssertEqual(model.saved, prior); XCTAssertNotNil(model.loadFailure)
        XCTAssertEqual(model.comments.count, 1); XCTAssertEqual(model.draftCount, 0)
        let snapshotReads = await host.snapshots
        XCTAssertEqual(snapshotReads, 0, "opening and reconnecting never fetch comparison bytes")
        await model.openComparison()
        let comparisonReads = await host.snapshots
        XCTAssertEqual(comparisonReads, 1); XCTAssertEqual(model.baseline, fresh.contents)
    }

    func testInitialConsumersModeAndRefreshShareOneSavedLoad() async throws {
        let fresh = try snapshot(Data("one\ntwo\nthree\n".utf8)), pending = ReviewLoadBarrier()
        let model = try DocumentReviewModel(hostID: "host", identity: fresh.identity,
            execute: { _, _, _ in await pending.read() })
        model.connectionChanged(true); model.reviewAvailable = true
        await pending.waitForReads(1)
        model.commentMode = true; model.reviewAvailable = true; model.scheduleLoad()
        try await model.reload(fresh)
        model.commentMode = false; model.commentMode = true
        await pending.finish(0, output: .init(stdout: Data("TDR1\0none\0".utf8)))
        await model.waitForSavedLoad()
        model.reviewAvailable = true; model.commentMode = false; model.commentMode = true
        try await model.reload(fresh); model.scheduleLoad(); await model.waitForSavedLoad()
        let reads = await pending.count
        XCTAssertEqual(reads, 1); XCTAssertEqual(model.savedStatus, .none)
    }

    func testEachCopyCarriesOnlyItsNewCommentsAndNoteWhileTheHostKeepsHistory() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "first")
        model.summary = "round one"
        var copied: String?
        try await model.deliver(try model.document(), recipientID: nil, enqueue: nil, copy: { copied = $0 })
        XCTAssertTrue(try XCTUnwrap(copied).hasPrefix("Review comments: "))
        XCTAssertTrue(try XCTUnwrap(copied).contains("/" + DocumentReviewDelivery.outgoingName + "\""))
        let firstSent = await host.lastSent
        var sent = try XCTUnwrap(firstSent)
        XCTAssertEqual(sent.comments.map(\.text), ["first"]); XCTAssertEqual(sent.summary, "round one")
        XCTAssertEqual(model.draftCount, 0); XCTAssertNotNil(model.comments.first?.firstSavedAt)
        // Sent comments leave this review: no number, no pin, folded under Earlier Comments.
        XCTAssertTrue(model.orderedComments.isEmpty); XCTAssertEqual(model.earlierComments.map(\.text), ["first"])
        XCTAssertEqual(model.summary, "", "the next review starts without the last one's note")
        XCTAssertTrue(model.nothingToSend)
        let firstTime = model.comments.first?.firstSavedAt
        await addNote(model, line: 2, text: "second")
        XCTAssertFalse(model.nothingToSend)
        XCTAssertEqual(model.comments.count, 2); XCTAssertEqual(model.draftCount, 1)
        XCTAssertEqual(model.orderedComments.map(\.text), ["second"]); XCTAssertEqual(model.number(model.orderedComments[0]), 1)
        let cumulative = try model.document()
        XCTAssertEqual(cumulative.comments.count, 2)
        XCTAssertEqual(cumulative.comments.first { $0.text == "first" }?.firstSavedAt, firstTime)
        XCTAssertNil(cumulative.summary)
        let preview = try DocumentReviewCodec.readablePreview(cumulative)
        // Comment text is a line of its own ("first saved" heads every comment).
        let lines = preview.split(separator: "\n").map(String.init)
        XCTAssertFalse(lines.contains("first")); XCTAssertTrue(lines.contains("second")); XCTAssertTrue(preview.contains("Quote: two"))
        try await model.deliver(cumulative, recipientID: nil, enqueue: nil, copy: { _ in })
        let secondSent = await host.lastSent
        sent = try XCTUnwrap(secondSent)
        XCTAssertEqual(sent.comments.map(\.text), ["second"]); XCTAssertNil(sent.summary)
        XCTAssertEqual(model.saved?.review.comments.count, 2, "the host keeps every comment")
        XCTAssertEqual(model.draftCount, 0); XCTAssertEqual(model.comments.count, 2); XCTAssertEqual(model.earlierComments.count, 2)
    }

    func testWriteFailureAndPositiveNoWriteRefusalKeepDraftsWithoutRecoveryRecord() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "note")
        await host.setWriteFailure(true)
        do { try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, _ in XCTFail("sent after failed write") }, copy: { _ in XCTFail("copied") }); XCTFail("write accepted") } catch { }
        XCTAssertEqual(model.draftCount, 1); XCTAssertNil(model.pendingDelivery)
        await host.setWriteFailure(false)
        do { try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, _ in throw DocumentReviewError.notWritten }, copy: { _ in }); XCTFail("refusal accepted") } catch DocumentReviewError.notWritten { }
        XCTAssertNil(model.pendingDelivery); XCTAssertEqual(model.draftCount, 1)
    }

    /// The host copy lands before the pointer is typed. When the agent's
    /// terminal refuses the pointer, the sheet's next attempt must not reuse
    /// the shown save time: the core refuses a save no later than the last.
    func testRefusedHandOffNamesItsCauseAndARepreparedRetrySends() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "note")
        model.summary = "overall"
        let shown = try model.document(recipient: "lead")
        do {
            try await model.deliver(shown, recipientID: "lead-id", enqueue: { _, _ in throw DocumentReviewError.notSent(.terminalDraft) }, copy: { _ in })
            XCTFail("refusal accepted")
        } catch let error as DocumentReviewError {
            XCTAssertTrue(error.isNotWritten)
            XCTAssertTrue(DocumentReviewError.message(for: error).contains("unsent text"))
        }
        XCTAssertNil(model.pendingDelivery); XCTAssertEqual(model.draftCount, 1)
        XCTAssertEqual(model.saved?.review.savedAt, shown.savedAt, "the host copy was written")
        XCTAssertThrowsError(try DocumentReviewCodec.prepareSave(drafts: model.state, saved: model.displaySaved,
            status: model.savedStatus, savedAt: shown.savedAt, recipient: "lead"), "reusing the shown time is refused")
        XCTAssertEqual(DocumentReviewError.message(for: ChangesetError.invalidArgument), "The review could not be saved; try again")
        // The host holds the comment, but the agent never got it: it stays this review's draft.
        XCTAssertEqual(model.orderedComments.map(\.text), ["note"]); XCTAssertTrue(model.earlierComments.isEmpty)
        XCTAssertEqual(model.summary, "overall", "a refused hand-off keeps its note with its drafts")
        let retry = try model.document(recipient: "lead")
        XCTAssertEqual(retry.summary, "overall")
        XCTAssertGreaterThan(retry.savedAt, shown.savedAt)
        XCTAssertEqual(retry.comments.first?.firstSavedAt, retry.savedAt)
        var sent: String?
        try await model.deliver(retry, recipientID: "lead-id", enqueue: { pointer, _ in sent = pointer }, copy: { _ in })
        XCTAssertTrue(try XCTUnwrap(sent).hasPrefix("Review comments: "))
        let lastSent = await host.lastSent
        let resent = try XCTUnwrap(lastSent)
        XCTAssertEqual(resent.comments.map(\.text), ["note"], "the unconfirmed comment goes to the agent again")
        XCTAssertEqual(resent.summary, "overall")
        XCTAssertEqual(model.draftCount, 0); XCTAssertNil(model.pendingDelivery)
        XCTAssertEqual(model.summary, "", "the next review starts without a note")
    }

    /// "It Arrived" settles the note that went out; a note typed since then is the next review's.
    func testItArrivedClearsOnlyTheNoteThatWentOut() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        model.reviewAvailable = true
        for (round, edited) in [(1, true), (2, false)] {
            await addNote(model, line: 1, text: "comment \(round)")
            model.summary = "note \(round)"
            do {
                try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id",
                    enqueue: { _, _ in throw DocumentReviewError.uncertainDelivery }, copy: { _ in })
                XCTFail("uncertainty accepted")
            } catch DocumentReviewError.uncertainDelivery { }
            XCTAssertEqual(model.summary, "note \(round)", "an uncertain hand-off keeps its note")
            if edited { model.summary = "typed later" }
            await model.deliveryArrived()
            XCTAssertNil(model.pendingDelivery); XCTAssertEqual(model.draftCount, 0)
            XCTAssertEqual(model.summary, edited ? "typed later" : "", "round \(round)")
            if edited { model.summary = "" }
        }
    }

    func testPendingDeliveryPersistsBeforeSubmissionAndRestartItArrivedClearsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drafts.json"), host = ReviewTestHost()
        let model = try await fixture(host: host, url: url)
        await addNote(model, line: 1, text: "keep on uncertainty")
        do {
            try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, deliveryID in
                let file = DocumentReviewFile(url: url)
                let journal = try await file.loadDelivery()
                XCTAssertEqual(journal?.deliveryID, deliveryID)
                throw DocumentReviewError.uncertainDelivery
            }, copy: { _ in })
            XCTFail("uncertainty accepted")
        } catch DocumentReviewError.uncertainDelivery { }
        let pending = try XCTUnwrap(model.pendingDelivery)
        let reopened = try DocumentReviewModel(hostID: "host", identity: model.resource, persistenceURL: url, execute: { _, _, _ in XCTFail("restart must not dial or resend"); throw DocumentReviewError.unavailable })
        await reopened.restore(); XCTAssertEqual(reopened.pendingDelivery, pending); XCTAssertEqual(reopened.draftCount, 1)
        await reopened.deliveryArrived(); XCTAssertEqual(reopened.pendingDelivery, pending, "Agent Center off preserves the record")
        reopened.reviewAvailable = true
        XCTAssertFalse(reopened.commentMode); XCTAssertFalse(reopened.enabled)
        await reopened.deliveryArrived()
        XCTAssertNil(reopened.pendingDelivery); XCTAssertEqual(reopened.draftCount, 0)
        let file = DocumentReviewFile(url: url), journal = try await file.loadDelivery()
        XCTAssertNil(journal)
    }

    func testRestoredAcceptanceSettlesWithoutEnqueueingAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drafts.json")
        let model = try await fixture(url: url)
        await addNote(model, line: 1, text: "note")
        let outgoingID = UUID(), file = DocumentReviewFile(url: url)
        do {
            try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, deliveryID in
                try await model.recordOutgoing(deliveryID: deliveryID, outgoingID: outgoingID)
                let journal = try await file.loadDelivery()
                XCTAssertEqual(journal?.outgoingID, outgoingID)
                throw DocumentReviewError.uncertainDelivery
            }, copy: { _ in })
            XCTFail("uncertainty accepted")
        } catch DocumentReviewError.uncertainDelivery { }

        do {
            try await model.sendAgain { _, _ in XCTFail("uncertain lease enqueued again") }
            XCTFail("settled without receipt evidence")
        } catch DocumentReviewError.uncertainDelivery { }
        var journal = try XCTUnwrap(model.pendingDelivery)
        journal.accepted = true // Simulate interruption between acceptance and draft cleanup.
        try await file.saveDelivery(journal)
        let replacement = try DocumentReviewModel(hostID: model.hostID, identity: model.resource, persistenceURL: url,
            execute: { _, _, _ in throw DocumentReviewError.unavailable })
        replacement.reviewAvailable = true
        await replacement.restore()
        try await replacement.sendAgain { _, _ in XCTFail("accepted delivery enqueued again") }
        XCTAssertNil(replacement.pendingDelivery)
        XCTAssertEqual(replacement.draftCount, 0)
    }

    func testAcceptedDeliveryAndExplicitRetryUseSamePointerOnce() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "note")
        do { try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, _ in throw DocumentReviewError.uncertainDelivery }, copy: { _ in }); XCTFail("uncertainty accepted") } catch { }
        let pending = try XCTUnwrap(model.pendingDelivery), barrier = ReviewDeliveryBarrier()
        model.reviewAvailable = true; model.commentMode = false
        XCTAssertFalse(model.enabled)
        let task = Task { try await model.sendAgain { pointer, id in
            XCTAssertEqual(pointer, pending.pointer); XCTAssertEqual(id, pending.deliveryID)
            await barrier.enter()
        } }
        await barrier.waitUntilEntered()
        try await model.sendAgain { _, _ in XCTFail("a second concurrent retry was submitted") }
        await barrier.release(); try await task.value
        XCTAssertNil(model.pendingDelivery); XCTAssertEqual(model.draftCount, 0)
        try await model.sendAgain { _, _ in XCTFail("accepted retry was submitted twice") }
        model.commentMode = true
        await addNote(model, line: 2, text: "another")
        XCTAssertEqual(model.draftCount, 1)
        model.commentMode = false
        try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, _ in }, copy: { _ in })
        XCTAssertNil(model.pendingDelivery); XCTAssertEqual(model.draftCount, 0)
    }

    func testStaleSaveReloadsAndNextPreparationIncludesConcurrentComments() async throws {
        let host = ReviewTestHost(), model = try await fixture(host: host)
        await addNote(model, line: 1, text: "my draft")
        var concurrentDrafts = model.state
        concurrentDrafts.comments[0].id = "other-device"; concurrentDrafts.comments[0].text = "other device"
        let concurrent = try DocumentReviewCodec.prepareSave(drafts: concurrentDrafts, status: .none, savedAt: "2099-01-01T10:12:00.000Z")
        await host.staleNextWrite(concurrent, contents: try XCTUnwrap(model.snapshot?.contents))
        do { try await model.deliver(try model.document(), recipientID: nil, enqueue: nil, copy: { _ in XCTFail("stale copy") }); XCTFail("stale accepted") } catch { }
        let staleReads = await host.reads
        XCTAssertEqual(staleReads, 2, "one initial load and one stale-base reload")
        XCTAssertEqual(model.draftCount, 1); XCTAssertEqual(model.comments.count, 2)
        XCTAssertNotNil(model.failure); XCTAssertFalse(model.showSend)
        // The conflict's line explains it; the reloaded page is not unreadable, and
        // the bar leads back to Send.
        XCTAssertEqual(model.chromeProblem, .conflict)
        let retry = try model.document()
        XCTAssertEqual(Set(retry.comments.map(\.id)), Set(["other-device", model.state.comments[0].id]))
        XCTAssertGreaterThan(retry.savedAt, concurrent.savedAt)
        try await model.deliver(retry, recipientID: nil, enqueue: nil, copy: { _ in })
        XCTAssertEqual(model.comments.count, 2); XCTAssertEqual(model.draftCount, 0)
        // A successful retry clears the conflict: no error line, no "Review needs attention".
        XCTAssertNil(model.failure); XCTAssertNil(model.chromeProblem)
        XCTAssertFalse(model.commentModeValue.contains("Review needs attention"))
    }

    func testAuthorizedPageObservationExpiresOnInvalidateOrNewerRequest() throws {
        var gate = DocumentReviewPageGate()
        let first = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: false, gesture: true))
        try gate.authorize(request: first, mainFrame: true, ownOrigin: true, enabled: true, marking: false)
        XCTAssertTrue(gate.isCurrent(first))
        let newer = try XCTUnwrap(gate.begin(.selection, enabled: true, marking: false, gesture: true))
        XCTAssertFalse(gate.isCurrent(first)); XCTAssertTrue(gate.isCurrent(newer))
        try gate.authorize(request: newer, mainFrame: true, ownOrigin: true, enabled: true, marking: false)
        gate.invalidate(); XCTAssertFalse(gate.isCurrent(newer))
    }

    func testAdmissionNoWriteClearsAttemptAndAllowsSameDeliveryIdentity() async throws {
        let presentation = AgentCenterV2Fixture.makeModel(scene: .primary)
        let id = try XCTUnwrap(presentation.selectedThread?.summary.id), deliveryID = UUID()
        var calls = 0
        presentation.onAction = { action in
            guard case .send(let request) = action else { return }
            calls += 1
            presentation.refuseReviewBeforeWrite(request, error: .staleBinding)
            presentation.finishSend(request)
        }
        for _ in 0..<2 {
            do { try await presentation.submitDocumentReview("Review comments: fixture", to: id, deliveryID: deliveryID); XCTFail("no-write accepted") }
            catch let error as DocumentReviewError {
                // The refusal keeps its cause, so the sheet can say why nothing was typed.
                guard case .notSent(.staleBinding) = error else { return XCTFail("unexpected \(error)") }
                XCTAssertTrue(error.isNotWritten)
                XCTAssertTrue(DocumentReviewError.message(for: error).contains("terminal changed"))
            }
        }
        XCTAssertEqual(calls, 2)
    }

    func testOrdinaryChangesetFailureRetainsItsUnconfirmedDeliveryWarning() async throws {
        let presentation = AgentCenterV2Fixture.makeModel(scene: .primary)
        let id = try XCTUnwrap(presentation.selectedThread?.summary.id)
        presentation.onAction = { action in
            guard case .send(let request) = action else { return }
            presentation.completeChangesetSend(request, result: .failure(.unavailable)); presentation.finishSend(request)
        }
        do { try await presentation.submitChangesetReview("Review comments: fixture", to: id); XCTFail("failure accepted") }
        catch {
            XCTAssertFalse(error is DocumentReviewError)
            XCTAssertEqual(error.localizedDescription, String(localized: "The agent did not confirm this review; check its queue before retrying"))
        }
    }

    func testUncertainAttemptStaysPendingUntilExplicitRetry() async throws {
        let presentation = AgentCenterV2Fixture.makeModel(scene: .primary)
        let id = try XCTUnwrap(presentation.selectedThread?.summary.id), deliveryID = UUID()
        var calls = 0
        presentation.onAction = { action in
            guard case .send(let request) = action else { return }
            calls += 1
            presentation.completeChangesetSend(request, result: .failure(.unavailable))
            presentation.finishSend(request)
        }
        for _ in 0..<2 {
            do { try await presentation.submitDocumentReview("Review comments: fixture", to: id, deliveryID: deliveryID); XCTFail("uncertain accepted") }
            catch DocumentReviewError.uncertainDelivery { }
        }
        XCTAssertEqual(calls, 1)
        presentation.onAction = { action in
            guard case .send(let request) = action else { return }
            calls += 1; presentation.completeChangesetSend(request, result: .success(())); presentation.finishSend(request)
        }
        try await presentation.submitDocumentReview("Review comments: fixture", to: id, deliveryID: deliveryID, retry: true)
        XCTAssertEqual(calls, 2)
        try await presentation.submitDocumentReview("Review comments: fixture", to: id, deliveryID: deliveryID)
        XCTAssertEqual(calls, 2)
    }

    func testLatestHostLoadWinsEvenWhenOlderLookupFinishesLast() async throws {
        let fixture = try DocumentReviewHarness.make(scene: "loaded", kind: "text")
        let fresh = try XCTUnwrap(fixture.model.snapshot), hostSaved = try XCTUnwrap(fixture.model.saved)
        let pending = ReviewLoadBarrier()
        let model = try DocumentReviewModel(hostID: "host", identity: fresh.identity, execute: { _, _, _ in await pending.read() })
        model.enabled = true; try await model.reload(fresh)
        model.connectionChanged(true); await pending.waitForReads(1)
        let second = Task { await model.loadSaved() }
        await pending.waitForReads(2)
        var frame = Data(("TDR1\0found\0" + hostSaved.bundlePath + "\0").utf8); frame.append(try hostSaved.review.json())
        await pending.finish(1, output: .init(stdout: frame)); await second.value
        await pending.finish(0, output: .init(stdout: Data("TDR1\0none\0".utf8)))
        await model.waitForSavedLoad()
        XCTAssertEqual(model.saved, hostSaved); XCTAssertEqual(model.comments.count, 2)
        XCTAssertNil(model.loadFailure)
    }

    func testCommentModeControlsAnnotationsAndSelectionGateWhileKeepingComposer() throws {
        let model = try DocumentReviewHarness.make(scene: "composer", kind: "markdown").model
        model.reviewAvailable = true; model.commentMode = true
        XCTAssertTrue(model.enabled); XCTAssertTrue(model.marking)
        XCTAssertNotNil(model.pageGate.begin(.selection, enabled: model.enabled, marking: model.marking, gesture: true))
        let original = try XCTUnwrap(model.composer)
        model.commentMode = false
        XCTAssertFalse(model.enabled); XCTAssertFalse(model.marking); XCTAssertEqual(model.composer, original)
        XCTAssertNil(model.pageGate.begin(.selection, enabled: model.enabled, marking: model.marking, gesture: true))
        XCTAssertTrue(model.commentModeValue.contains("Off"))
        XCTAssertTrue(model.commentModeValue.contains("unsent comment"))
        model.commentMode = true
        XCTAssertTrue(model.marking); XCTAssertEqual(model.composer, original)
        model.sourceMode = true
        XCTAssertFalse(model.marking); XCTAssertTrue(model.enabled)
    }

    func testCommentModeProblemsAndAccessibilityRetainTheUnsentBadgeWhileOff() throws {
        let draft = try DocumentReviewHarness.make(scene: "drafts", kind: "text").model
        draft.reviewAvailable = true; draft.commentMode = false
        XCTAssertEqual(draft.draftCount, 1); XCTAssertNil(draft.chromeProblem)
        XCTAssertTrue(draft.commentModeValue.contains("1 unsent comment"))
        let empty = try DocumentReviewHarness.make(scene: "empty", kind: "text").model
        empty.commentMode = false
        XCTAssertEqual(empty.draftCount, 0); XCTAssertFalse(empty.hasProblem)
        XCTAssertTrue(empty.commentModeValue.contains("0 unsent comments"))
        draft.failure = "cannot read"
        XCTAssertEqual(draft.chromeProblem, .unreadable)
        XCTAssertTrue(draft.commentModeValue.contains("Review needs attention"))
        let pending = try DocumentReviewHarness.make(scene: "pending-delivery", kind: "text").model
        pending.failure = "read failure"
        XCTAssertEqual(pending.chromeProblem, .pendingDelivery)
        let changed = try DocumentReviewHarness.make(scene: "comparison", kind: "text").model
        XCTAssertEqual(changed.chromeProblem, .changed)
        let loading = try DocumentReviewHarness.make(scene: "offline", kind: "text").model
        XCTAssertEqual(loading.chromeProblem, .loading)
    }

    /// An HTML page still loading or being read shows no problem; once the
    /// read fails or nothing more is coming, it can't be read.
    func testHTMLPageBeingReadIsNotAProblemYet() throws {
        let model = try DocumentReviewHarness.make(scene: "drafts", kind: "html").model
        model.rendererCurrent = false; model.rendererReading = true; model.commentMode = true
        XCTAssertNil(model.chromeProblem)
        model.rendererReading = false
        XCTAssertEqual(model.chromeProblem, .unreadable)
        model.rendererReading = true; model.failure = "cannot read"
        XCTAssertEqual(model.chromeProblem, .unreadable)
    }

    func testCommentModeIsPerTabAndSessionOnlyAcrossReaderNavigation() {
        let session = ArtifactBrowserReadingStore()
        XCTAssertFalse(session.commentMode("a")); XCTAssertFalse(session.commentMode("b"))
        session.setCommentMode("a", true)
        _ = session.place(for: "b"); session.hide()
        XCTAssertTrue(session.commentMode("a")); XCTAssertFalse(session.commentMode("b"))
        XCTAssertFalse(ArtifactBrowserReadingStore().commentMode("a"))
    }

    func testCommentModeClearsAndRestoresNativeMarkersAndHighlights() throws {
        let model = try DocumentReviewHarness.make(scene: "drafts", kind: "markdown").model
        model.reviewAvailable = true; model.commentMode = true
        let projection = try DocumentReviewTextProjection.make(contents: XCTUnwrap(model.snapshot?.contents), markdown: true)
        let native = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let coordinator = DocumentReviewNativeText.Coordinator()
        coordinator.tap = UITapGestureRecognizer()
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        let tokens = DesignTokens.make(mode: .dark, accent: .blue)
        for active in [true, false, true] {
            model.commentMode = active
            native.update(view, coordinator: coordinator, tokens: tokens, colorScheme: .dark)
            view.layoutIfNeeded(); coordinator.laidOut(); coordinator.renderAnnotations()
            XCTAssertEqual(coordinator.buttons.isEmpty, !active)
            var highlights = 0
            view.attributedText.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: view.attributedText.length)) { value, _, _ in
                if value != nil { highlights += 1 }
            }
            XCTAssertEqual(highlights > 0, active)
            XCTAssertEqual(coordinator.tap?.isEnabled, active)
        }
    }

    func testNativeSelectionMenuOffersCommentOnlyInCommentMode() throws {
        let fixture = try DocumentReviewHarness.make(scene: "drafts", kind: "text")
        let model = fixture.model
        let projection = try DocumentReviewTextProjection.make(contents: XCTUnwrap(model.snapshot?.contents), markdown: false)
        let coordinator = DocumentReviewNativeText.Coordinator()
        coordinator.owner = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let view = DocumentReviewUITextView.textKit1()
        model.reviewAvailable = true; model.commentMode = false
        let copy = UICommand(title: "Copy", action: #selector(UIResponderStandardEditActions.copy(_:)))
        func titles(_ menu: UIMenu?) -> [String] {
            (menu?.children ?? []).flatMap { item in (item as? UIMenu).map { titles($0) } ?? [item.title] }
        }
        XCTAssertFalse(titles(coordinator.textView(view, editMenuForTextIn: NSRange(location: 0, length: 1), suggestedActions: [copy])).contains("Comment"))
        model.commentMode = true
        XCTAssertTrue(titles(coordinator.textView(view, editMenuForTextIn: NSRange(location: 0, length: 1), suggestedActions: [copy])).contains("Comment"))
    }

    func testCommentMenuPlacesCommentImmediatelyBesideSystemCopy() throws {
        let copy = UICommand(title: "Copy", action: #selector(UIResponderStandardEditActions.copy(_:)))
        let menu = DocumentReviewEditMenu.addingComment([UIMenu(options: .displayInline, children: [copy])]) { }
        let group = try XCTUnwrap(menu.children.first as? UIMenu)
        XCTAssertEqual(group.children.count, 2)
        XCTAssertTrue(group.children[0] === copy)
        XCTAssertEqual(group.children[1].title, String(localized: "Comment"))
    }

    func testTableGeometryUsesSameTextLayoutAfterAttachmentAndWidthChanges() throws {
        let projection = try DocumentReviewTextProjection.make(contents: Data(DocumentReviewHarness.plan.utf8), markdown: true)
        let table = try XCTUnwrap(projection.tables.first), image = try XCTUnwrap(projection.marks.first { $0.element.tag == "img" })
        let view = DocumentReviewUITextView.textKit1()
        view.textContainerInset = .init(top: 20, left: 34, bottom: 24, right: 28)
        let text = NSMutableAttributedString(string: projection.text, attributes: [.font: UIFont.systemFont(ofSize: 15)])
        let attachment = NSTextAttachment(); attachment.bounds = CGRect(x: 0, y: 0, width: 300, height: 80)
        text.addAttribute(.attachment, value: attachment, range: image.range)
        view.attributedText = text
        for width in [CGFloat(600), CGFloat(350), CGFloat(760)] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: 900); view.layoutIfNeeded()
            let grid = view.tableRect(table)
            let start = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: table.range.location))
            let end = try XCTUnwrap(view.position(from: start, offset: 1))
            let range = try XCTUnwrap(view.textRange(from: start, to: end))
            XCTAssertEqual(grid.minY + 2, view.firstRect(for: range).minY, accuracy: 2)
            XCTAssertGreaterThan(grid.minY, 150)
            XCTAssertEqual(grid.width, width - 62, accuracy: 0.5)
        }
    }

    func testRawLineRangeUsesUTF16IncludingEmptyAndFinalLines() {
        let view = DocumentReviewUITextView.textKit1()
        let text = "🙂a\n\nβ\n"
        let length = text.utf16.count
        // A fresh TextKit 1 view starts with no lines (its Swift defaults are assigned).
        XCTAssertNil(view.rawLineRange(startLine: 1, endLine: 1, textLength: length))
        view.rawLineStarts = DocumentReviewUITextView.lineStarts(text)
        XCTAssertEqual(view.rawLineStarts, [0, 4, 5, 7])
        XCTAssertEqual(view.rawLineRange(startLine: 1, endLine: 2, textLength: length), NSRange(location: 0, length: 4))
        XCTAssertEqual(view.rawLineRange(startLine: 2, endLine: 2, textLength: length), NSRange(location: 4, length: 0))
        XCTAssertEqual(view.rawLineRange(startLine: 3, endLine: 4, textLength: length), NSRange(location: 5, length: 2))
        XCTAssertNil(view.rawLineRange(startLine: 5, endLine: 5, textLength: length))
    }

    func testRawGutterHasOneNumberPerSourceLineWithWrappedAndEmptyLines() {
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 150, height: 800)
        view.textContainerInset = .init(top: 20, left: 34, bottom: 24, right: 28)
        let text = "one\n\nthis source line wraps across several visual rows\nlast"
        view.attributedText = NSAttributedString(string: text, attributes: [.font: UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)])
        view.rawLineStarts = DocumentReviewUITextView.lineStarts(text)
        view.layoutIfNeeded()
        let positions = view.lineNumberPositions()
        XCTAssertEqual(positions.map(\.number), [1, 2, 3, 4])
        XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy { pair in pair.0.origin.y < pair.1.origin.y })
        XCTAssertGreaterThan((positions.last?.origin.y ?? 0) - (positions.first?.origin.y ?? 0), 70)
    }

    func testOnlyRecognizedUnshippedStateAndItsSnapshotFilesAreRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("review.json"), directory = url.appendingPathExtension("snapshots")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{\"kind\":\"tessera.document-review-state\",\"version\":1}".utf8).write(to: url)
        let snapshotFile = directory.appendingPathComponent("document-old.snapshot"), unrelated = directory.appendingPathComponent("unrelated.keep")
        try Data("old".utf8).write(to: snapshotFile); try Data("keep".utf8).write(to: unrelated)
        let file = DocumentReviewFile(url: url)
        let loaded = try await file.load(host: "host", identity: snapshot(Data("one\n".utf8)).identity)
        XCTAssertNil(loaded); XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotFile.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testCorruptJournalFencesDraftWritesAndIsPreserved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("drafts.json"), corrupt = Data("broken delivery".utf8)
        try corrupt.write(to: url.appendingPathExtension("delivery"))
        let file = DocumentReviewFile(url: url)
        do { _ = try await file.loadDelivery(); XCTFail("corrupt journal accepted") } catch { }
        do { try await file.save(.init(host: "host", document: try snapshot(Data("one\n".utf8)).identity), revision: 1); XCTFail("corrupt journal did not fence writes") } catch { }
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("delivery")), corrupt)
    }

    func testWireCommandHasOnePhysicalLineForEveryLoginShellAndKeepsStatusTrailer() throws {
        let script = "(printf '%s' first\nprintf '%s' second)\n"
        let command = try DocumentReviewExecReceipt.wireCommand(script, token: "nonce")
        XCTAssertFalse(command.contains("\n")); XCTAssertFalse(command.contains("\r"))
        XCTAssertTrue(command.hasPrefix("/bin/sh -c '")); XCTAssertTrue(command.hasSuffix("'"))
        XCTAssertEqual(command.filter { $0 == "'" }.count, 2, "only the outer quotes reach the login shell")
        let trailer = "\nreview_status=$?; printf '\\000TESSERA_STATUS_nonce:%s\\000' \"$review_status\" >&2; exit \"$review_status\""
        XCTAssertEqual(command, try DocumentReviewDelivery.portableCommand(script + trailer))
    }

    func testExecStatusRequiresNativeNonceTrailerAndPreservesReceiptStdout() throws {
        let output = ChangesetExecOutput(stdout: Data("/tmp/review.json\0".utf8), stderr: Data("diagnostic\0TESSERA_STATUS_nonce:0\0".utf8))
        let result = try DocumentReviewExecReceipt.status(output, token: "nonce")
        XCTAssertEqual(result.stdout, output.stdout); XCTAssertEqual(result.stderr, Data("diagnostic".utf8)); XCTAssertEqual(result.exitCode, 0)
        XCTAssertThrowsError(try DocumentReviewExecReceipt.status(output, token: "wrong"))
        XCTAssertThrowsError(try DocumentReviewExecReceipt.status(.init(stdout: output.stdout), token: "nonce"))
    }

    /// Peer H-05: a load sends no input, so a fast host can finish and close
    /// the channel before the empty write lands. Only those closed-channel
    /// errors are tolerated, and only where the receipt above proves the run.
    func testCommandWithoutInputToleratesOnlyAChannelClosedBeforeItsWrite() {
        XCTAssertTrue(ChangesetRawExec.closedBeforeInput(.ioOnClosedChannel))
        XCTAssertTrue(ChangesetRawExec.closedBeforeInput(.alreadyClosed))
        XCTAssertTrue(ChangesetRawExec.closedBeforeInput(.outputClosed))
        XCTAssertFalse(ChangesetRawExec.closedBeforeInput(.eof))
        XCTAssertFalse(ChangesetRawExec.closedBeforeInput(.inputClosed))
    }

    func testHarnessStatesUseValidCoreStateForEveryDocumentKind() throws {
        for kind in ["markdown", "source", "html", "forwarded", "text", "code"] {
            for scene in DocumentReviewHarness.states {
                let fixture = try DocumentReviewHarness.make(scene: scene, kind: kind)
                _ = try fixture.model.state.json()
                XCTAssertEqual(fixture.model.harnessAgentCenter, scene != "agent-off")
            }
        }
    }

    func testElementMarksPersistOnlyLocatorAndExcerptWithoutGeometryOrPictures() async throws {
        let bytes = Data("![flow](flow.png)\n".utf8)
        let p = try DocumentReviewTextProjection.make(contents: bytes, markdown: true)
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes("/plan.md"), kind: .markdown, contents: bytes)
        let anchor = try DocumentReviewAnchoring.element(document: identity, element: XCTUnwrap(p.marks.first?.element))
        XCTAssertNil(anchor.document?.element?.box)
        let drafts = DocumentReviewDeviceDrafts(host: "host", document: identity, comments: [.init(id: "mark", anchor: anchor, text: "review this")])
        let encoded = try drafts.json(), decoded = try DocumentReviewCodec.decodeDrafts(encoded, host: "host", document: identity)
        XCTAssertEqual(decoded, drafts)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("picture")); XCTAssertFalse(text.contains("pngData")); XCTAssertFalse(text.contains("css_px"))
    }

    func testComparisonUsesTheExistingFullFileRowsAndKeepsUnchangedLines() throws {
        let rows = try DocumentReviewComparison.rows(old: Data("one\ntwo\nthree\n".utf8), new: Data("one\nTWO\nthree\n".utf8))
        XCTAssertTrue(rows.contains { $0.unchanged && $0.new?.content.text == "one" })
        XCTAssertTrue(rows.contains { $0.old?.kind == .deletion && $0.old?.content.text == "two" })
        XCTAssertTrue(rows.contains { $0.new?.kind == .addition && $0.new?.content.text == "TWO" })
        XCTAssertTrue(rows.contains { $0.unchanged && $0.new?.content.text == "three" })
    }

    func testRetargetingLinesSelectionAndElementKeepsNonblankComposerIdentityAndText() async throws {
        let fixture = try DocumentReviewHarness.make(scene: "composer", kind: "markdown")
        let model = fixture.model; model.enabled = true
        let original = try XCTUnwrap(model.composer)
        await model.selectLines(.init(startLine: 1, endLine: 1))
        XCTAssertEqual(model.composer?.id, original.id); XCTAssertEqual(model.composer?.text, original.text)
        let snapshot = try XCTUnwrap(model.snapshot), block = try XCTUnwrap(snapshot.blocks.first)
        await model.select(.init(start: .init(blockID: block.id, offset: 0), end: .init(blockID: block.id, offset: 1)))
        XCTAssertEqual(model.composer?.id, original.id); XCTAssertEqual(model.composer?.text, original.text)
        let element = try XCTUnwrap(snapshot.elements.first)
        let anchor = try DocumentReviewAnchoring.element(document: snapshot.identity, element: element)
        model.begin(anchor)
        XCTAssertEqual(model.composer?.anchor, anchor); XCTAssertEqual(model.composer?.id, original.id)
        XCTAssertEqual(model.composer?.text, original.text)
        model.composerText = "  "
        model.begin(anchor)
        XCTAssertNotEqual(model.composer?.id, original.id); XCTAssertEqual(model.composer?.text, "")
    }

    func testReviewCommentCountsUseEnglishAndFrenchPluralRules() throws {
        for language in ["en", "fr"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for count in [0, 1, 2] {
                let singular = language == "fr" ? count <= 1 : count == 1
                let total: String.LocalizationValue = "\(count) comments"
                let unsent: String.LocalizationValue = "\(count) unsent comments"
                let expected: [String]
                if language == "fr" {
                    let noun = singular ? "commentaire" : "commentaires"
                    expected = ["\(count) \(noun)", "\(count) \(noun) non envoyé" + (singular ? "" : "s")]
                } else {
                    let noun = singular ? "comment" : "comments"
                    expected = ["\(count) \(noun)", "\(count) unsent \(noun)"]
                }
                // Both review bars count "N comments"; the change-set bar's
                // former "N draft comments" is gone.
                XCTAssertEqual([total, unsent].map {
                    String(localized: $0, bundle: bundle, locale: Locale(identifier: language))
                }, expected)
            }
        }
    }

    func testSendSizeFailureKeepsRecipientFreeCopyAvailable() async throws {
        let model = try await fixture()
        for line in 1...3 { await addNote(model, line: line, text: String(repeating: "x", count: 16_000)) }
        let recipient = String(repeating: "r", count: 256)
        var document = try model.document(recipient: recipient, includingSummaryEdit: false)
        var low = 0, high = DocumentReviewLimits.quoteBytes
        // Find the actual encoded Copy boundary, including comment metadata.
        while low < high {
            let middle = (low + high + 1) / 2
            document.summary = String(repeating: "n", count: middle)
            if DocumentReviewSendPreview.prepare(document, drafts: model.state, saved: model.displaySaved,
                status: model.savedStatus).canCopy { low = middle } else { high = middle - 1 }
        }
        document.summary = String(repeating: "n", count: low)
        let result = DocumentReviewSendPreview.prepare(document, drafts: model.state, saved: model.displaySaved, status: model.savedStatus)
        XCTAssertNil(result.text, "recipient metadata pushes Send beyond the limit")
        XCTAssertTrue(result.canCopy)
        let copy = try DocumentReviewCodec.prepareSave(drafts: model.state, saved: model.displaySaved,
            status: model.savedStatus, savedAt: document.savedAt, recipient: nil, summary: document.summary)
        XCTAssertNil(copy.recipient); XCTAssertTrue(copy.comments.allSatisfy { $0.recipient == nil })
        XCTAssertNoThrow(try copy.json())
        document.summary = String(repeating: "n", count: low + 1)
        XCTAssertFalse(DocumentReviewSendPreview.prepare(document, drafts: model.state, saved: model.displaySaved,
            status: model.savedStatus).canCopy, "Copy enforces its own size boundary")
    }

    func testOversizedUnsentNoteDoesNotLockCommentingOrPreparingTheSheet() async throws {
        let model = try await fixture()
        model.summary = String(repeating: "x", count: 20 * 1024)
        model.showSend = false // cancel preserves the editable, unsent note
        await addNote(model, line: 1, text: "still editable")
        XCTAssertEqual(model.draftCount, 1); XCTAssertNil(model.failure)
        XCTAssertThrowsError(try model.document())
        var preview = try model.document(includingSummaryEdit: false)
        XCTAssertNil(preview.summary)
        model.showSend = true
        preview.summary = model.summary
        XCTAssertThrowsError(try DocumentReviewCodec.readablePreview(preview))
        model.summary = "short note"
        preview.summary = model.summary
        XCTAssertTrue(try DocumentReviewCodec.readablePreview(preview).contains("short note"))
        XCTAssertEqual(try model.document().summary, "short note")
    }

    func testNativeMarkersMergeSameRowsAndKeepDistinctRowsAndSingleStyle() {
        let groups = DocumentReviewMarkers.groups([(1, 10), (2, 10.2), (3, 10), (4, 32)])
        XCTAssertEqual(groups.map(\.numbers), [[1, 2, 3], [4]])
        XCTAssertEqual(DocumentReviewMarkers.title(groups[0].numbers), "1 +2")
        XCTAssertEqual(DocumentReviewMarkers.title(groups[1].numbers), "4")
        XCTAssertEqual(DocumentReviewMarkers.width([4]), 44)
        XCTAssertTrue([1, 2, 3].allSatisfy { DocumentReviewMarkers.label(groups[0].numbers).contains(String($0)) })
    }

    func testSnapshotElementFilterDropsContractFailuresAndNormalizesValidElements() throws {
        let valid = ReviewMarkedElement(locator: "table#data", tag: "TABLE", excerpt: "  visible\n cell ",
                                      box: .init(x: 0, y: 0, width: 50, height: 20))
        let invalid = [
            ReviewMarkedElement(locator: "svg#sprite", tag: "svg", box: .init(x: 0, y: 0, width: 0, height: 20)),
            ReviewMarkedElement(locator: "img#empty", tag: "img", box: .init(x: 0, y: 0, width: 20, height: 0)),
            ReviewMarkedElement(locator: "svg#nan", tag: "svg", box: .init(x: 0, y: 0, width: .nan, height: 20)),
            ReviewMarkedElement(locator: "svg#infinite", tag: "svg", box: .init(x: 0, y: 0, width: 20, height: .infinity)),
            ReviewMarkedElement(locator: "div#foreign", tag: "div"),
            ReviewMarkedElement(locator: "", tag: "table")
        ]
        let result = DocumentReviewPageBridge.snapshotElements(invalid + [valid])
        XCTAssertEqual(result, [try DocumentReviewPageContract.element(valid)])
        XCTAssertEqual(result.first?.excerpt, "visible cell")
        XCTAssertTrue(DocumentReviewPageBridge.snapshotElements([]).isEmpty)
    }

    func testOrdinaryIndentedHTMLWithSpriteCapturesAndSupportsBothCommentKinds() async throws {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body>
            <svg id="sprite" width="0" height="0" style="position:absolute"><symbol id="check" viewBox="0 0 24 24"><path d="M2 12L10 20L22 2"/></symbol></svg>
            <a id="top" style="display:inline-block;width:0;height:0"></a>
            <img id="empty" width="0" height="0" style="width:0;height:0">
            <h1>ordinary page</h1>
            <p id="paragraph">review this paragraph</p>
            <svg id="icon" width="24" height="24"><use href="#check"/></svg>
            <table id="data"><tr><td>visible cell</td></tr></table>
        </body></html>
        """
        let bytes = Data(html.utf8), origin = try XCTUnwrap(URL(string: "https://fixture.invalid/"))
        let identity = try DocumentReviewCodec.identity(path: ReviewBytes("/ordinary.html"), kind: .html, contents: bytes)
        let model = try DocumentReviewModel(hostID: "fixture", identity: identity, execute: { _, _, _ in throw DocumentReviewError.unavailable })
        model.enabled = true
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else { window = UIWindow(frame: .zero) }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        let view = WKWebView(frame: window.bounds); controller.view.addSubview(view)
        let bridge = DocumentReviewPageBridge(view: view, model: model, origin: origin, sourceProvider: { _ in bytes })
        defer { bridge.disconnect(); view.stopLoading(); view.removeFromSuperview(); window.isHidden = true }
        let loaded = expectation(description: "ordinary page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }; view.navigationDelegate = delegate
        view.loadHTMLString(html, baseURL: origin)
        await fulfillment(of: [loaded], timeout: 30)
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), "document review did not settle")
        }
        func js(_ script: String) async throws -> Any? {
            try await view.evaluateJavaScript(script, in: nil, contentWorld: DocumentReviewPageBridge.world)
        }
        bridge.loaded()
        bridge.started()
        bridge.setActive(false)
        bridge.loaded()
        XCTAssertFalse(model.rendererCurrent)
        bridge.setActive(true)
        try await waitUntil { model.rendererCurrent || model.failure != nil }
        XCTAssertNil(model.failure); XCTAssertTrue(model.rendererCurrent)
        let snapshot = try XCTUnwrap(model.snapshot)
        XCTAssertEqual(Set(snapshot.elements.map(\.locator)), ["svg#icon", "table#data"])
        for element in snapshot.elements {
            let box = try XCTUnwrap(element.box)
            XCTAssertGreaterThan(box.width, 0); XCTAssertGreaterThan(box.height, 0)
        }
        // Even forced hits on these DOM nodes must finish the request as noTarget.
        let emptyHits = try await js("""
          (() => { const hit=document.elementFromPoint;
            try { return ['sprite','top','empty'].every(id=>{
              document.elementFromPoint=()=>document.getElementById(id);
              return tesseraDocumentReview.element('empty-hit',0,0).type==='noTarget';
            }); } finally { document.elementFromPoint=hit; }
          })()
        """) as? Bool
        XCTAssertEqual(emptyHits, true)
        let invalidGeometry = try await js("""
          (() => {const el=document.getElementById('icon'),rect=el.getBoundingClientRect,hit=document.elementFromPoint;
            try {return [[0,24],[24,0],[NaN,24],[24,Infinity]].every(([width,height])=>{
              el.getBoundingClientRect=()=>({x:0,y:0,width,height});document.elementFromPoint=()=>el;
              tesseraDocumentReview.preview(0,0);
              return tesseraDocumentReview.element('geometry',0,0).type==='noTarget' &&
                !tesseraDocumentReview.snapshot().elements.some(e=>e.locator==='svg#icon') &&
                !document.querySelector('div[data-tessera-review-overlay]');
            });}finally{el.getBoundingClientRect=rect;document.elementFromPoint=hit;}
          })()
        """) as? Bool
        XCTAssertEqual(invalidGeometry, true)
        _ = try await js("""
          (() => {const r=document.createRange();r.selectNodeContents(document.getElementById('paragraph'));
            getSelection().removeAllRanges();getSelection().addRange(r);return true;})()
        """)
        bridge.comment()
        try await waitUntil { model.composer != nil || model.failure != nil }
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.composer?.anchor.document?.quote.text, "review this paragraph")
        model.composerText = "text note"; model.addComment()
        XCTAssertEqual(model.comments.count, 1)
        model.marking = true
        let request = try XCTUnwrap(model.pageGate.begin(.element, enabled: model.enabled, marking: model.marking, gesture: true))
        let observation = try await view.callAsyncJavaScript("""
          const r=document.getElementById('data').getBoundingClientRect();
          return tesseraDocumentReview.element(requestID,r.left+r.width/2,r.top+r.height/2);
        """, arguments: ["requestID": request.id], in: nil, contentWorld: DocumentReviewPageBridge.world)
        await model.receivePageObservation(try XCTUnwrap(observation), request: request, mainFrame: true, ownOrigin: true, current: { true })
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.composer?.anchor.document?.element?.tag, "table")
        XCTAssertFalse(model.marking, "one element per request; the page returns to text selection")
        model.composerText = "element note"; model.addComment()
        XCTAssertEqual(model.comments.count, 2); XCTAssertNil(model.failure)
        // Bypass the page filter to exercise the native boundary before reanchorComments.
        _ = try await js("""
          globalThis.originalReview=tesseraDocumentReview;
          globalThis.tesseraDocumentReview={...originalReview,snapshot(){const result=originalReview.snapshot();
            result.elements.push({locator:'svg#sprite',tag:'svg',box:{x:0,y:0,width:0,height:0,unit:'css_px'}});return result;}};
          true
        """)
        bridge.loaded()
        try await waitUntil { model.rendererCurrent || model.failure != nil }
        XCTAssertTrue(model.rendererCurrent); XCTAssertNil(model.failure)
        XCTAssertEqual(model.snapshot?.elements.count, 2)
        // Invalid blocks still reject capture and disable the renderer for commenting/sending.
        _ = try await js("""
          globalThis.tesseraDocumentReview={...originalReview,snapshot(){const result=originalReview.snapshot();
            result.blocks=[{id:'invalid',text:{bytes:'/w=='}}];return result;}};true
        """)
        bridge.loaded()
        try await waitUntil { model.failure != nil }
        XCTAssertFalse(model.rendererCurrent)
    }

    func testPageScriptBlankClearsOutlineAndNextElementStillCaptures() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("<html><body style='margin:0;padding:24px'><svg id='chart' width='200' height='100'></svg></body></html>", baseURL: URL(string: "https://fixture.invalid/"))
        // The first WebContent process can take several seconds to launch on a busy host.
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let value = try await view.evaluateJavaScript("""
          (() => {
            const chart=document.getElementById('chart'),r=chart.getBoundingClientRect();
            const capture=id=>tesseraDocumentReview.element(id,r.left+5,r.top+5);
            const first=capture('first');
            const outline=document.querySelector('div[data-tessera-review-overlay]');
            const empty=tesseraDocumentReview.element('blank',10,8);
            const cleared=!outline.isConnected;
            const next=capture('next');tesseraDocumentReview.disable();
            return {first,empty,cleared,next};
          })()
        """)
        let result = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual((result["first"] as? [String: Any])?["type"] as? String, "element")
        XCTAssertEqual(result["cleared"] as? Bool, true)
        let empty = try XCTUnwrap(result["empty"] as? [String: Any])
        XCTAssertEqual(empty["type"] as? String, "noTarget")
        XCTAssertEqual(empty["requestID"] as? String, "blank")
        XCTAssertNil(empty["element"])
        XCTAssertEqual((result["next"] as? [String: Any])?["requestID"] as? String, "next")
        XCTAssertEqual((result["next"] as? [String: Any])?["type"] as? String, "element")
        view.stopLoading()
    }

    /// A marked form control quotes its label's own words, never its value or
    /// another control's options (peer H-05 quoted "input"); text selected in
    /// an iframe is refused as such, not as a broken page (peer H-04).
    func testPageScriptNamesControlsByLabelAndRefusesFrameSelections() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("""
          <html><body style='margin:0;padding:24px'>
          <p><label>Name <input id='name' value='secret value'></label></p>
          <p><label>Plan <select id='plan'><option>Personal</option><option>Business</option></select></label></p>
          <p><label for='notes'>Notes</label><textarea id='notes'>private text</textarea></p>
          <p><input id='email' placeholder='Email address'></p>
          <p><input id='bare'></p>
          <p id='words'>foo bar</p>
          <table id='editable'><tr><td id='mixed'>before <span contenteditable='true'><em>private draft</em></span><span style='display:none'>hidden text</span> after</td></tr></table>
          <p><label>\(String(repeating: "名", count: 800)) <input id='long'></label></p>
          <iframe id='frame' srcdoc='<p>inside</p>'></iframe>
          </body></html>
          """, baseURL: URL(string: "https://fixture.invalid/"))
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let value = try await view.evaluateJavaScript("""
          (() => {
            // elementFromPoint sees only the viewport; the 800-character label
            // pushes its input below a 600-point view, so bring each into view.
            const quote=id=>{const e=document.getElementById(id);e.scrollIntoView({block:'center'});const r=e.getBoundingClientRect();
              return tesseraDocumentReview.element(id,r.left+3,r.top+3).element?.excerpt??null;};
            const out={name:quote('name'),plan:quote('plan'),notes:quote('notes'),email:quote('email'),bare:quote('bare'),long:quote('long')};
            out.table=quote('editable');
            const mixed=document.createRange();mixed.selectNodeContents(document.getElementById('mixed'));
            getSelection().removeAllRanges();getSelection().addRange(mixed);
            out.mixed=tesseraDocumentReview.selection('mixed').quote;
            const t=document.getElementById('words').firstChild,space=document.createRange();space.setStart(t,3);space.setEnd(t,4);
            getSelection().removeAllRanges();getSelection().addRange(space);
            try{tesseraDocumentReview.selection('space');out.space='returned';}catch(e){out.space=e.message;}
            getSelection().removeAllRanges();
            document.getElementById('frame').focus();
            try{tesseraDocumentReview.selection('frame');out.frame='returned';}catch(e){out.frame=e.message;}
            // iOS 26's WebKit leaves activeElement on a blurred frame; a removed
            // one gives focus back to the body on every version.
            document.getElementById('frame').remove();
            try{tesseraDocumentReview.selection('none');out.none='returned';}catch(e){out.none=e.message;}
            tesseraDocumentReview.disable();
            return out;
          })()
        """)
        let result = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(result["table"] as? String, "before after")
        XCTAssertEqual(result["mixed"] as? String, "before after")
        XCTAssertEqual(result["name"] as? String, "Name")
        XCTAssertEqual(result["plan"] as? String, "Plan")
        XCTAssertEqual(result["notes"] as? String, "Notes")
        XCTAssertEqual(result["email"] as? String, "Email address")
        XCTAssertTrue(result["bare"] is NSNull, "an unnamed control has no excerpt")
        XCTAssertEqual(result["frame"] as? String, "selection in frame")
        XCTAssertEqual(result["none"] as? String, "no selection")
        XCTAssertEqual(result["space"] as? String, "no selection", "only whitespace selected is no selection")
        let long = try XCTUnwrap(result["long"] as? String, "an over-long label is shortened, not dropped to \"input\"")
        XCTAssertTrue(long.hasPrefix("名名名")); XCTAssertLessThanOrEqual(long.utf8.count, 2048)
        // An XHTML page reports lowercase tag names: its controls are named
        // the same way, never by their value.
        let xhtml = Data("""
          <html xmlns='http://www.w3.org/1999/xhtml'><body><p><label>Summary <textarea id='summary'>private text</textarea></label></p></body></html>
          """.utf8)
        let reloaded = expectation(description: "XHTML page loaded")
        let second = ReviewPageLoaded { reloaded.fulfill() }
        view.navigationDelegate = second
        view.load(xhtml, mimeType: "application/xhtml+xml", characterEncodingName: "utf-8", baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid/")))
        await fulfillment(of: [reloaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let excerpt = try await view.evaluateJavaScript("""
          (() => {const r=document.getElementById('summary').getBoundingClientRect();
            const e=tesseraDocumentReview.element('x',r.left+3,r.top+3).element?.excerpt??null;tesseraDocumentReview.disable();return e;})()
        """)
        XCTAssertEqual(excerpt as? String, "Summary")
        view.stopLoading()
    }

    func testSavedPagePinTracksTargetRootAndViewportReflowWithoutRedrawLoop() async throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else { window = UIWindow(frame: .zero) }
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 600)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        let view = WKWebView(frame: window.bounds)
        controller.view.addSubview(view)
        defer { view.stopLoading(); view.removeFromSuperview(); window.isHidden = true }
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("<html><meta name='viewport' content='width=device-width,initial-scale=1'><body style='margin:0;padding:24px'><svg id='chart' style='display:block;width:100%;height:100px'></svg></body></html>", baseURL: URL(string: "https://fixture.invalid/"))
        // The first WebContent process can take several seconds to launch on a busy host.
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        _ = try await view.evaluateJavaScript("tesseraDocumentReview.pins({pins:[{token:1,locator:'svg#chart'}]})")
        let initialValue = try await view.evaluateJavaScript("document.querySelector('div[data-tessera-review-overlay]').getBoundingClientRect().width")
        let initial = try XCTUnwrap(initialValue as? Double)
        func followsTarget() async throws {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                let matches = try await view.evaluateJavaScript("""
                  (() => {
                    const overlays=document.querySelectorAll('div[data-tessera-review-overlay]');
                    if(overlays.length!==1)return false;
                    const a=overlays[0].getBoundingClientRect(),b=document.getElementById('chart').getBoundingClientRect();
                    return ['left','top','width','height'].every(k=>Math.abs(a[k]-b[k])<=0.5) && (!window.beforeViewportWidth||b.width<beforeViewportWidth);
                  })()
                """) as? Bool
                if matches == true { return }
                try await Task.sleep(for: .milliseconds(20))
            } while Date() < deadline
            XCTFail("saved highlight did not follow target reflow")
        }
        _ = try await view.evaluateJavaScript("document.getElementById('chart').style.width='60%'")
        try await followsTarget()
        let narrowerValue = try await view.evaluateJavaScript("document.querySelector('div[data-tessera-review-overlay]').getBoundingClientRect().width")
        let narrower = try XCTUnwrap(narrowerValue as? Double)
        XCTAssertLessThan(narrower, initial)
        _ = try await view.evaluateJavaScript("document.getElementById('chart').style.width='100%';document.documentElement.style.width='85%';document.body.style.paddingTop='60px'")
        try await followsTarget()
        _ = try await view.evaluateJavaScript("window.beforeViewportWidth=document.getElementById('chart').getBoundingClientRect().width")
        view.frame.size.width = 420
        try await followsTarget()
        _ = try await view.evaluateJavaScript("window.beforeViewportWidth=0")
        _ = try await view.evaluateJavaScript("document.body.style.paddingTop='80px';window.dispatchEvent(new Event('resize'))")
        try await followsTarget()
        // Observer delivery from the gutter/overlays must settle rather than
        // replacing the saved highlight indefinitely on successive frames.
        try await Task.sleep(for: .milliseconds(100))
        _ = try await view.evaluateJavaScript("window.savedPinNode=document.querySelector('div[data-tessera-review-overlay]');void 0")
        try await Task.sleep(for: .milliseconds(100))
        let stable = try await view.evaluateJavaScript("savedPinNode===document.querySelector('div[data-tessera-review-overlay]')") as? Bool
        XCTAssertEqual(stable, true)
        _ = try await view.evaluateJavaScript("tesseraDocumentReview.disable();document.getElementById('chart').style.width='40%';window.dispatchEvent(new Event('resize'))")
        try await Task.sleep(for: .milliseconds(100))
        let count = try await view.evaluateJavaScript("document.querySelectorAll('div[data-tessera-review-overlay]').length") as? Int
        XCTAssertEqual(count, 0)
    }

    func testQuotePinScrollDoesNotMeasureUnannotatedParagraphs() async throws {
        let frame = CGRect(x: 0, y: 0, width: 600, height: 600)
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            .map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        let view = WKWebView(frame: frame); controller.view.addSubview(view)
        defer { view.stopLoading(); view.removeFromSuperview(); window.isHidden = true }
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }; view.navigationDelegate = delegate
        let paragraphs = String(repeating: "<p class='other'>unannotated words</p>", count: 500)
        view.loadHTMLString("<p>pinned words</p>" + paragraphs, baseURL: URL(string: "https://fixture.invalid/"))
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let measured = try await view.callAsyncJavaScript("""
          tesseraDocumentReview.pins({pins:[{token:1,quote:{bytes:btoa('pinned words')},position:0}]});
          let reads=0,projections=0;
          for(const node of document.querySelectorAll('.other')){
            const measure=node.getBoundingClientRect.bind(node);
            node.getBoundingClientRect=()=>{reads++;return measure();};
          }
          const walk=document.createTreeWalker.bind(document);
          document.createTreeWalker=(...args)=>{projections++;return walk(...args);};
          document.querySelector('.other').style.transform='translateX(10px)';
          window.dispatchEvent(new Event('scroll'));
          await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)));
          document.createTreeWalker=walk;
          return reads+projections;
        """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(measured as? Int, 0)
        _ = try await view.evaluateJavaScript("tesseraDocumentReview.disable()")
    }

    func testPageScriptMergesSamePositionPinsAndKeepsSeparateLines() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 600))
        let loaded = expectation(description: "page loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("<html><body><p id='a'>same position</p><p id='b'>different line</p></body></html>", baseURL: URL(string: "https://fixture.invalid/"))
        // The first WebContent process can take several seconds to launch on a busy host.
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        let result = try await view.evaluateJavaScript("tesseraDocumentReview.pins({pins:[{token:1,locator:'p#a'},{token:2,locator:'p#a'},{token:3,locator:'p#a'},{token:4,locator:'p#b'}]})")
        let groups = try XCTUnwrap(result as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0]["tokens"] as? [Int], [1, 2, 3])
        XCTAssertEqual(groups[1]["tokens"] as? [Int], [4])
        let width = DocumentReviewMarkers.width([1, 2, 3], font: .systemFont(ofSize: 17))
        for scale in [0.5, 1.0, 2.0, 0.5] {
            let value = try await view.evaluateJavaScript("(() => { tesseraDocumentReview.pins({gutterPoints:\(width + 4),zoomScale:\(scale),pins:[{token:1,locator:'p#a'},{token:2,locator:'p#a'},{token:3,locator:'p#a'}]}); return document.querySelector('p#a').getBoundingClientRect().left; })()")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(value as? Double) * scale, Double(width + 4))
        }
        view.stopLoading()
    }

    func testPagePinGeometryReachesFixedPointAfterOneReorder() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var groupPins = " + DocumentReviewPageScript.groupPins)
        let model = try DocumentReviewHarness.make(scene: "drafts", kind: "html").model
        let snapshot = try XCTUnwrap(model.snapshot), original = try XCTUnwrap(model.comments.first)
        var state = DocumentReviewDeviceDrafts(host: model.hostID, document: snapshot.identity)
        state.comments = ["C", "B", "A"].map { id in var comment = original; comment.id = id; return comment }
        model.seed(snapshot, state: state)
        let geometry = ["C": 101.6, "B": 100.8, "A": 100.0]
        XCTAssertEqual(model.orderedComments.map(\.id), ["C", "B", "A"])
        for pass in 0..<3 {
            let ids = model.orderedComments.map(\.id)
            let input = ids.enumerated().map { ["token": Double($0.offset + 1), "x": 80.0, "y": geometry[$0.element]!] }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
            let result = try XCTUnwrap(context.evaluateScript("groupPins(" + json + ")")?.toArray() as? [[String: Any]])
            XCTAssertNil(context.exception)
            XCTAssertEqual(result.count, 1) // Adjacent gaps are <1, even though A–C exceeds 1.
            XCTAssertEqual(result[0]["tokens"] as? [Int], [1, 2, 3])
            XCTAssertEqual(result[0]["y"] as? Double, 100)
            model.pageOrder = DocumentReviewPageBridge.pageOrder(result, commentIDs: ids)
            XCTAssertEqual(model.pageOrder, geometry) // Each member keeps its own y.
            XCTAssertEqual(model.orderedComments.map(\.id), ["A", "B", "C"])
            if pass > 0 { XCTAssertEqual(ids, model.orderedComments.map(\.id)) }
        }
        // Equal geometry uses stored offsets; malformed/missing member geometry is ignored.
        model.pageOrder = ["A": 100, "B": 100, "C": 100]
        XCTAssertEqual(model.orderedComments.map(\.id), ["C", "B", "A"])
        XCTAssertEqual(DocumentReviewPageBridge.pageOrder([
            ["tokens": [0, 1, 4, 2], "ys": [0.0, 101.6, 0.0, Double.infinity]],
            ["tokens": [3], "ys": []]
        ], commentIDs: ["C", "B", "A"]), ["C": 101.6])
        let boundary = try XCTUnwrap(context.evaluateScript("groupPins([{token:3,x:0,y:102},{token:2,x:0,y:100},{token:1,x:0,y:100},{token:4,x:0,y:101}])")?.toArray() as? [[String: Any]])
        XCTAssertEqual(boundary.map { $0["tokens"] as? [Int] }, [[1, 2], [4], [3]])
    }

    func testNativeMarkersRedrawAfterOnlyTheGutterInsetChanges() async throws {
        let model = try await fixture()
        let snapshot = try XCTUnwrap(model.snapshot)
        let projection = try DocumentReviewTextProjection.make(contents: snapshot.contents, markdown: false)
        let coordinator = DocumentReviewNativeText.Coordinator()
        coordinator.owner = DocumentReviewNativeText(projection: projection, images: [:], model: model)
        let view = DocumentReviewUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 350, height: 600)
        view.textContainerInset = .init(top: 20, left: 34, bottom: 24, right: 28)
        coordinator.view = view
        coordinator.base = NSAttributedString(string: projection.text, attributes: [.font: UIFont.systemFont(ofSize: 15)])
        // As updateUIView installs a raw projection.
        XCTAssertTrue(projection.raw)
        view.rawLineStarts = DocumentReviewUITextView.lineStarts(projection.text)
        await addNote(model, line: 1, text: "first")
        coordinator.laidOut()
        XCTAssertEqual(coordinator.buttons.count, 1)
        let width = coordinator.layoutWidth
        await addNote(model, line: 1, text: "second")
        coordinator.renderAnnotations()
        XCTAssertGreaterThan(view.textContainerInset.left, 34)
        XCTAssertTrue(coordinator.buttons.isEmpty)
        view.layoutIfNeeded(); coordinator.laidOut()
        XCTAssertEqual(coordinator.layoutWidth, width)
        XCTAssertEqual(coordinator.buttons.count, 1)
        let button = try XCTUnwrap(coordinator.buttons.first)
        XCTAssertEqual(button.configuration?.title, "1 +1")
        XCTAssertTrue(button.superview === view)
        model.remove(model.comments[1].id)
        coordinator.renderAnnotations()
        view.layoutIfNeeded(); coordinator.laidOut()
        XCTAssertEqual(view.textContainerInset.left, 34)
        XCTAssertEqual(coordinator.buttons.count, 1)
    }

    func testHTMLElementRequestDoesNotSurviveANavigation() throws {
        // A request armed on one page must not shield the next page from text selection.
        let model = try DocumentReviewHarness.make(scene: "composer", kind: "html").model
        model.reviewAvailable = true; model.commentMode = true
        XCTAssertTrue(model.marksOnRequest)
        let bridge = DocumentReviewPageBridge(view: WKWebView(), model: model, origin: URL(string: "https://fixture.invalid/")!)
        defer { bridge.disconnect() }
        model.marking = true
        bridge.started()
        XCTAssertFalse(model.marking)
        XCTAssertTrue(model.marksOnRequest, "the page can still be armed again")
    }

    func testPageBridgeLeavesTheScrollDelegateToWebKit() async throws {
        // Zoom is observed through KVO; the bridge must not replace WebKit's scroll delegate.
        let model = try await fixture(), view = WKWebView()
        let original = view.scrollView.delegate
        let bridge = DocumentReviewPageBridge(view: view, model: model, origin: URL(string: "https://fixture.invalid/")!)
        XCTAssertTrue(view.scrollView.delegate === original)
        bridge.disconnect()
        XCTAssertTrue(view.scrollView.delegate === original)
    }

    func testFiveLargeCommentsCannotLeaveAnUnsavableReviewAndRejectionKeepsComposer() async throws {
        let model = try await fixture()
        for _ in 0..<5 {
            await model.selectLines(.init(startLine: 1, endLine: 1))
            model.composerText = String(repeating: "x", count: 16_384)
            model.addComment()
        }
        XCTAssertLessThan(model.draftCount, 5)
        XCTAssertNotNil(model.composer)
        XCTAssertEqual(model.failure, DocumentReviewError.saveLimit.localizedDescription)
        XCTAssertNoThrow(try model.document())
        // Earlier host comments also consume the same cumulative save budget.
        model.cancelComposer()
        try await model.deliver(try model.document(), recipientID: nil, enqueue: nil, copy: { _ in })
        await model.selectLines(.init(startLine: 2, endLine: 2)); model.composerText = String(repeating: "y", count: 16_384)
        model.addComment()
        XCTAssertEqual(model.draftCount, 0); XCTAssertNotNil(model.composer)
        XCTAssertEqual(model.failure, DocumentReviewError.saveLimit.localizedDescription)
    }

    func testRefusedRetryKeepsOriginalPendingRecordAcrossRestartUntilItArrived() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drafts.json"), host = ReviewTestHost()
        let model = try await fixture(host: host, url: url)
        await addNote(model, line: 1, text: "keep on uncertainty")
        do { try await model.deliver(try model.document(recipient: "lead"), recipientID: "lead-id", enqueue: { _, _ in throw DocumentReviewError.uncertainDelivery }, copy: { _ in }); XCTFail("uncertainty accepted") } catch { }
        let pending = try XCTUnwrap(model.pendingDelivery)
        do { try await model.sendAgain { _, _ in throw DocumentReviewError.notWritten }; XCTFail("retry accepted") }
        catch DocumentReviewError.retryNotWritten { }
        XCTAssertEqual(model.pendingDelivery, pending)
        let reopened = try await fixture(host: host, url: url)
        XCTAssertEqual(reopened.pendingDelivery, pending); XCTAssertEqual(reopened.draftCount, 1)
        await reopened.deliveryArrived()
        XCTAssertNil(reopened.pendingDelivery); XCTAssertEqual(reopened.draftCount, 0)
    }

    func testComposerKeystrokesReuseValidatedDisplayAndNumbers() async throws {
        let model = try await fixture()
        await addNote(model, line: 3, text: "last")
        await addNote(model, line: 1, text: "first")
        let ordered = model.orderedComments, revision = model.displayRevision
        await model.selectLines(.init(startLine: 2, endLine: 2))
        for text in ["a", "ab", "abc"] { model.composerText = text }
        XCTAssertEqual(model.displayRevision, revision); XCTAssertEqual(model.orderedComments, ordered)
        XCTAssertEqual(ordered.map { model.number($0) }, [1, 2])
        model.addComment()
        XCTAssertGreaterThan(model.displayRevision, revision)
        XCTAssertEqual(model.orderedComments.map { $0.anchor.startLine }, [1, 2, 3])
        model.remove(model.orderedComments[0].id)
        XCTAssertEqual(model.orderedComments.map { model.number($0) }, [1, 2])
    }

    func testSaveReadinessErrorsNeverClaimAnOfflineOrStaleRendererIsTooLarge() async throws {
        let model = try await fixture()
        model.connectionChanged(false)
        XCTAssertThrowsError(try model.document()) { XCTAssertEqual($0.localizedDescription, DocumentReviewError.needsHost.localizedDescription) }
        model.connectionChanged(true); await model.waitForSavedLoad(); model.rendererCurrent = false
        XCTAssertThrowsError(try model.document()) { XCTAssertEqual($0.localizedDescription, DocumentReviewError.needsHost.localizedDescription) }
        for scene in ["send", "send-failure"] {
            let fixture = try DocumentReviewHarness.make(scene: scene, kind: "markdown")
            XCTAssertTrue(fixture.model.connected); XCTAssertEqual(fixture.model.selectedAgent, "fixture-agent")
            XCTAssertEqual(fixture.model.harnessAgents?.first?.title, "lead")
            XCTAssertNoThrow(try fixture.model.document(recipient: "lead"))
        }
    }

    private func fixture(host: ReviewTestHost = ReviewTestHost(), url: URL? = nil) async throws -> DocumentReviewModel {
        let fresh = try snapshot(Data("one\ntwo\nthree\n".utf8))
        let model = try DocumentReviewModel(hostID: "host", identity: fresh.identity, persistenceURL: url, execute: { try await host.execute($0, stdin: $1, maximum: $2) })
        model.enabled = true; try await model.reload(fresh)
        model.connectionChanged(true); await model.waitForSavedLoad(); return model
    }
    private func addNote(_ model: DocumentReviewModel, line: Int, text: String) async {
        await model.selectLines(.init(startLine: line, endLine: line)); model.composerText = text; model.addComment()
    }
    private func snapshot(_ bytes: Data, hostPath: String = "/file.txt") throws -> DocumentReviewSnapshot {
        .init(identity: try DocumentReviewCodec.identity(path: ReviewBytes(hostPath), kind: .text, contents: bytes), contents: bytes)
    }
    private func pageMessage(_ id: String) throws -> Data {
        try JSONEncoder().encode(ReviewPageMessage(type: "selection", requestID: id,
            blocks: [.init(id: "p", text: ReviewBytes("hello"))],
            selection: .init(start: .init(blockID: "p", offset: 0), end: .init(blockID: "p", offset: 5)), quote: "hello"))
    }
}

private actor ReviewTestHost {
    private var saved: DocumentReviewSavedReview?
    private var contents = Data()
    private var failLoad = false
    private var failWrite = false
    private var concurrent: (DocumentReviewDocument, Data)?
    private(set) var reads = 0
    private(set) var snapshots = 0
    /// The agent's file from the latest write: that save's comments only.
    private(set) var lastSent: DocumentReviewDocument?
    func setLoadFailure(_ fail: Bool) { failLoad = fail }
    func setWriteFailure(_ fail: Bool) { failWrite = fail }
    func staleNextWrite(_ review: DocumentReviewDocument, contents: Data) { concurrent = (review, contents) }
    private func install(_ review: DocumentReviewDocument, contents: Data) throws {
        _ = try DocumentReviewDelivery.write(review, contents: contents, nonce: "host")
        saved = .init(review: review, bundlePath: "/tmp/tessera-review/" + (try DocumentReviewDelivery.bundleName(review, nonce: "host")))
        self.contents = contents
    }
    func execute(_ command: String, stdin: Data, maximum: Int) throws -> ChangesetExecOutput {
        if maximum == DocumentReviewDelivery.loadOutputBytes {
            reads += 1
            if failLoad { throw DocumentReviewError.unavailable }
            guard let saved else { return .init(stdout: Data("TDR1\0none\0".utf8)) }
            var frame = Data(("TDR1\0found\0" + saved.bundlePath + "\0").utf8); frame.append(try saved.review.json()); return .init(stdout: frame)
        }
        if maximum == DocumentReviewDelivery.snapshotOutputBytes {
            snapshots += 1; var frame = Data("TDS1\0".utf8); frame.append(contents); return .init(stdout: frame)
        }
        if failWrite { throw DocumentReviewError.unavailable }
        if let concurrent { self.concurrent = nil; try install(concurrent.0, contents: concurrent.1); return .init(exitCode: 3) }
        // Records: reviewed source, the agent's file, then the history JSON.
        let records = String(decoding: stdin, as: UTF8.self).split(separator: "\n")
        guard records.count == 3, let sent = Data(base64Encoded: String(records[1])), let bytes = Data(base64Encoded: String(records[2])),
              let match = command.range(of: #"document-[0-9a-f]{64}-[0-9]{8}T[0-9]{9}Z-[A-Za-z0-9_-]+\.json"#, options: .regularExpression) else { throw DocumentReviewError.unavailable }
        let review = try DocumentReviewCodec.decodeDocument(bytes), filename = String(command[match])
        lastSent = try DocumentReviewCodec.decodeDocument(sent)
        contents = Data(base64Encoded: String(records[0])) ?? Data()
        saved = .init(review: review, bundlePath: "/tmp/tessera-review/" + String(filename.dropLast(5)))
        return .init(stdout: Data((saved!.bundlePath + "/" + DocumentReviewDelivery.outgoingName + "\0").utf8))
    }
}

private actor ReviewDeliveryBarrier {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func enter() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func waitUntilEntered() async { while !entered { await Task.yield() } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ReviewLoadBarrier {
    private var reads: [CheckedContinuation<ChangesetExecOutput, Never>?] = []
    var count: Int { reads.count }
    func read() async -> ChangesetExecOutput { await withCheckedContinuation { reads.append($0) } }
    func waitForReads(_ count: Int) async { while reads.count < count { await Task.yield() } }
    func finish(_ index: Int, output: ChangesetExecOutput) { reads[index]?.resume(returning: output); reads[index] = nil }
}

@MainActor
private final class ReviewPageLoaded: NSObject, WKNavigationDelegate {
    let loaded: () -> Void
    init(loaded: @escaping () -> Void) { self.loaded = loaded }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded() }
}

extension DocumentReviewTests {
    private func checkPagePins(html: String, script: String) async throws -> Any? {
        let frame = CGRect(x: 0, y: 0, width: 600, height: 600)
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            .map { UIWindow(windowScene: $0) } ?? UIWindow(frame: frame)
        window.frame = frame
        let controller = UIViewController(); window.rootViewController = controller; window.isHidden = false
        let view = WKWebView(frame: frame); controller.view.addSubview(view)
        defer { view.stopLoading(); view.removeFromSuperview(); window.isHidden = true }
        let loaded = expectation(description: "pin fixture loaded")
        let delegate = ReviewPageLoaded { loaded.fulfill() }; view.navigationDelegate = delegate
        view.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [loaded], timeout: 30)
        _ = try await view.evaluateJavaScript(DocumentReviewPageScript.source)
        return try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
    }

    func testPositionalPinStaysWithCapturedButtonDuringLiveDOMEdits() async throws {
        let result = try await checkPagePins(html: "<style>button{display:block}</style><button>Preview</button><button>Publish</button>", script: """
          const review=tesseraDocumentReview, publish=document.querySelectorAll('button')[1];
          const locator=review.snapshot().elements.find(e=>e.excerpt==='Publish').locator;
          const points=()=>review.pins({pins:[{token:1,locator}]});
          const follows=()=>points()[0]?.y===publish.getBoundingClientRect().y+scrollY;
          const initial=follows()&&!locator.includes('/*');
          const inserted=document.createElement('button');inserted.textContent='Draft';document.body.prepend(inserted);
          const afterInsert=follows();
          const rect=document.querySelectorAll('button')[1].getBoundingClientRect();
          const other=review.element('another',rect.left+2,rect.top+2).element;
          const afterMark=other.locator!==locator && follows();
          publish.remove();
          const removed=points().length===0;
          const parent=document.createElement('section'),wide=document.createElement('button');wide.textContent='Wide';
          parent.id='x'.repeat(2048-'section# > button:nth-of-type(1)'.length);
          document.body.append(parent);parent.append(wide);
          const long=review.snapshot().elements.find(e=>e.excerpt==='Wide')?.locator;
          return initial && afterInsert && afterMark && removed && long?.length===2048 &&
            review.pins({pins:[{token:1,locator:long}]})[0]?.y===wide.getBoundingClientRect().y+scrollY;
        """)
        XCTAssertEqual(result as? Bool, true)
    }

    func testUnrelatedTextMutationsCoalesceQuoteScansWithoutReplacingStableHighlights() async throws {
        let result = try await checkPagePins(html: "<p id='status'>0</p><p>pinned words</p>", script: """
          tesseraDocumentReview.pins({pins:[{token:1,quote:{bytes:btoa('pinned words')},position:2}]});
          const frame=()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)));
          const highlight=()=>document.querySelector('div[data-tessera-review-overlay]');
          const status=document.getElementById('status');
          const originalTop=highlight().getBoundingClientRect().top;
          const timers=new Map();let nextTimer=0,scans=0;
          window.setTimeout=callback=>{timers.set(++nextTimer,callback);return nextTimer;};
          window.clearTimeout=id=>timers.delete(id);
          const walk=document.createTreeWalker.bind(document);
          document.createTreeWalker=(...args)=>{scans++;return walk(...args);};
          status.style.marginBottom='70px';
          await frame();
          const settled=highlight(),moved=settled.getBoundingClientRect().top>originalTop,geometryQueued=timers.size;
          for(let i=1;i<=4;i++){status.firstChild.data=String(i);await frame();}
          const before=scans,queued=timers.size,same=highlight()===settled;
          const run=[...timers.values()];timers.clear();run.forEach(callback=>callback());
          await frame();
          const retained=highlight()===settled;
          status.firstChild.data='5';await frame();
          const pending=timers.size;tesseraDocumentReview.disable();
          return {moved,geometryQueued,before,queued,same,after:scans,retained,pending,cancelled:timers.size===0};
        """)
        let counts = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(counts["moved"] as? Bool, true)
        XCTAssertEqual(counts["geometryQueued"] as? Int, 0)
        XCTAssertEqual(counts["before"] as? Int, 0)
        XCTAssertEqual(counts["queued"] as? Int, 1)
        XCTAssertEqual(counts["same"] as? Bool, true)
        XCTAssertEqual(counts["after"] as? Int, 1)
        XCTAssertEqual(counts["retained"] as? Bool, true)
        XCTAssertEqual(counts["pending"] as? Int, 1)
        XCTAssertEqual(counts["cancelled"] as? Bool, true)
    }

    func testQuotePinsResolveAfterCSSRevealsOrSwapsTargets() async throws {
        let result = try await checkPagePins(html: """
          <style>.gone{display:none}.invisible{visibility:hidden}p{position:absolute;margin:0;left:100px}</style>
          <p id='first' style='top:30px'>shared words</p>
          <p id='second' class='gone' style='top:130px'>shared words</p>
          <p id='later' class='invisible' style='top:230px'>waiting words</p>
        """, script: """
          const pin=(token,words,position)=>({token,quote:{bytes:btoa(words)},position});
          tesseraDocumentReview.pins({pins:[pin(1,'shared words',0),pin(2,'waiting words',13)]});
          const element=id=>document.getElementById(id);
          const highlights=id=>{
            const range=document.createRange();range.selectNodeContents(element(id).firstChild);
            const rect=range.getClientRects()[0];
            return rect&&[...document.querySelectorAll('div[data-tessera-review-overlay]')]
              .some(e=>Math.abs(e.getBoundingClientRect().top-rect.top)<1);
          };
          const waitFor=async(predicate,timeout=4000)=>{
            const deadline=performance.now()+timeout;
            while(!predicate()&&performance.now()<deadline)await new Promise(requestAnimationFrame);
            return predicate();
          };
          const initial=highlights('first')&&!highlights('later');
          element('later').classList.remove('invisible');
          const revealed=await waitFor(()=>highlights('later'));
          element('first').classList.add('gone');element('second').classList.remove('gone');
          return {initial,revealed,swapped:await waitFor(()=>highlights('second')&&highlights('later'))};
        """)
        let positions = try XCTUnwrap(result as? [String: Bool])
        XCTAssertEqual(positions, ["initial": true, "revealed": true, "swapped": true])
    }

    /// A same-size panel shown only by an attribute selector still resolves,
    /// and a list the page can no longer project clears the old highlights.
    func testQuotePinsFollowAttributeRevealsAndClearWhenTheListCannotResolve() async throws {
        let result = try await checkPagePins(html: """
          <style>p{position:absolute;margin:0;left:100px;width:200px;height:20px}
          #tab[aria-expanded=false] + #panel, #more[aria-expanded=false] + #filler{visibility:hidden}</style>
          <p id='first' style='top:30px'>shown words</p>
          <button id='tab' aria-expanded='false'>Tab</button>
          <p id='panel' style='top:130px'>panel words</p>
          <button id='more' aria-expanded='true'>More</button><div id='filler'></div>
        """, script: """
          const pin=(token,words,position)=>({token,quote:{bytes:btoa(words)},position});
          tesseraDocumentReview.pins({pins:[pin(1,'shown words',0),pin(2,'panel words',12)]});
          const element=id=>document.getElementById(id);
          const overlays=()=>document.querySelectorAll('div[data-tessera-review-overlay]').length;
          const highlights=id=>{
            const range=document.createRange();range.selectNodeContents(element(id).firstChild);
            const rect=range.getClientRects()[0];
            return !!rect&&[...document.querySelectorAll('div[data-tessera-review-overlay]')]
              .some(e=>Math.abs(e.getBoundingClientRect().top-rect.top)<1);
          };
          const waitFor=async(predicate,timeout=4000)=>{
            const deadline=performance.now()+timeout;
            while(!predicate()&&performance.now()<deadline)await new Promise(requestAnimationFrame);
            return predicate();
          };
          const initial=highlights('first')&&!highlights('panel');
          element('tab').setAttribute('aria-expanded','true');
          const revealed=await waitFor(()=>highlights('panel'));
          // Grow the page past the projection limit, then send a shorter list.
          element('filler').textContent='x '.repeat(135000);
          let failed=false;
          try{tesseraDocumentReview.pins({pins:[pin(1,'panel words',12)]});}catch{failed=true;}
          const cleared=overlays()===0;
          // A geometry frame must not drop the retry; hiding the filler through
          // an attribute selector brings the page back under the limit.
          dispatchEvent(new Event('resize'));
          for(let i=0;i<3;i++)await new Promise(requestAnimationFrame);
          element('more').setAttribute('aria-expanded','false');
          const recovered=await waitFor(()=>highlights('panel'),10000);
          return {initial,revealed,failed,cleared,recovered};
        """)
        let positions = try XCTUnwrap(result as? [String: Bool])
        XCTAssertEqual(positions, ["initial": true, "revealed": true, "failed": true, "cleared": true, "recovered": true])
    }
}

private final class RefetchStub: URLProtocol {
    static var reply: (status: Int, type: String, body: Data) = (200, "text/html", Data())
    static var requested: [URL] = []
    static var headers: [String: String]?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.requested.append(url); Self.headers = request.allHTTPHeaderFields
        let reply = Self.reply
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": reply.type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension DocumentReviewTests {
    /// Hard-wrapped Markdown flows to the reader's width, as on Android and
    /// in 0.4.1: a soft break reads as a space and a hard break starts a line.
    func testMarkdownSoftBreakReadsAsASpaceAndAHardBreakStartsALine() throws {
        let source = "Billing reports. One Node service, one Vite\nfront end.  \nNext line.\\\nLast line."
        let projection = try DocumentReviewTextProjection.make(contents: Data(source.utf8), markdown: true)
        XCTAssertTrue(projection.text.contains("one Vite front end."), projection.text)
        XCTAssertFalse(projection.text.contains("Vite\nfront"), projection.text)
        XCTAssertTrue(projection.text.contains("front end.\nNext line.\nLast line."), projection.text)
    }
}
