import Foundation
import XCTest
@testable import TesseraArtifactsCore

final class DocumentReviewTests: XCTestCase {
    private let time = "2026-11-15T05:12:00-05:00"
    private func identity(_ text: String = "", kind: ReviewDocumentKind = .markdown, address: Bool = false) throws -> ReviewDocumentIdentity {
        try DocumentReviewCodec.identity(path: address ? nil : ReviewBytes("/docs/plan.md"), address: address ? "http://localhost:5173/settings" : nil, kind: kind, contents: Data(text.utf8))
    }
    private func block(_ id: String, _ text: String, _ start: Int = 1, _ end: Int? = nil, heading: [String] = ["Plan"]) -> ReviewRenderedBlock {
        .init(id: id, text: ReviewBytes(text), source: .init(startLine: start, endLine: end ?? start), headingPath: heading)
    }
    private func select(_ start: String, _ lo: Int, _ end: String, _ hi: Int) -> ReviewTextSelection {
        .init(start: .init(blockID: start, offset: lo), end: .init(blockID: end, offset: hi))
    }
    private func mark(_ locator: String = "svg#chart", tag: String = "svg", excerpt: String = "hourly refusals") -> ReviewMarkedElement {
        .init(locator: locator, tag: tag, excerpt: excerpt, box: .init(x: 22, y: 132, width: 398, height: 104))
    }
    func testNoTargetIsRequestBoundPayloadFreeAndCannotBecomeAnAnchor() throws {
        let message = ReviewPageMessage(type: "noTarget", requestID: "r1")
        let bytes = try JSONEncoder().encode(message)
        XCTAssertEqual(try DocumentReviewPageContract.decode(bytes, expectedRequestID: "r1"), message)
        XCTAssertThrowsError(try DocumentReviewPageContract.decode(bytes, expectedRequestID: "stale"))
        XCTAssertThrowsError(try DocumentReviewPageContract.anchor(message, document: identity(kind: .html)))
        for extra in ["element", "blocks", "selection", "quote", "comment"] {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            root[extra] = NSNull()
            XCTAssertThrowsError(try DocumentReviewPageContract.decode(JSONSerialization.data(withJSONObject: root), expectedRequestID: "r1"))
        }
        var future = message; future.version = 2
        XCTAssertThrowsError(try DocumentReviewPageContract.decode(JSONEncoder().encode(future), expectedRequestID: "r1"))
    }

    func testCompactPageSelectionWithLargeUnselectedBlocksAnchors() throws {
        let value = String(repeating: "x", count: 1_000)
        let encoded = Data(value.utf8).base64EncodedString()
        let wire = try JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "selection", "requestID": "r",
            "blocks": (0..<200).map { ["id": "p\($0)", "text": ["bytes": encoded]] },
            "selection": ["start": ["blockID": "p199", "offset": 0], "end": ["blockID": "p199", "offset": 1]],
            "quote": "x"
        ])
        let message = try DocumentReviewPageContract.decode(wire, expectedRequestID: "r")
        XCTAssertGreaterThan(try JSONEncoder().encode(message).count, 393_216)
        let document = try identity(kind: .html)
        let anchor = try DocumentReviewPageContract.anchor(message, document: document)
        XCTAssertEqual(anchor.document?.quote.text, "x")
        XCTAssertEqual(anchor.document?.position, 199_199)

        var forged = message; forged.quote = "y"
        XCTAssertThrowsError(try DocumentReviewPageContract.anchor(forged, document: document))
        forged = message; forged.blocks?[0].source = .init(startLine: 1, endLine: 1)
        XCTAssertThrowsError(try DocumentReviewPageContract.anchor(forged, document: document))
    }

    func testFingerprintUsesExactBytesIncludingCRLFAndNonUTF8() throws {
        XCTAssertEqual(try DocumentReviewCodec.revision(Data()), "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertNotEqual(try DocumentReviewCodec.revision(Data("a\n".utf8)), try DocumentReviewCodec.revision(Data("a\r\n".utf8)))
        XCTAssertNotEqual(try DocumentReviewCodec.revision(Data([255])), try DocumentReviewCodec.revision(Data([254])))
        XCTAssertThrowsError(try DocumentReviewCodec.revision(Data(repeating: 0, count: DocumentReviewLimits.sourceBytes + 1)))
    }
    func testIdentityAndStorageIsolationAndRevisionIndependence() throws {
        let a = try identity("old"), b = try identity("new")
        XCTAssertEqual(try DocumentReviewCodec.storageKey(host: "h", document: a), try DocumentReviewCodec.storageKey(host: "h", document: b))
        XCTAssertNotEqual(try DocumentReviewCodec.storageKey(host: "h", document: a), try DocumentReviewCodec.storageKey(host: "other", document: a))
        var other = a; other.path = ReviewBytes("/docs/other.md")
        XCTAssertNotEqual(try DocumentReviewCodec.storageKey(host: "h", document: a), try DocumentReviewCodec.storageKey(host: "h", document: other))
        XCTAssertThrowsError(try DocumentReviewCodec.identity(path: ReviewBytes("relative"), kind: .text, contents: Data()))
        XCTAssertThrowsError(try DocumentReviewCodec.identity(address: "javascript:alert(1)", kind: .html, contents: Data()))
        XCTAssertThrowsError(try DocumentReviewCodec.identity(path: ReviewBytes("/a"), address: "http://h/", kind: .html, contents: Data()))
        XCTAssertThrowsError(try DocumentReviewCodec.identity(address: "https://u:p@h/", kind: .html, contents: Data()))
    }
    func testSelectionAcrossParagraphsListsAndTableCellsKeepsEachHeading() throws {
        let blocks = [block("p", "Goal: safer sign-in", 7, 8), block("li", "Count per account", 12, heading: ["Plan", "Approach"]),
                      block("td1", "/login", 24, heading: ["Plan", "Limits"]), block("td2", "5 attempts", 24, heading: ["Plan", "Limits"])]
        let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: blocks, selection: select("p", 6, "td2", 1))
        XCTAssertEqual(a.document?.quote.text, "safer sign-in Count per account /login 5")
        XCTAssertEqual(a.startLine, 7); XCTAssertEqual(a.endLine, 24)
        XCTAssertEqual(a.document?.blocks.map(\.id), ["p", "li", "td1", "td2"])
        XCTAssertEqual(a.document?.blocks.last?.headingPath, ["Plan", "Limits"])
        XCTAssertTrue(a.document!.blocks.allSatisfy { $0.text.bytes.isEmpty })
    }
    func testInitialRepeatedWordMapsExactUserSelectionAndEmptyBlocks() throws {
        for text in ["a a", "a    a", " a \r\n a"] {
            let start = text.utf8.count - 1
            let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", text)], selection: select("p", start, "p", start + 1))
            XCTAssertEqual(a.document?.position, 2, text)
        }
        let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("a", "one"), block("empty", " \n"), block("b", "two")], selection: select("a", 0, "b", 3))
        XCTAssertEqual(a.document?.quote.text, "one two")
    }
    func testSelectionRefusesInvalidScalarOffsetsRangesAndMissingMarkdownSources() throws {
        let blocks = [block("p", "é yes")]
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: blocks, selection: select("p", 1, "p", 2)))
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: blocks, selection: select("p", 0, "p", 0)))
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: blocks, selection: select("missing", 0, "p", 2)))
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: [ReviewRenderedBlock(id: "p", text: ReviewBytes("yes"))], selection: select("p", 0, "p", 3)))
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", "a"), block("p", "b")], selection: select("p", 0, "p", 1)))
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", String(repeating: "x", count: 16385))], selection: select("p", 0, "p", 16385)))
    }
    func testMarkdownNearestSourceLineThenPositionThenLowerOccurrence() throws {
        let old = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("old", "phrase", 10)], selection: select("old", 0, "old", 6))
        let moved = try DocumentReviewAnchoring.reanchor(old, document: identity(), blocks: [block("a", "phrase", 1), block("b", "phrase", 11)])
        XCTAssertEqual(moved.state, "moved"); XCTAssertEqual(moved.anchor.startLine, 11)
        let tie = try DocumentReviewAnchoring.reanchor(old, document: identity(), blocks: [block("a", "phrase", 9), block("b", "phrase", 11)])
        XCTAssertEqual(tie.anchor.startLine, 9)
        let same = try DocumentReviewAnchoring.reanchor(old, document: identity(), blocks: [block("old", "phrase", 10)])
        XCTAssertEqual(same.state, "anchored")
    }
    func testReanchorAcrossChangedBlockBoundariesAndHeadings() throws {
        let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", "one two", 3)], selection: select("p", 0, "p", 7))
        let r = try DocumentReviewAnchoring.reanchor(a, document: identity(), blocks: [block("a", "one", 7), block("b", "two", 8, heading: ["New"])])
        XCTAssertEqual(r.anchor.document?.quote.text, "one two"); XCTAssertEqual(r.anchor.startLine, 7); XCTAssertEqual(r.anchor.endLine, 8)
        XCTAssertEqual(r.anchor.document?.blocks.last?.headingPath, ["New"])
    }
    func testRepeatedMarkdownQuoteFollowsItsSectionAfterReorder() throws {
        let quote = "Run the checks"
        func paragraph(_ line: Int, _ section: String) -> ReviewRenderedBlock {
            block("p\(line)", quote, line, heading: ["Deploy", section])
        }
        let d = try identity()
        let original = [paragraph(2, "Staging"), paragraph(4, "Production")]
        let a = try DocumentReviewAnchoring.selection(document: d, blocks: original,
            selection: select("p4", 0, "p4", quote.utf8.count))
        let moved = try DocumentReviewAnchoring.reanchor(a, document: d, blocks: [paragraph(2, "Production"), paragraph(4, "Staging")])
        XCTAssertEqual(moved.state, "moved")
        XCTAssertEqual(moved.anchor.startLine, 2)
        XCTAssertEqual(moved.anchor.document?.blocks.first?.headingPath, ["Deploy", "Production"])
        let lost = try DocumentReviewAnchoring.reanchor(a, document: d, blocks: [paragraph(2, "Staging"), paragraph(4, "Dev")])
        XCTAssertEqual(lost.state, "missing")
        XCTAssertEqual(lost.anchor, a)
    }
    func testRepeatedCrossBlockQuoteUsesInteriorHeadingsAcrossBlockSplits() throws {
        func section(_ line: Int, _ middle: String, split: Bool = false) -> [ReviewRenderedBlock] {
            var blocks = [block("p\(line)", "first", line, heading: ["A"])]
            if split {
                blocks += [block("m\(line)", "middle", line + 1, heading: [middle]),
                           block("n\(line)", "words", line + 2, heading: [middle])]
            } else { blocks.append(block("m\(line)", "middle words", line + 1, heading: [middle])) }
            blocks.append(block("e\(line)", "last", line + 3, heading: ["Z"]))
            return blocks
        }
        let d = try identity()
        let a = try DocumentReviewAnchoring.selection(document: d, blocks: section(1, "Other") + section(5, "Saved"),
                                                       selection: select("p5", 0, "e5", 4))
        let moved = try DocumentReviewAnchoring.reanchor(a, document: d, blocks: section(1, "Saved", split: true) + section(5, "Other"))
        XCTAssertEqual(moved.anchor.startLine, 1)
        XCTAssertEqual(moved.anchor.endLine, 4)
    }
    func testDenseRepeatedPhraseReanchorIsBoundedAndNearest() throws {
        let text = String(repeating: "x ", count: 100_000)
        let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", text)], selection: select("p", 199_998, "p", 199_999))
        let r = try DocumentReviewAnchoring.reanchor(a, document: identity(), blocks: [block("p", text)])
        XCTAssertEqual(r.anchor.document?.position, 199_998)
    }
    func testMissingCommentsKeepQuoteTextIDAndSentTimeThenRecover() throws {
        let a = try DocumentReviewAnchoring.selection(document: identity(), blocks: [block("p", "per account")], selection: select("p", 0, "p", 11))
        let c = ReviewComment(id: "c1", anchor: a, text: "count differently", sentAt: time)
        let missing = try DocumentReviewAnchoring.reanchorComments([c], document: identity(), blocks: [block("p", "per address")])
        XCTAssertEqual(missing[0].placement, "noLongerOnPage"); XCTAssertEqual(missing[0].anchor, a)
        XCTAssertEqual(missing[0].sentAt, time); XCTAssertEqual(missing[0].id, "c1"); XCTAssertEqual(missing[0].text, c.text)
        let found = try DocumentReviewAnchoring.reanchorComments(missing, document: identity(), blocks: [block("p", "per account")])
        XCTAssertEqual(found[0].placement, "onPage")
    }
    func testHTMLSourceLinesOnlyForExactlyOneLiteralOccurrence() throws {
        let raw = "<p>hello words</p>\r\n<p>other</p>", blocks = [ReviewRenderedBlock(id: "p", text: ReviewBytes("hello words"))]
        let d = try identity(raw, kind: .html)
        let a = try DocumentReviewAnchoring.selection(document: d, blocks: blocks, selection: select("p", 6, "p", 11), contents: Data(raw.utf8))
        XCTAssertEqual(a.startLine, 1); XCTAssertTrue(a.document!.blocks.isEmpty)
        let duplicate = raw + "words"
        let b = try DocumentReviewAnchoring.selection(document: identity(duplicate, kind: .html), blocks: blocks, selection: select("p", 6, "p", 11), contents: Data(duplicate.utf8))
        XCTAssertEqual(b.startLine, 0)
        let forwarded = try DocumentReviewAnchoring.selection(document: identity(raw, kind: .html, address: true), blocks: blocks, selection: select("p", 6, "p", 11), contents: Data(raw.utf8))
        XCTAssertEqual(forwarded.startLine, 0)
        let encoded = "<p>hello &amp; words</p>"
        let entities = try DocumentReviewAnchoring.selection(document: identity(encoded, kind: .html), blocks: [ReviewRenderedBlock(id: "p", text: ReviewBytes("hello & words"))], selection: select("p", 0, "p", 13), contents: Data(encoded.utf8))
        XCTAssertEqual(entities.startLine, 0)
    }
    func testHTMLNearestRenderedPositionAndTieChoosesLower() throws {
        let d = try identity(kind: .html, address: true)
        let a = try DocumentReviewAnchoring.selection(document: d, blocks: [ReviewRenderedBlock(id: "p", text: ReviewBytes("xxa"))], selection: select("p", 2, "p", 3))
        let r = try DocumentReviewAnchoring.reanchor(a, document: d, blocks: [ReviewRenderedBlock(id: "p", text: ReviewBytes("a x a"))])
        XCTAssertEqual(r.anchor.document?.position, 0)
    }
    func testRawLineAnchorsPreserveCRLFNonUTF8AndFinalLF() throws {
        let bytes = Data([255,13,10,97,13,10,254])
        let d = try DocumentReviewCodec.identity(path: ReviewBytes(Data([47,255])), kind: .text, contents: bytes)
        let a = try DocumentReviewAnchoring.lines(document: d, contents: bytes, range: .init(startLine: 1, endLine: 2))
        XCTAssertEqual(a.document?.quote.bytes, bytes.prefix(6)); XCTAssertEqual(a.quotedLines[0].bytes, Data([255,13]))
        let changed = Data([120,10]) + bytes
        let next = try DocumentReviewCodec.identity(path: d.path, kind: .text, contents: changed)
        let moved = try DocumentReviewAnchoring.reanchor(a, document: next, contents: changed)
        XCTAssertEqual(moved.anchor.startLine, 2); XCTAssertEqual(moved.anchor.endLine, 3)
        let lf = Data([255,10,97,10,254]), lfDoc = try DocumentReviewCodec.identity(path: d.path, kind: .text, contents: lf)
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(a, document: lfDoc, contents: lf).state, "missing")
    }
    func testRepeatedLinesPreferNearestLineAndLowerTie() throws {
        let original = "x\nneedle\nx\n", d = try identity(original, kind: .text)
        let a = try DocumentReviewAnchoring.lines(document: d, contents: Data(original.utf8), range: .init(startLine: 2, endLine: 2))
        let changed = "needle\nx\nneedle\n"
        let r = try DocumentReviewAnchoring.reanchor(a, document: identity(changed, kind: .text), contents: Data(changed.utf8))
        XCTAssertEqual(r.anchor.startLine, 1)
        let tail = try DocumentReviewAnchoring.lines(document: identity("tail", kind: .text), contents: Data("tail".utf8), range: .init(startLine: 1, endLine: 1))
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(tail, document: identity("tail\n", kind: .text), contents: Data("tail\n".utf8)).state, "missing")
    }
    func testMarkdownSourceAndRenderedViewsShareCommentAndStorage() throws {
        let source = "# Plan\n\n**foo**\n", d = try identity(source)
        let a = try DocumentReviewAnchoring.lines(document: d, contents: Data(source.utf8), range: .init(startLine: 3, endLine: 3))
        let comment = ReviewComment(id: "same", anchor: a, text: "change foo")
        XCTAssertEqual(try DocumentReviewAnchoring.renderedBlockIDs(comment.anchor, blocks: [block("heading", "Plan", 1), block("paragraph", "foo", 3)]), ["paragraph"])
        XCTAssertEqual(comment.anchor.document?.quote.text, "**foo**\n")
        XCTAssertThrowsError(try DocumentReviewPageContract.pins([comment])) // native Markdown uses source projection
    }
    func testFingerprintMismatchRefusesMixedSnapshots() throws {
        let d = try identity("old", kind: .text)
        XCTAssertThrowsError(try DocumentReviewAnchoring.lines(document: d, contents: Data("new".utf8), range: .init(startLine: 1, endLine: 1)))
        let html = try identity("old", kind: .html)
        XCTAssertThrowsError(try DocumentReviewAnchoring.selection(document: html, blocks: [ReviewRenderedBlock(id: "p", text: ReviewBytes("new"))], selection: select("p", 0, "p", 3), contents: Data("new".utf8)))
    }
    func testElementLocatorThenTagExcerptAndDuplicateRefusalKeepsOriginalCrop() throws {
        let d = try identity(kind: .html), a = try DocumentReviewAnchoring.element(document: d, element: mark())
        var newer = mark(); newer.locator = "main > svg#new"
        let located = try DocumentReviewAnchoring.reanchor(a, document: d, elements: [newer])
        XCTAssertEqual(located.state, "moved"); XCTAssertNil(located.anchor.document?.element?.box)
        newer.locator = "main > svg:nth-of-type(2)"
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(a, document: d, elements: [newer]).anchor.document?.element?.locator, newer.locator)
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(a, document: d, elements: [newer, newer]).state, "missing")
        newer.tag = "canvas"
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(a, document: d, elements: [newer]).state, "missing")
    }
    func testPositionalHTMLButtonRequiresUniqueCorroborationAfterSiblingInsertion() throws {
        let d = try identity(kind: .html)
        func button(_ index: Int, _ label: String) -> ReviewMarkedElement {
            mark("main#actions > button:nth-of-type(\(index))", tag: "button", excerpt: label)
        }
        let a = try DocumentReviewAnchoring.element(document: d, element: button(2, "Publish"))
        let shifted = button(3, "Publish")
        let moved = try DocumentReviewAnchoring.reanchor(a, document: d, elements: [button(2, "Preview"), shifted])
        XCTAssertEqual(moved.state, "moved")
        XCTAssertEqual(moved.anchor.document?.element?.locator, shifted.locator)
        for candidates in [[button(2, "Publish"), shifted], [button(3, "Preview"), shifted], [button(2, "Preview")]] {
            let lost = try DocumentReviewAnchoring.reanchor(a, document: d, elements: candidates)
            XCTAssertEqual(lost.state, "missing")
            XCTAssertEqual(lost.anchor, a)
        }
        let unnamed = try DocumentReviewAnchoring.element(document: d, element: button(2, ""))
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(unnamed, document: d, elements: [button(2, "")]).state, "missing")
        let id = try DocumentReviewAnchoring.element(document: d, element: mark("button#publish", tag: "button", excerpt: "Publish"))
        XCTAssertEqual(try DocumentReviewAnchoring.reanchor(id, document: d, elements: [mark("button#publish", tag: "button", excerpt: "Send")]).state, "moved")
    }
    func testPositionalHTMLImageUsesItsSourceToDistinguishIdenticalAltText() throws {
        let d = try identity(kind: .html)
        func image(_ index: Int, _ src: String) -> ReviewMarkedElement {
            .init(locator: "img:nth-of-type(\(index))", tag: "img", alt: "Chart", src: src)
        }
        let a = try DocumentReviewAnchoring.element(document: d, element: image(1, "sales.svg"))
        let moved = try DocumentReviewAnchoring.reanchor(a, document: d, elements: [image(1, "cost.svg"), image(2, "sales.svg")])
        XCTAssertEqual(moved.anchor.document?.element, image(2, "sales.svg"))
    }
    func testMarkdownImageMarkRetainsNativeSourceAndHeadingMetadata() throws {
        var e = mark("image-block-9", tag: "img")
        e.source = .init(startLine: 9, endLine: 9); e.headingPath = ["Plan", "Flow"]
        let d = try identity(), a = try DocumentReviewAnchoring.element(document: d, element: e)
        XCTAssertEqual(a.startLine, 9); XCTAssertEqual(a.document?.element?.headingPath, ["Plan", "Flow"])
        e.source = .init(startLine: 12, endLine: 12)
        let moved = try DocumentReviewAnchoring.reanchor(a, document: d, elements: [e])
        XCTAssertEqual(moved.anchor.startLine, 12)
        XCTAssertEqual(try DocumentReviewAnchoring.renderedBlockIDs(moved.anchor, blocks: [block("image", "flow", 12)]), ["image"])
        XCTAssertThrowsError(try DocumentReviewAnchoring.element(document: identity(kind: .html), element: e))
    }
    func testEveryStageOneElementAndBounds() throws {
        for tag in DocumentReviewPageContract.tags { XCTAssertEqual(try DocumentReviewPageContract.element(mark(tag: tag)).tag, tag) }
        XCTAssertEqual(try DocumentReviewPageContract.element(mark(tag: "SVG", excerpt: "a \n b")).excerpt, "a b")
        XCTAssertThrowsError(try DocumentReviewPageContract.element(mark(tag: "iframe")))
        var e = mark(); e.box!.width = .infinity
        XCTAssertThrowsError(try DocumentReviewPageContract.element(e)); e.box!.width = 0
        XCTAssertThrowsError(try DocumentReviewPageContract.element(e)); e.box!.width = 1; e.locator = String(repeating: "x", count: 2049)
        XCTAssertThrowsError(try DocumentReviewPageContract.element(e))
    }
    private func pageSelection() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "type": "selection", "requestID": "r1", "blocks": [["id": "p", "text": ["bytes": Data("a a".utf8).base64EncodedString()]]],
            "selection": ["start": ["blockID": "p", "offset": 2], "end": ["blockID": "p", "offset": 3]], "quote": "a"])
    }
    func testUntrustedPageSelectionDecodeAndTypedAnchorRoundTrip() throws {
        let m = try DocumentReviewPageContract.decode(pageSelection(), expectedRequestID: "r1")
        XCTAssertEqual(m.blocks?.first?.headingPath, [])
        let a = try DocumentReviewPageContract.anchor(m, document: identity(kind: .html))
        XCTAssertEqual(a.document?.position, 2)
        XCTAssertThrowsError(try DocumentReviewPageContract.decode(pageSelection(), expectedRequestID: "other"))
    }
    func testPageUnknownFieldsHeadingsOffsetsAndVersionsRefused() throws {
        var root = try JSONSerialization.jsonObject(with: pageSelection()) as! [String: Any]
        for (key, value) in [("comment", "secret" as Any), ("version", 2), ("quote", "different")] {
            var r = root; r[key] = value
            XCTAssertThrowsError(try DocumentReviewPageContract.decode(JSONSerialization.data(withJSONObject: r), expectedRequestID: "r1"))
        }
        root["blocks"] = [["id": "p", "text": ["bytes": "YSBh"], "headingPath": ["forged"]]]
        XCTAssertThrowsError(try DocumentReviewPageContract.decode(JSONSerialization.data(withJSONObject: root), expectedRequestID: "r1"))
        let safe = ReviewPageMessage(type: "element", requestID: "r1", element: mark())
        XCTAssertEqual(try DocumentReviewPageContract.anchor(safe, document: identity(kind: .html)).document?.element?.tag, "svg")
    }
    func testPinProjectionNeverContainsCommentTextTimesOrSavedIDs() throws {
        let a = try DocumentReviewAnchoring.element(document: identity(kind: .html), element: mark())
        let c = ReviewComment(id: "private-id", anchor: a, text: "private user's note", sentAt: time)
        let pins = try DocumentReviewPageContract.pins([c])
        let json = String(decoding: try JSONEncoder().encode(pins), as: UTF8.self)
        XCTAssertFalse(json.contains(c.text)); XCTAssertFalse(json.contains(c.id)); XCTAssertFalse(json.contains(time)); XCTAssertFalse(json.contains("box"))
        XCTAssertEqual(pins.pins.first?.token, 1)
        var gone = c; gone.placement = "noLongerOnPage"
        XCTAssertTrue(try DocumentReviewPageContract.pins([gone]).pins.isEmpty)
    }
    func testDocumentJSONRoundTripUnknownVersion() throws {
        let d = try identity("line\n", kind: .text)
        let a = try DocumentReviewAnchoring.lines(document: d, contents: Data("line\n".utf8), range: .init(startLine: 1, endLine: 1))
        let c = ReviewComment(id: "c1", anchor: a, text: "check", sentAt: time, placement: "noLongerOnPage", firstSavedAt: time)
        let document = DocumentReviewDocument(document: d, savedAt: time, summary: "overall", comments: [c])
        let bytes = try document.json(), raw = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        XCTAssertEqual(raw["kind"] as? String, "tessera.document-review")
        XCTAssertEqual((raw["comments"] as? [[String: Any]])?.first?["first_saved_at"] as? String, time)
        XCTAssertNil((raw["comments"] as? [[String: Any]])?.first?["text"])
        XCTAssertEqual(try DocumentReviewCodec.decodeDocument(bytes), document)
        var wrong = raw; wrong["version"] = 2
        XCTAssertThrowsError(try DocumentReviewCodec.decodeDocument(JSONSerialization.data(withJSONObject: wrong)))
    }
    func testDocumentBoundsDuplicateIDsEmptyTextAndUnknownPlacement() throws {
        let d = try identity("line", kind: .text), a = try DocumentReviewAnchoring.lines(document: d, contents: Data("line".utf8), range: .init(startLine: 1, endLine: 1))
        let c = ReviewComment(id: "c", anchor: a, text: "check", firstSavedAt: time)
        XCTAssertThrowsError(try DocumentReviewDocument(document: d, savedAt: time, comments: [c, c]).json())
        var empty = c; empty.text = "  "
        XCTAssertThrowsError(try DocumentReviewDocument(document: d, savedAt: time, comments: [empty]).json())
        var invalid = c; invalid.placement = "discarded"
        XCTAssertThrowsError(try DocumentReviewDocument(document: d, savedAt: time, comments: [invalid]).json())
        let large = (0..<128).map { ReviewComment(id: "c\($0)", anchor: a, text: String(repeating: "x", count: 16384), firstSavedAt: time) }
        XCTAssertThrowsError(try DocumentReviewDocument(document: d, savedAt: time, comments: large).json())
    }
    func testChangesetEncodingAndPointerRemainByteCompatible() throws {
        let a = ReviewAnchor(path: ReviewBytes("f"), startLine: 1, endLine: 1, quotedLines: [ReviewBytes("line")])
        let d = ChangesetReviewDocument(workingTree: ReviewBytes("/repo"), branch: "main", headCommit: nil, createdAt: time, comments: [ReviewComment(id: "c", anchor: a, text: "check")])
        let json = String(decoding: try d.json(), as: UTF8.self)
        XCTAssertFalse(json.contains("\"document\"")); XCTAssertFalse(json.contains("sentAt")); XCTAssertFalse(json.contains("placement"))
        XCTAssertEqual(try ReviewDelivery.pointer(path: "/tmp/review.json"), "Review comments: \"/tmp/review.json\" (tessera.changeset-review v1).")
        XCTAssertNil(try ReviewDelivery.write(d, timestamp: "t", nonce: "n").stdin)
        var mixed = d; mixed.comments[0].sentAt = time
        XCTAssertThrowsError(try mixed.json()) // v1 may not gain document-only keys
    }
}
