import Foundation
import XCTest
@testable import TesseraArtifactsCore

final class DocumentReviewDraftsTests: XCTestCase {
    private let earlier = "2026-11-15T10:00:00Z"
    private let now = "2026-11-15T11:00:00Z"
    private func identity(_ source: String = "original quote\n", path: String = "/docs/plan.txt") throws -> ReviewDocumentIdentity {
        try DocumentReviewCodec.identity(path: ReviewBytes(path), kind: .text, contents: Data(source.utf8))
    }
    private func comment(_ id: String, text: String = "revise this", savedAt: String? = nil, recipient: String? = nil,
                         missing: Bool = false) throws -> ReviewComment {
        let source = Data("original quote\n".utf8)
        let anchor = try DocumentReviewAnchoring.lines(document: identity(), contents: source, range: .init(startLine: 1, endLine: 1))
        return .init(id: id, anchor: anchor, text: text, placement: missing ? "noLongerOnPage" : nil,
                     firstSavedAt: savedAt, recipient: recipient)
    }
    private func saved(_ comments: [ReviewComment], summary: String? = "overall note") throws -> DocumentReviewSavedReview {
        .init(review: .init(document: try identity(), savedAt: earlier, recipient: "agent one", summary: summary, comments: comments),
              bundlePath: "/tmp/tessera-review/document-test")
    }
    func testDraftFormatContainsOnlyUnsentCommentsAndAllowsEmptyComposer() throws {
        let drafts = DocumentReviewDeviceDrafts(host: "host-one", document: try identity(), comments: [try comment("draft")],
                                               composer: try comment("composer", text: ""))
        let bytes = try drafts.json()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["kind", "version", "host", "document", "comments", "composer"])
        XCTAssertEqual(object["kind"] as? String, "tessera.document-review-drafts")
        XCTAssertEqual(try DocumentReviewCodec.decodeDrafts(bytes, host: "host-one", document: identity("changed\n")), drafts)
        var invalid = drafts
        invalid.comments[0].sentAt = now
        XCTAssertThrowsError(try invalid.json())
        invalid = drafts; invalid.comments[0].firstSavedAt = now
        XCTAssertThrowsError(try invalid.json())
        invalid = drafts; invalid.composer?.recipient = "agent"
        XCTAssertThrowsError(try invalid.json())
    }
    func testDraftDecodeRefusesUnknownKindsVersionsWrongIdentityAndOversizeWithoutMutatingInput() throws {
        let drafts = DocumentReviewDeviceDrafts(host: "host-one", document: try identity(), comments: [try comment("draft")])
        let original = try drafts.json()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        for kind in ["tessera.document-review-state", "future-kind"] {
            object["kind"] = kind
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let preserved = bytes
            XCTAssertThrowsError(try DocumentReviewCodec.decodeDrafts(bytes, host: "host-one", document: identity()))
            XCTAssertEqual(bytes, preserved)
        }
        object["kind"] = "tessera.document-review-drafts"; object["version"] = 2
        XCTAssertThrowsError(try DocumentReviewCodec.decodeDrafts(JSONSerialization.data(withJSONObject: object), host: "host-one", document: identity()))
        XCTAssertThrowsError(try DocumentReviewCodec.decodeDrafts(original, host: "host-two", document: identity()))
        XCTAssertThrowsError(try DocumentReviewCodec.decodeDrafts(original, host: "host-one", document: identity(path: "/other")))
        XCTAssertThrowsError(try DocumentReviewCodec.decodeDrafts(Data(repeating: 32, count: DocumentReviewLimits.draftBytes + 1), host: "host-one", document: identity()))
        XCTAssertEqual(try drafts.json(), original)
    }
    func testHostDocumentKeyUsesExactResourceOnlyWhileDraftKeyIncludesHost() throws {
        let first = try identity(), changed = try identity("new revision\n")
        XCTAssertEqual(try DocumentReviewCodec.documentKey(first), try DocumentReviewCodec.documentKey(changed))
        var markdown = changed; markdown.kind = .markdown
        XCTAssertEqual(try DocumentReviewCodec.documentKey(first), try DocumentReviewCodec.documentKey(markdown))
        XCTAssertNotEqual(try DocumentReviewCodec.documentKey(first), try DocumentReviewCodec.documentKey(try identity(path: "/docs/other.txt")))
        XCTAssertNotEqual(try DocumentReviewCodec.storageKey(host: "one", document: first), try DocumentReviewCodec.storageKey(host: "two", document: first))
        let raw = try DocumentReviewCodec.identity(path: ReviewBytes(Data([47, 255])), kind: .text, contents: Data())
        let replacement = try DocumentReviewCodec.identity(path: ReviewBytes("/�"), kind: .text, contents: Data())
        XCTAssertNotEqual(try DocumentReviewCodec.documentKey(raw), try DocumentReviewCodec.documentKey(replacement))
        let address = try DocumentReviewCodec.identity(address: "http://localhost:5173/plan?x=1", kind: .html, contents: Data())
        let address2 = try DocumentReviewCodec.identity(address: "http://localhost:5173/plan?x=2", kind: .html, contents: Data())
        XCTAssertNotEqual(try DocumentReviewCodec.documentKey(address), try DocumentReviewCodec.documentKey(address2))
    }
    func testMergeRetainsDraftOnSavedIDOverlapAndOriginalMissingQuote() throws {
        let draft = try comment("overlap", text: "not confirmed on this device")
        let history = try saved([comment("overlap", savedAt: earlier, recipient: "agent one"),
                                 comment("missing", savedAt: earlier, missing: true)])
        let drafts = DocumentReviewDeviceDrafts(host: "host", document: try identity("new bytes\n"), comments: [draft],
                                               composer: try comment("typing", text: ""))
        let merged = try DocumentReviewCodec.merge(drafts, saved: history, status: .loaded)
        XCTAssertEqual(merged.comments.map(\.id), ["overlap", "missing"])
        XCTAssertEqual(merged.comments[0], draft)
        XCTAssertNil(merged.comments[0].firstSavedAt)
        XCTAssertEqual(merged.comments[1].placement, "noLongerOnPage")
        XCTAssertEqual(merged.comments[1].anchor.document?.quote.text, "original quote\n")
        XCTAssertEqual(merged.composer?.text, "")
        XCTAssertEqual(merged.savedStatus, .loaded)
        XCTAssertEqual(merged.savedAt, earlier)
        XCTAssertEqual(merged.summary, "overall note")
        XCTAssertEqual(merged.bundlePath, history.bundlePath)
    }
    func testMergeDistinguishesNoneFromNotLoadedAndRejectsInconsistentStatusOrIDCollisions() throws {
        var drafts = DocumentReviewDeviceDrafts(host: "host", document: try identity(), comments: [try comment("draft")])
        XCTAssertEqual(try DocumentReviewCodec.merge(drafts, status: .none).savedStatus, .none)
        XCTAssertEqual(try DocumentReviewCodec.merge(drafts, status: .notLoaded).savedStatus, .notLoaded)
        XCTAssertThrowsError(try DocumentReviewCodec.merge(drafts, status: .loaded))
        let history = try saved([comment("saved", savedAt: earlier)])
        XCTAssertThrowsError(try DocumentReviewCodec.merge(drafts, saved: history, status: .none))
        drafts.comments.append(drafts.comments[0])
        XCTAssertThrowsError(try drafts.json())
        drafts.comments.removeLast(); drafts.composer = try comment("draft", text: "")
        XCTAssertThrowsError(try drafts.json())
        drafts.composer = try comment("saved", text: "")
        XCTAssertThrowsError(try DocumentReviewCodec.merge(drafts, saved: history, status: .loaded))
        var wrong = history; wrong.review.document = try identity(path: "/other")
        XCTAssertThrowsError(try DocumentReviewCodec.merge(drafts, saved: wrong, status: .loaded))
    }
    func testPrepareSaveKeepsHistoryButSendsOnlyThisSavesComments() throws {
        let old = try comment("earlier", savedAt: earlier, recipient: "agent one", missing: true)
        let overlap = try comment("overlap", savedAt: earlier)
        let history = try saved([old, overlap])
        let drafts = DocumentReviewDeviceDrafts(host: "host", document: try identity("latest bytes\n"),
                                               comments: [try comment("new"), try comment("overlap", text: "still a draft")],
                                               composer: try comment("unfinished", text: ""))
        let review = try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded,
                                                         savedAt: now, recipient: "agent two")
        XCTAssertEqual(review.comments.map(\.id), ["new", "overlap", "earlier"])
        XCTAssertEqual(review.comments[0].firstSavedAt, now)
        XCTAssertEqual(review.comments[0].recipient, "agent two")
        // A draft an earlier write already holds was never confirmed sent: it is this save's again.
        XCTAssertEqual(review.comments[1].firstSavedAt, now)
        XCTAssertEqual(review.comments[1].recipient, "agent two")
        XCTAssertEqual(review.comments[1].text, "still a draft")
        XCTAssertEqual(review.comments[2], old)
        // The note belongs to its own save; the next save starts without it.
        XCTAssertNil(review.summary)
        XCTAssertEqual(try DocumentReviewCodec.decodeDocument(review.json()), review)
        let json = String(decoding: try review.json(), as: UTF8.self)
        XCTAssertTrue(json.contains("\"first_saved_at\":"))
        XCTAssertFalse(json.contains("firstSavedAt"))
        let sent = DocumentReviewCodec.outgoing(review)
        XCTAssertEqual(sent.comments.map(\.id), ["new", "overlap"])
        XCTAssertEqual(sent.savedAt, now); XCTAssertEqual(sent.recipient, "agent two")
        XCTAssertEqual(try DocumentReviewCodec.decodeDocument(sent.json()), sent)
        let preview = try DocumentReviewCodec.readablePreview(review)
        XCTAssertTrue(preview.contains("[new] new"))
        XCTAssertTrue(preview.contains("[new] overlap"))
        XCTAssertFalse(preview.contains("[earlier]"))
        XCTAssertFalse(preview.contains("No longer on the page"))
        XCTAssertFalse(preview.contains("Note:"))
        XCTAssertFalse(preview.contains("unfinished"))
        let noted = try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded,
                                                        savedAt: now, recipient: "agent two", summary: "this round")
        XCTAssertEqual(noted.summary, "this round")
        XCTAssertTrue(try DocumentReviewCodec.readablePreview(noted).contains("Note: this round"))
        XCTAssertNil(try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded,
                                                         savedAt: now, summary: "").summary)
    }
    func testOutgoingOfAnEarlierOnlySaveIsEmptyAndTimesCompareAsInstants() throws {
        let history = try saved([comment("earlier", savedAt: earlier, recipient: "agent one")])
        let drafts = DocumentReviewDeviceDrafts(host: "host", document: try identity())
        let review = try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded, savedAt: now, summary: "note only")
        XCTAssertEqual(review.comments.map(\.id), ["earlier"])
        let sent = DocumentReviewCodec.outgoing(review)
        XCTAssertTrue(sent.comments.isEmpty); XCTAssertEqual(sent.summary, "note only")
        XCTAssertNoThrow(try sent.json())
        // The same instant spelled with an offset is still this save's.
        var offset = review; offset.comments[0].firstSavedAt = "2026-11-15T12:00:00+01:00"
        XCTAssertEqual(DocumentReviewCodec.outgoing(offset).comments.map(\.id), ["earlier"])
    }
    func testPrepareSaveRequiresCompletedLookupAndCopyHasNoRecipient() throws {
        let drafts = DocumentReviewDeviceDrafts(host: "host", document: try identity(), comments: [try comment("new")])
        XCTAssertThrowsError(try DocumentReviewCodec.prepareSave(drafts: drafts, status: .notLoaded, savedAt: now))
        let copied = try DocumentReviewCodec.prepareSave(drafts: drafts, status: .none, savedAt: now)
        XCTAssertNil(copied.recipient); XCTAssertNil(copied.comments[0].recipient)
        XCTAssertEqual(copied.comments[0].firstSavedAt, now)
        XCTAssertTrue(try DocumentReviewCodec.readablePreview(copied).contains("copied"))
        let history = try saved([comment("old", savedAt: earlier)])
        XCTAssertThrowsError(try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded, savedAt: earlier))
        XCTAssertThrowsError(try DocumentReviewCodec.prepareSave(drafts: drafts, saved: history, status: .loaded, savedAt: "2026-11-15T09:00:00Z"))
    }
    func testSavedMetadataRequiresFirstSaveTimeNotAfterSaveAndBoundedRecipient() throws {
        var review = DocumentReviewDocument(document: try identity(), savedAt: earlier, comments: [try comment("one")])
        XCTAssertThrowsError(try review.json())
        review.comments[0].firstSavedAt = now
        XCTAssertThrowsError(try review.json())
        review.comments[0].firstSavedAt = earlier; review.comments[0].recipient = "agent\nforged"
        XCTAssertThrowsError(try review.json())
        review.comments[0].recipient = nil; review.recipient = String(repeating: "x", count: 257)
        XCTAssertThrowsError(try review.json())
        review.recipient = ""
        XCTAssertThrowsError(try review.json())
        review.recipient = nil; review.comments[0].firstSavedAt = "2026-11-15T05:00:00-05:00"
        XCTAssertTrue(try DocumentReviewCodec.readablePreview(review).contains("[new] one"))
    }
}
