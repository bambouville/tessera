import XCTest
@testable import TesseraAgentCore

final class AgentCodexAttachmentTests: XCTestCase {
    private func quoted(_ path: String) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try! encoder.encode(path), as: UTF8.self)
    }
    private func paste(_ value: String) -> String { "\u{1b}[200~" + value + "\u{1b}[201~" }

    func testImagesHaveIndependentPasteEventsAndProseKeepsItsExactBytes() throws {
        let first = "/tmp/a 'quoted' screenshot.png"
        let second = "/tmp/écran \\ $b.JPG"
        let text = "Compare these\n" + quoted(first) + "\n" + quoted(second) + "\nThanks"
        let plan = try XCTUnwrap(AgentTextInsertion.codexImages(provider: "codex", text: text))
        XCTAssertEqual(plan.paths, [first, second])
        XCTAssertEqual(plan.submittedText, "Compare these\n[Image #1] \n[Image #2] \nThanks")
        let actual = try XCTUnwrap(AgentTextInsertion.bytes(provider: "codex", text: text, bracketedPasteEnabled: false))
        let expected = paste("Compare these\n") + paste("'/tmp/a '\\''quoted'\\'' screenshot.png'") + paste("\n") + paste("'/tmp/écran \\ $b.JPG'") + paste("\n") + paste("Thanks")
        XCTAssertEqual(String(decoding: actual, as: UTF8.self), expected)
        XCTAssertEqual(AgentTextInsertion.bytes(provider: "codex", text: text, bracketedPasteEnabled: true), actual)
    }

    func testNonImagesAndOtherProvidersRetainTheirExistingInsertion() throws {
        for text in ["Describe \"/tmp/a.png\"", quoted("/tmp/a.pdf"), quoted("/tmp/a.heic"), quoted("relative.png"), "\"/tmp/a.png", "'/tmp/a.png'", "prose\nnot a path.png", quoted("/tmp/a.png") + "suffix"] {
            XCTAssertNil(AgentTextInsertion.codexImages(provider: "codex", text: text))
            XCTAssertEqual(AgentTextInsertion.bytes(provider: "codex", text: text, bracketedPasteEnabled: false), Data(paste(text).utf8))
        }
        XCTAssertNil(AgentTextInsertion.codexImages(provider: "claude", text: quoted("/tmp/a.png")))
        XCTAssertEqual(AgentTextInsertion.bytes(provider: "claude", text: quoted("/tmp/a.png"), bracketedPasteEnabled: false), Data(paste(quoted("/tmp/a.png")).utf8))
    }

    func testSameLineImageAndCaptionUseSeparatePastesAndMatchReceipt() throws {
        let path = #"/tmp/a 'quoted' "pixel".png"#
        let caption = "Reply X exactly."
        let text = quoted(path) + " " + caption
        let image = AgentBlock.attachment(name: "Image", mediaType: "image")
        let opening = "<image name=[Image #1] path=\"\(path)\">"
        let plan = AgentTextInsertion.codexImages(provider: "codex", text: text)
        XCTAssertEqual(plan?.paths, [path])
        XCTAssertEqual(plan?.submittedText, "[Image #1] " + caption)
        XCTAssertEqual(AgentTextInsertion.bytes(provider: "codex", text: text, bracketedPasteEnabled: false),
                       Data((paste(#"'/tmp/a '\''quoted'\'' "pixel".png'"#) + paste(caption)).utf8))
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: text,
            blocks: [.text(opening), image, .text("</image>"), .text("[Image #1] " + caption)]))
    }

    func testWindowsImagePasteUsesActualBackslashesAfterJSONDecoding() throws {
        for path in [#"C:\Users\Alice\a screenshot.png"#, #"\\server\share\shot.png"#] {
            let bytes = try XCTUnwrap(AgentTextInsertion.bytes(provider: "codex", text: quoted(path), bracketedPasteEnabled: false))
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), paste("\"" + path + "\""))
        }
    }

    func testLongProseStaysExpandedAndOverlongImagePasteFailsClosed() throws {
        let prose = String(repeating: "é", count: 1_200)
        let bytes = try XCTUnwrap(AgentTextInsertion.bytes(provider: "codex", text: prose + "\n" + quoted("/tmp/a.png"), bracketedPasteEnabled: false))
        let events = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\u{1b}[200~").dropFirst().map { String($0.dropLast(6)) }
        XCTAssertEqual(events.dropLast().joined(), prose + "\n")
        XCTAssertTrue(events.dropLast().allSatisfy { $0.count <= 256 })
        XCTAssertEqual(events.last, "'/tmp/a.png'")
        XCTAssertNil(AgentTextInsertion.bytes(provider: "codex", text: quoted("/tmp/" + String(repeating: "a", count: 1_000) + ".png"), bracketedPasteEnabled: false))
    }

    func testAttachmentGuardRequiresCompleteTransformedDraft() {
        let text = "Inspect /tmp/a.png and call it [Image #1]\n" + quoted("/tmp/a.png")
        func assess(_ rows: [String]) -> AgentComposerEvidence.Safety {
            AgentComposerEvidence.safety(provider: "codex", visibleText: rows.joined(separator: "\n") + "\n\ngpt-5.4 default · /tmp",
                cursorRow: rows.count - 1, cursorVisible: true, requireEmpty: false, queueWhenWorking: true, text: text)
        }
        XCTAssertEqual(assess(["› Inspect /tmp/a.png and call it [Image #1]", "  [Image #1] "]), .readyTab)
        XCTAssertEqual(assess(["› [Image #1]"]), .unavailable)
        XCTAssertEqual(assess(["› Inspect /tmp/a.png and call it [Image #1]", "  \"/tmp/a.png\""]), .unavailable)
        XCTAssertEqual(assess(["› Inspect /tmp/a.png and call it [Image #1]", "  [Image #2]"]), .unavailable)
        XCTAssertEqual(assess(["› Inspect /tmp/a.png and call it [Image #1]", "  [Image #1] extra"]), .unavailable)
    }

    func testReceiptNeedsImageContentExactPathAndExactProse() {
        let text = "Describe\n" + quoted("/tmp/a.png")
        let blocks: [AgentBlock] = [.text("<image name=[Image #1] path=\"/tmp/a.png\">"), .attachment(name: "Image", mediaType: "image"), .text("</image>"), .text("Describe\n[Image #1]")]
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: text, blocks: blocks))
        var oldProjector = blocks; oldProjector[1] = .unknown(type: "input_image")
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: text, blocks: oldProjector))
        for replacement in [AgentBlock.text("image content omitted because it could not be processed"), .unknown(type: "input_text")] {
            var wrong = blocks; wrong[1] = replacement
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: text, blocks: wrong))
        }
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: text, blocks: [.text("Describe\n[Image #1]")]))
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: text.replacingOccurrences(of: "a.png", with: "b.png"), blocks: blocks))
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: text.replacingOccurrences(of: "Describe", with: "Different"), blocks: blocks))

        let twoImages = text + "\n" + quoted("/tmp/b.png")
        let joined = [blocks[0], blocks[1], .text("</image><image name=[Image #2] path=\"/tmp/b.png\">"),
                      blocks[1], .text("</image>Describe\n[Image #1] \n[Image #2]")]
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: twoImages, blocks: joined))
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: twoImages, blocks: joined + [blocks[1]]))
    }

    func testCanonicalImageReceiptSettlesOutgoingAcrossAppend() async throws {
        let core = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "image-receipt")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1, incarnation: AgentIncarnationToken("image")!,
            transport: .sshTmux, tmuxSession: "test", windowID: "@1", paneID: "%1", agentPID: 42, capabilities: [.observe, .send, .tmux])
        await core.register(.init(id: id, providerName: "Codex", availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let boundary = AgentProjectionPage(sourceIdentity: "codex-images1:1:2:0:1", records: [], cursor: nil, hasMore: false, summary: .object(["receiptByteOffset": .string("0")]))!
        _ = await core.apply(page: boundary, to: id)
        let text = "Describe\n" + quoted("/tmp/a.png")
        let lease = try await core.acquireLease(threadID: id, action: .send, binding: binding,
            textRequest: AgentTextSendRequest(threadID: id, binding: binding, text: text, queueWhenWorking: false)!)
        try await core.armOutgoing(lease, freshPage: boundary)
        try await core.markOutgoingDispatched(lease)
        await core.releaseLease(lease, result: .verified)
        let blocks: [AgentJSONValue] = [
            .object(["type": .string("text"), "text": .string("<image name=[Image #1] path=\"/tmp/a.png\">")]),
            .object(["type": .string("attachment"), "name": .string("Image"), "mediaType": .string("image")]),
            .object(["type": .string("text"), "text": .string("</image>")]),
            .object(["type": .string("text"), "text": .string("Describe\n[Image #1]")])
        ]
        let record = AgentProjectionRecord(sequence: 0, recordID: "image", record: .object(["type": .string("message"), "provider": .string("codex"), "role": .string("user"), "blocks": .array(blocks)]), sourceOffset: 0, sourceHash: String(repeating: "a", count: 64))!
        _ = await core.apply(page: AgentProjectionPage(sourceIdentity: "codex-images1:1:2:1000:2", records: [record], cursor: nil, hasMore: false)!, to: id)
        let snapshot = await core.snapshot(for: id)
        XCTAssertEqual(snapshot?.outgoingMessages?.count, 0)
        XCTAssertEqual(snapshot?.messages.count, 1)
    }

    func testPixelCodexRolloutImageReceiptSettlesPhysicalOutgoing() async throws {
        // The redacted Pixel response_item, with a synthetic one-pixel PNG.
        let row = #"""
        {"timestamp":"2026-11-27T01:27:54.651Z","ordinal":18,"type":"response_item","payload":{"type":"message","id":"msg_01a21a9d-bc1a-7043-83a8-53d7f7a36f18","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=\"/home/dev/.cache/tessera/paste-20261126-202724-0a05.png\">"},{"type":"input_image","image_url":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAADUlEQVR4AQECAP3/AP8BAQEAYIcStQAAAABJRU5ErkJggg==","detail":"high"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"Reply QA-CODEX-IMAGE-300B exactly after receiving this synthetic image.\n[Image #1]"}],"internal_chat_message_metadata_passthrough":{"turn_id":"01a21a9d-bb88-75e0-b128-1d4399378cb3","create_time":1795742874.6509652,"content_item_kinds":["user.text","user.image","user.text","user.text"]}},"metadata":{"retained_source":{"id":{"message_id":"msg_01a21a9d-bc1a-7043-83a8-53d7f7a36f18","turn_id":"01a21a9d-bb88-75e0-b128-1d4399378cb3","role":"user"},"revision":"retained_01a21a9d-bc1b-7420-8ea4-fe57c5de565e","complete":false},"client_authored":false,"user_input_order":2,"mcp_attribution":{"status":"none"}}}
        """#
        let source = try JSONDecoder().decode(AgentJSONValue.self, from: Data(row.utf8))
        let payload = try XCTUnwrap(source.objectValue?["payload"]?.objectValue)
        let content = try XCTUnwrap(payload["content"]?.arrayValue)
        let open = try XCTUnwrap(content[0].objectValue?["text"]?.stringValue)
        let close = try XCTUnwrap(content[2].objectValue?["text"]?.stringValue)
        let submitted = try XCTUnwrap(content[3].objectValue?["text"]?.stringValue)
        let draft = "Reply QA-CODEX-IMAGE-300B exactly after receiving this synthetic image.\n" + quoted("/home/dev/.cache/tessera/paste-20261126-202724-0a05.png")
        XCTAssertEqual(AgentTextInsertion.codexImages(provider: "codex", text: draft)?.submittedText, submitted)

        // The native JSONL projector selects all four user.* items, projects
        // input_image as an attachment, and joins consecutive input_text.
        func textBlock(_ text: String) -> AgentJSONValue { .object(["type": .string("text"), "text": .string(text)]) }
        let record = try XCTUnwrap(AgentProjectionRecord(sequence: 18, recordID: "image", record: .object([
            "type": .string("message"), "provider": .string("codex"), "role": try XCTUnwrap(payload["role"]),
            "blocks": .array([textBlock(open), .object(["type": .string("attachment"), "name": .string("Image"), "mediaType": .string("image")]), textBlock(close + submitted)])
        ]), sourceOffset: 200, receiptSourceIdentity: "jsonl:1:2", receiptSourceOffset: 200))
        let core = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "image-receipt")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1, incarnation: AgentIncarnationToken("image")!,
            transport: .sshTmux, tmuxSession: "test", windowID: "@1", paneID: "%1", agentPID: 42, capabilities: [.observe, .send, .tmux])
        await core.register(.init(id: id, providerName: "Codex", availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let lease = try await core.acquireLease(threadID: id, action: .send, binding: binding,
            textRequest: AgentTextSendRequest(threadID: id, binding: binding, text: draft, queueWhenWorking: false)!)
        try await core.armOutgoing(lease, frontier: AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch",
            provider: .codex, providerSessionID: id.providerSessionID, sourceIdentity: "jsonl:1:2", sourceEnd: 200, consistency: .observedPrefix)!)
        try await core.markOutgoingDispatched(lease)
        try await core.markOutgoingWillSubmit(lease)
        await core.releaseLease(lease, result: .verified)
        let before = await core.snapshot(for: id)
        XCTAssertEqual(before?.outgoingMessages?.first?.status, .awaitingReceipt)
        let result = await core.apply(page: AgentProjectionPage(sourceIdentity: "codex-images1:1:2:2000:2", records: [record], cursor: nil, hasMore: false)!, to: id)
        XCTAssertTrue(result.accepted)
        let after = await core.snapshot(for: id)
        XCTAssertEqual(after?.messages.first?.blocks, [.text(open), .attachment(name: "Image", mediaType: "image"), .text(close + submitted)])
        XCTAssertEqual(after?.outgoingMessages?.first?.status, .observed)
    }

    func testPixelCodexUserMessageItemReceiptSettlesPhysicalOutgoing() async throws {
        // The redacted Pixel item_completed row (ordinal 59). Paginated history
        // projects this UserMessage, not the wrapped response_item before it.
        let row = #"""
        {"timestamp":"2026-11-27T03:08:07.020Z","ordinal":59,"type":"event_msg","payload":{"type":"item_completed","thread_id":"01a21a8e-8256-7db1-be33-a6f47361f9c1","turn_id":"01a21af9-7919-7351-ac9c-daa42882bcc9","item":{"type":"UserMessage","id":"01a21af9-79e9-7ab2-81e2-72ce1d4d68f1","client_id":"7f334bac-9b8d-4919-a7db-719657bed1d3","content":[{"type":"local_image","path":"/home/dev/.cache/tessera/paste-20261126-220733-b049.png"},{"type":"text","text":"Reply QA-CODEX-IMAGE-8CC exactly after receiving this synthetic image.\n[Image #1]","text_elements":[{"byte_range":{"start":71,"end":81},"placeholder":"[Image #1]"}]}]},"started_at_ms":1795748887020,"completed_at_ms":1795748887020}}
        """#
        let source = try JSONDecoder().decode(AgentJSONValue.self, from: Data(row.utf8))
        let content = try XCTUnwrap(source.objectValue?["payload"]?.objectValue?["item"]?.objectValue?["content"]?.arrayValue)
        let path = try XCTUnwrap(content[0].objectValue?["path"]?.stringValue)
        let submitted = try XCTUnwrap(content[1].objectValue?["text"]?.stringValue)
        let draft = "Reply QA-CODEX-IMAGE-8CC exactly after receiving this synthetic image.\n" + quoted(path)
        XCTAssertEqual(AgentTextInsertion.codexImages(provider: "codex", text: draft)?.submittedText, submitted)

        // The native projector maps local_image to an Image attachment and
        // keeps the text item verbatim, in content order.
        let image = AgentBlock.attachment(name: "Image", mediaType: "image")
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: draft, blocks: [image, .text(submitted)]))
        // The legacy user_message event puts the text before its images.
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: draft, blocks: [.text(submitted), image]))
        // Count, text and block kinds stay exact.
        for blocks: [AgentBlock] in [[.text(submitted)], [image, image, .text(submitted)], [image, .text(submitted + " ")],
                                     [image, .text("Reply other.\n[Image #1]")], [image], [image, .text(submitted), image],
                                     [.attachment(name: "a.pdf", mediaType: "application/pdf"), .text(submitted)]] {
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: draft, blocks: blocks), "\(blocks)")
        }
        let two = "Compare\n" + quoted("/tmp/a.png") + "\n" + quoted("/tmp/b.png")
        XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: two, blocks: [image, image, .text("Compare\n[Image #1] \n[Image #2]")]))
        XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: "codex", text: two, blocks: [image, .text("Compare\n[Image #1] \n[Image #2]")]))

        func textBlock(_ text: String) -> AgentJSONValue { .object(["type": .string("text"), "text": .string(text)]) }
        let record = try XCTUnwrap(AgentProjectionRecord(sequence: 59, recordID: "image-item", record: .object([
            "type": .string("message"), "provider": .string("codex"), "role": .string("user"),
            "blocks": .array([.object(["type": .string("attachment"), "name": .string("Image"), "mediaType": .string("image")]), textBlock(submitted)])
        ]), sourceOffset: 200, receiptSourceIdentity: "jsonl:1:2", receiptSourceOffset: 200))
        let core = AgentCenterRuntime()
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "image-item-receipt")!
        let binding = AgentTerminalBinding(liveSessionID: UUID(), carrierGeneration: 1, incarnation: AgentIncarnationToken("image")!,
            transport: .sshTmux, tmuxSession: "test", windowID: "@1", paneID: "%1", agentPID: 42, capabilities: [.observe, .send, .tmux])
        await core.register(.init(id: id, providerName: "Codex", availability: .init(content: true, status: true, actions: true, spawn: false, fork: false, search: true)), binding: binding)
        let lease = try await core.acquireLease(threadID: id, action: .send, binding: binding,
            textRequest: AgentTextSendRequest(threadID: id, binding: binding, text: draft, queueWhenWorking: false)!)
        try await core.armOutgoing(lease, frontier: AgentOutgoingFrontier(actionID: lease.token, serviceEpoch: "epoch",
            provider: .codex, providerSessionID: id.providerSessionID, sourceIdentity: "jsonl:1:2", sourceEnd: 200, consistency: .observedPrefix)!)
        try await core.markOutgoingDispatched(lease)
        try await core.markOutgoingWillSubmit(lease)
        await core.releaseLease(lease, result: .verified)
        let before = await core.snapshot(for: id)
        XCTAssertEqual(before?.outgoingMessages?.first?.status, .awaitingReceipt)
        let result = await core.apply(page: AgentProjectionPage(sourceIdentity: "codex-images1:1:2:2000:2", records: [record], cursor: nil, hasMore: false)!, to: id)
        XCTAssertTrue(result.accepted)
        let after = await core.snapshot(for: id)
        XCTAssertEqual(after?.messages.first?.blocks, [image, .text(submitted)])
        XCTAssertEqual(after?.outgoingMessages?.first?.status, .observed)
    }
}
