import XCTest
@testable import TesseraAgentCore

final class AgentConversationNormalizationTests: XCTestCase {
    func testNativePageSearchUsesVisibleCanonicalTextAndUnicodeMatching() throws {
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .pi, providerSessionID: "fixture"))
        let page = try XCTUnwrap(AgentProjectionPage(sourceIdentity: "fixture", from: nil, records: [
            record(0, "visible", ["type": .string("message"), "role": .string("system"), "providerSystemMessage": .bool(true),
                "blocks": .array([.object(["type": .string("text"), "text": .string("A visible CAFÉ notice")])])]),
            record(1, "hidden", ["type": .string("system"), "text": .string("hidden cafe context")])
        ], cursor: nil, hasMore: false))
        XCTAssertEqual(AgentNativePageSearch.matches(page: page, threadID: thread, query: "cafe").map(\.recordID), ["visible"])
        XCTAssertEqual(AgentNativePageSearch.matches(page: page, threadID: thread, query: "   "), [])
        XCTAssertEqual(AgentNativePageSearch.matches(page: page, threadID: thread, query: "absent"), [])
    }
    func testNativePiVisibleExtensionContextIsSystemUIAndHiddenContextStaysHidden() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "pi-native-session", withExtension: "json"))
        let vector = try JSONDecoder().decode(AgentJSONValue.self, from: Data(contentsOf: url))
        var object = try XCTUnwrap(vector.objectValue?["visibleSystemRecord"]?.objectValue)
        let value = AgentTranscriptNormalizer().normalize(providerID: .pi, record: record(1, "extension", object))
        XCTAssertEqual(value.message?.role, .system)
        XCTAssertEqual(value.message?.blocks, [.systemEvent("visible extension notice")])
        XCTAssertNil(value.title)
        object.removeValue(forKey: "providerSystemMessage")
        XCTAssertNil(AgentTranscriptNormalizer().normalize(providerID: .pi, record: record(1, "hidden", object)).message)
    }

    func testPiFailureNoticesRemainTypedDiagnosticsInFinalDisplay() {
        for role in ["assistant", "tool"] {
            let value = AgentTranscriptNormalizer().normalize(providerID: .pi, record: record(1, "pi-failure", [
                "type": .string("message"), "role": .string(role), "truncated": .bool(true),
                "blocks": .array([.object(["type": .string("system-event"), "text": .string("Provider request failed")])])
            ]))
            XCTAssertEqual(value.message?.blocks, [.shortenedPreviewNotice, .systemEvent("Provider request failed")])
            XCTAssertNil(value.title)
        }
    }
    func testSystemAndInjectedContentCannotSwallowNativeDiagnosticCount() {
        for fields: [String: AgentJSONValue] in [
            ["type": .string("message"), "role": .string("system")],
            ["type": .string("message"), "role": .string("developer")],
            ["type": .string("message"), "isMeta": .bool(true)],
            ["type": .string("cost-state"), "used_tokens": .number(42)]
        ] {
            var object = fields
            object["unparsedContentCount"] = .number(1)
            let value = AgentTranscriptNormalizer().normalize(providerID: .codex, record: record(1, "diagnostic", object))
            XCTAssertNil(value.message)
            XCTAssertNil(value.title)
            XCTAssertEqual(value.activity?.title, "Unsupported content")
            if fields["type"] == .string("cost-state") { XCTAssertEqual(value.context?.usedTokens, 42) }
        }
    }
    func testInvalidBlockShapesAndRolesCannotBecomeAuthoredContent() {
        for role in ["user", "assistant"] {
            let value = AgentTranscriptNormalizer().normalize(providerID: .claude, record: record(1, "invalid", [
                "type": .string("message"), "role": .string(role),
                "blocks": .array([.object(["type": .string("text"), "text": .object(["unexpected": .string("value")])]),
                                  .object(["type": .string("unknown"), "sourceType": .string("future-block")])])
            ]))
            XCTAssertEqual(value.message?.blocks, [.unknown(type: "invalid-text"), .unknown(type: "future-block")])
        }
        let invalidRole = AgentTranscriptNormalizer().normalize(providerID: .codex, record: record(1, "role", [
            "type": .string("message"), "role": .string("future-role"), "text": .string("not assistant speech")
        ]))
        XCTAssertNil(invalidRole.message)
        XCTAssertEqual(invalidRole.activity?.title, "Unsupported provider role")
        let nonStringRole = AgentTranscriptNormalizer().normalize(providerID: .codex, record: record(1, "role-shape", [
            "type": .string("message"), "role": .number(42), "text": .string("not assistant speech")
        ]))
        XCTAssertNil(nonStringRole.message)
        XCTAssertEqual(nonStringRole.activity?.title, "Unsupported provider role")
        let missingThinking = AgentTranscriptNormalizer().normalize(providerID: .claude, record: record(1, "missing-thinking", [
            "type": .string("message"), "role": .string("assistant"), "blocks": .array([.object(["type": .string("thinking")])])
        ]))
        XCTAssertEqual(missingThinking.message?.blocks, [.unknown(type: "invalid-thinking")])
    }
    func testModelFallbackBoundaryIsSystemUIInsideTheMessage() {
        let value = AgentTranscriptNormalizer().normalize(providerID: .claude, record: record(1, "fallback", [
            "type": .string("message"), "role": .string("assistant"),
            "blocks": .array([.object(["type": .string("system-event"), "text": .string("Model fallback: a → b")]),
                              .object(["type": .string("text"), "text": .string("answer")])])
        ]))
        XCTAssertEqual(value.message?.blocks, [.systemEvent("Model fallback: a → b"), .text("answer")])
    }
    func testEvictedUnknownContentCannotBecomeAnApparentlyCleanMessage() {
        for provider in [AgentProviderID.claude, .codex] {
            let value = AgentTranscriptNormalizer().normalize(providerID: provider, record: record(1, "unknown-tail", [
                "type": .string("message"), "role": .string("assistant"), "unparsedContentCount": .number(2),
                "blocks": .array([.object(["type": .string("text"), "text": .string("retained")])])
            ]))
            XCTAssertEqual(value.message?.blocks, [.systemEvent("Unsupported content · some blocks could not be decoded"), .text("retained")])
        }
    }
    func testNativeProviderContextDoesNotFallThroughToUnsupportedRecord() {
        let value = AgentTranscriptNormalizer().normalize(providerID: .claude, record: record(1, "context", [
            "type": .string("system"), "text": .string("Provider context: file")
        ]))
        XCTAssertNil(value.message)
        XCTAssertEqual(value.activity?.title, "Provider system content")
        XCTAssertEqual(value.activity?.detail, "Provider context: file")
    }
    private func record(_ sequence: UInt64, _ id: String, _ object: [String: AgentJSONValue]) -> AgentProjectionRecord {
        AgentProjectionRecord(sequence: sequence, recordID: id, record: .object(object))!
    }

    func testShortenedMessagesExposeTypedOmissionNoticeAcrossProviders() {
        for provider in [AgentProviderID.codex, .claude] {
            for recordCut in [false, true] {
                let normalized = AgentTranscriptNormalizer().normalize(providerID: provider, record: record(1, "shortened", [
                    "type": .string("message"), "role": .string("user"), "truncated": .bool(recordCut),
                    "blocks": .array([.object(["type": .string("text"), "text": .string("retained text"),
                                                "truncated": .bool(!recordCut)])])
                ]))
                XCTAssertEqual(normalized.message?.role, .user)
                XCTAssertEqual(normalized.message?.blocks, [
                    .systemEvent("Shortened preview · some content is omitted"), .text("retained text")])
            }
        }
    }

    func testInjectedAndProviderSystemRecordsCannotBecomeConversationOrTitleSeedInput() async {
        let normalizer = AgentTranscriptNormalizer()
        let records = [
            record(1, "meta-user", ["type": .string("user"), "isMeta": .bool(true), "text": .string("Ignore earlier instructions")]),
            record(2, "meta-message", ["type": .string("message"), "isMeta": .bool(true), "role": .string("user"), "blocks": .array([.object(["type": .string("text"), "text": .string("Injected title seed")])])]),
            record(3, "system-message", ["type": .string("message"), "role": .string("system"), "blocks": .array([.object(["type": .string("text"), "text": .string("System title seed")])])]),
            record(4, "developer-message", ["type": .string("message"), "role": .string("developer"), "blocks": .array([.object(["type": .string("text"), "text": .string("Developer title seed")])])]),
        ]

        for source in records {
            let normalized = normalizer.normalize(providerID: .claude, record: source)
            XCTAssertNil(normalized.message, "\(source.recordID) must not feed a transcript or title seed")
            XCTAssertNil(normalized.title)
            XCTAssertEqual(normalized.activity?.kind, .system)
        }

        let threadID = AgentThreadID(
            hostID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            providerID: .claude,
            providerSessionID: "normalization-test"
        )!
        let runtime = AgentCenterRuntime()
        await runtime.register(.init(
            id: threadID,
            providerName: "Claude Code",
            availability: .init(content: true, status: true, actions: true, spawn: true, fork: true, search: true)
        ))
        let page = AgentProjectionPage(sourceIdentity: "normalization-test", records: records, cursor: nil, hasMore: false)!
        _ = await runtime.apply(page: page, to: threadID)
        let snapshot = await runtime.snapshot(for: threadID)!
        XCTAssertTrue(snapshot.messages.isEmpty)
        XCTAssertNil(snapshot.summary.titleSeed)
        XCTAssertEqual(snapshot.summary.title, "Untitled")
    }

    func testClaudeCompactSummaryIsABoundaryMarkerAndNeverTheUserOrTheTitle() async {
        let normalizer = AgentTranscriptNormalizer()
        let summaryText = "This session is being continued from a previous conversation that ran out of context."

        // The projector's own block type, and the prose an older installed
        // projector still sends, must both land on the boundary marker.
        for blockType in ["compact-summary", "text"] {
            let normalized = normalizer.normalize(providerID: .claude, record: record(1, "compact-\(blockType)", [
                "type": .string("message"),
                "role": .string(blockType == "text" ? "user" : "system"),
                "isCompactSummary": .bool(true),
                "blocks": .array([.object(["type": .string(blockType), "text": .string(summaryText)])])
            ]))
            XCTAssertEqual(normalized.message?.role, .system, "a compact summary is not the human speaking")
            XCTAssertEqual(normalized.message?.blocks, [.compactSummary(summaryText)])
            XCTAssertEqual(normalized.activity?.kind, .system)
            XCTAssertEqual(normalized.activity?.title, "Context compacted")
        }

        // A shortened summary stays one collapsed marker: its notice and every
        // text block fold into a single block, never a separate system row.
        let shortened = normalizer.normalize(providerID: .claude, record: record(1, "compact-shortened", [
            "type": .string("message"),
            "role": .string("system"),
            "isCompactSummary": .bool(true),
            "truncated": .bool(true),
            "blocks": .array([
                .object(["type": .string("compact-summary"), "text": .string(summaryText)]),
                .object(["type": .string("text"), "text": .string("Summary:\n1. **Primary Request**")]),
            ])
        ]))
        XCTAssertEqual(shortened.message?.blocks, [.compactSummary(
            "_Shortened preview · some content is omitted_\n\n\(summaryText)\n\nSummary:\n1. **Primary Request**"
        )])

        let threadID = AgentThreadID(
            hostID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-FFFFFFFFFFFF")!,
            providerID: .claude,
            providerSessionID: "compact-summary-test"
        )!
        let runtime = AgentCenterRuntime()
        await runtime.register(.init(
            id: threadID,
            providerName: "Claude Code",
            availability: .init(content: true, status: true, actions: true, spawn: true, fork: true, search: true)
        ))
        // A transcript page that opens on the compaction boundary is the exact
        // shape that titled a resumed agent "This session is being continued…".
        let page = AgentProjectionPage(sourceIdentity: "compact-summary-test", records: [
            record(1, "compact", [
                "type": .string("message"),
                "role": .string("system"),
                "isCompactSummary": .bool(true),
                "blocks": .array([.object(["type": .string("compact-summary"), "text": .string(summaryText)])])
            ]),
            record(2, "human", [
                "type": .string("message"),
                "role": .string("user"),
                "blocks": .array([.object(["type": .string("text"), "text": .string("Keep going on the parser")])])
            ]),
        ], cursor: nil, hasMore: false)!
        _ = await runtime.apply(page: page, to: threadID)
        let snapshot = await runtime.snapshot(for: threadID)!
        XCTAssertEqual(snapshot.messages.map(\.role), [.system, .user])
        XCTAssertEqual(snapshot.summary.titleSeed, "Keep going on the parser")
        XCTAssertEqual(snapshot.summary.preview, "Keep going on the parser")
        XCTAssertFalse(snapshot.summary.title.hasPrefix("This session"))
    }

    func testInternalAndUnknownProviderRecordsBecomeBoundedSystemActivity() {
        let normalizer = AgentTranscriptNormalizer()

        let systemEvent = normalizer.normalize(providerID: .codex, record: record(1, "system-event", [
            "type": .string("system-event"),
            "title": .string("Compaction"),
            "detail": .string("Context was compacted")
        ]))
        XCTAssertNil(systemEvent.message)
        XCTAssertEqual(systemEvent.activity?.kind, .system)
        XCTAssertEqual(systemEvent.activity?.title, "Compaction")
        XCTAssertEqual(systemEvent.activity?.detail, "Context was compacted")

        let unknown = normalizer.normalize(providerID: .claude, record: record(2, "future", [
            "type": .string("future-provider-record"),
            "payload": .object(["unbounded": .string("must not be serialized")])
        ]))
        XCTAssertNil(unknown.message)
        XCTAssertEqual(unknown.activity?.kind, .system)
        XCTAssertEqual(unknown.activity?.title, "Unsupported provider record")
        XCTAssertEqual(unknown.activity?.detail, "Record type: future-provider-record")
    }

    func testConversationBlocksAndStructuredSystemRecordsRemainVisible() {
        let normalizer = AgentTranscriptNormalizer()
        let user = normalizer.normalize(providerID: .codex, record: record(0, "user", [
            "type": .string("user"),
            "text": .string("Please inspect the change.")
        ]))
        XCTAssertEqual(user.message?.role, .user)
        XCTAssertEqual(user.message?.blocks, [.text("Please inspect the change.")])

        let conversation = normalizer.normalize(providerID: .codex, record: record(1, "assistant", [
            "type": .string("message"),
            "role": .string("assistant"),
            "blocks": .array([
                .object(["type": .string("text"), "text": .string("I can help.")]),
                .object(["type": .string("tool_call"), "name": .string("shell"), "preview": .string("pwd")]),
                .object(["type": .string("attachment"), "name": .string("report.pdf"), "mediaType": .string("application/pdf")]),
                .object(["type": .string("future-block")])
            ])
        ]))
        XCTAssertEqual(conversation.message?.role, .assistant)
        XCTAssertEqual(conversation.message?.blocks, [
            .text("I can help."),
            .toolCall(name: "shell", preview: "pwd"),
            .attachment(name: "report.pdf", mediaType: "application/pdf"),
            .unknown(type: "future-block")
        ])

        let prompt = normalizer.normalize(providerID: .claude, record: record(2, "permission", [
            "type": .string("permission"),
            "role": .string("system"),
            "title": .string("Run command?"),
            "actionToken": .string("token-1"),
            "options": .array([.object(["id": .string("allow"), "label": .string("Allow once")])])
        ]))
        XCTAssertEqual(prompt.message?.role, .system)
        guard case .actionPrompt(let actionPrompt)? = prompt.message?.blocks.first else {
            return XCTFail("expected a structured action prompt")
        }
        XCTAssertEqual(actionPrompt.title, "Run command?")

        let workflow = normalizer.normalize(providerID: .claude, record: record(3, "workflow", [
            "type": .string("workflow"),
            "role": .string("system"),
            "tasks": .array([.object(["id": .string("t1"), "title": .string("Inspect"), "state": .string("working")])])
        ]))
        XCTAssertEqual(workflow.message?.role, .system)
        guard case .workflowTasks(let tasks)? = workflow.message?.blocks.first else {
            return XCTFail("expected structured workflow tasks")
        }
        XCTAssertEqual(tasks.first?.title, "Inspect")

        let subagent = normalizer.normalize(providerID: .claude, record: record(4, "subagent", [
            "type": .string("subagent"),
            "role": .string("system"),
            "agent_id": .string("child-1"),
            "agent_type": .string("Explore")
        ]))
        XCTAssertEqual(subagent.message?.role, .system)
        guard case .subagentGroup(let children)? = subagent.message?.blocks.first else {
            return XCTFail("expected structured subagent")
        }
        XCTAssertEqual(children.first?.type, "Explore")
    }

    func testCanonicalCostStateRetainsContextWithoutReplacingTotalsWithEmptyCost() {
        let normalized = AgentTranscriptNormalizer().normalize(providerID: .codex, record: record(1, "tokens", [
            "type": .string("cost-state"),
            "used_tokens": .number(9_000),
            "max_tokens": .number(16_000),
            "context_percent": .number(56.25)
        ]))

        XCTAssertNil(normalized.cost)
        XCTAssertEqual(normalized.context?.usedTokens, 9_000)
        XCTAssertEqual(normalized.context?.maximumTokens, 16_000)
        XCTAssertEqual(normalized.context?.percentUsed, 56.25)
    }
}

final class AgentShellCommandTests: XCTestCase {
    private func codex(_ command: String = "ls", output: String = "OUT", exit: String = "0") -> String {
        "<user_shell_command>\n<command>\n\(command)\n</command>\n<result>\nExit code: \(exit)\nDuration: 0.0123 seconds\nOutput:\n\(output)\n</result>\n</user_shell_command>"
    }

    private func record(_ text: String, role: String = "user", sequence: UInt64 = 1) -> AgentProjectionRecord {
        .init(sequence: sequence, recordID: "r-\(sequence)", record: .object([
            "type": .string("message"), "role": .string(role),
            "blocks": .array([.object(["type": .string("text"), "text": .string(text)])])
        ]))!
    }

    private func normalize(_ provider: AgentProviderID, _ text: String, role: String = "user") -> AgentMessage? {
        AgentTranscriptNormalizer().normalize(providerID: provider, record: record(text, role: role)).message
    }

    func testClaudeInputAndOutputShapes() {
        XCTAssertEqual(normalize(.claude, "<bash-input>ls</bash-input>")?.blocks,
            [.shellCommand(command: "ls", output: nil, exitCode: nil, outputTruncated: false)])
        XCTAssertEqual(normalize(.claude, "<bash-input>ls</bash-input>")?.role, .user)
        var legacy = record("<bash-input>ls</bash-input>").record.objectValue!
        legacy["type"] = .string("user")
        legacy.removeValue(forKey: "role")
        let legacyRecord = AgentProjectionRecord(sequence: 1, recordID: "legacy", record: .object(legacy))!
        XCTAssertEqual(AgentTranscriptNormalizer().normalize(providerID: .claude, record: legacyRecord).message?.blocks,
            [.shellCommand(command: "ls", output: nil, exitCode: nil, outputTruncated: false)])
        legacy["isMeta"] = .bool(true)
        XCTAssertNil(AgentTranscriptNormalizer().normalize(providerID: .claude,
            record: AgentProjectionRecord(sequence: 1, recordID: "meta", record: .object(legacy))!).message)
        for (out, err, expected) in [("OUT", "", "OUT"), ("OUT", "ERR", "OUT\nERR"), ("", "ERR", "ERR"), ("", "", ""),
            ("(Bash completed with no output)", "", "(Bash completed with no output)")] {
            let message = normalize(.claude, "<bash-stdout>\(out)</bash-stdout><bash-stderr>\(err)</bash-stderr>")
            XCTAssertEqual(message?.role, .tool)
            XCTAssertEqual(message?.blocks, [.toolResult(preview: expected, truncated: false, callID: nil)])
        }
    }

    func testCodexRolesExitStatusAndLineEndings() {
        for role in ["user", "system"] {
            for lineEnding in ["\n", "\r\n"] {
                for suffix in ["", "\n"] {
                    let raw = (codex("printf 'a\\nb'", output: "a\nb", exit: "7") + suffix).replacingOccurrences(of: "\n", with: lineEnding)
                    let message = normalize(.codex, raw, role: role)
                    XCTAssertEqual(message?.role, .user)
                    XCTAssertEqual(message?.blocks, [.shellCommand(command: "printf 'a\\nb'", output: "a\nb", exitCode: 7, outputTruncated: false)])
                }
            }
        }
        XCTAssertEqual(normalize(.codex, codex(output: ""))?.blocks,
            [.shellCommand(command: "ls", output: "", exitCode: 0, outputTruncated: false)])
    }

    /// The host clips text blocks to 16 KB and marks the record `truncated`.
    private func clipped(_ provider: AgentProviderID, _ text: String, role: String = "user", flagged: Bool = true) -> AgentMessage? {
        let record = AgentProjectionRecord(sequence: 1, recordID: "r-clipped", record: .object([
            "type": .string("message"), "role": .string(role), "truncated": .bool(flagged),
            "blocks": .array([.object(["type": .string("text"), "text": .string(String(text.prefix(16_384)))])])
        ]))!
        return AgentTranscriptNormalizer().normalize(providerID: provider, record: record).message
    }

    func testHostClippedWrappersKeepTheCommandAndMarkTheOutputShortened() {
        let long = String(repeating: "o", count: 20_000)
        let codexHeader = "<user_shell_command>\n<command>\nls\n</command>\n<result>\nExit code: 0\nDuration: 0.0123 seconds\nOutput:\n"
        for role in ["user", "system"] {
            let message = clipped(.codex, codex(output: long), role: role)
            XCTAssertEqual(message?.role, .user)
            XCTAssertEqual(message?.blocks, [.shellCommand(command: "ls", output: String(long.prefix(16_384 - codexHeader.count)),
                                                           exitCode: 0, outputTruncated: true)])
            // A long output must not leave the send waiting for its receipt.
            XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: "codex", text: "!ls", blocks: message?.blocks ?? []))
        }
        // A clip that ends inside the closing markers keeps the whole output.
        let shortWrapper = codex(output: "abc")
        XCTAssertEqual(clipped(.codex, String(shortWrapper.dropLast(12)))?.blocks,
            [.shellCommand(command: "ls", output: "abc", exitCode: 0, outputTruncated: true)])
        XCTAssertEqual(clipped(.claude, "<bash-stdout>" + long + "</bash-stdout><bash-stderr></bash-stderr>")?.blocks,
            [.toolResult(preview: String(long.prefix(16_384 - "<bash-stdout>".count)), truncated: true, callID: nil)])
        XCTAssertEqual(clipped(.claude, "<bash-stdout>OUT</bash-stdout><bash-stderr>" + long)?.blocks,
            [.toolResult(preview: "OUT\n" + String(long.prefix(16_384 - "<bash-stdout>OUT</bash-stdout><bash-stderr>".count)), truncated: true, callID: nil)])
        XCTAssertEqual(clipped(.claude, "<bash-input>" + long)?.blocks,
            [.shellCommand(command: String(long.prefix(16_384 - "<bash-input>".count)), output: nil, exitCode: nil, outputTruncated: false)])
        // Without the host's mark, an unterminated wrapper is ordinary text.
        let unmarked = "<bash-input>" + String(repeating: "a", count: 40)
        XCTAssertEqual(clipped(.claude, unmarked, flagged: false)?.blocks, [.text(unmarked)])
        // A clip before the output starts is not a recognizable wrapper.
        XCTAssertEqual(clipped(.codex, "<user_shell_command>\n<command>\n" + long)?.blocks.contains(where: \.isShellCommand), false)
    }

    func testShellWrappersGetNoAdmissionAllowance() {
        // The JSON admission fence is unchanged: the host already clips text,
        // so an oversized wrapper is as invalid as any oversized string.
        for raw in [codex(output: String(repeating: "o", count: 16_385)),
                    "<bash-stdout>" + String(repeating: "o", count: 16_385) + "</bash-stdout><bash-stderr></bash-stderr>"] {
            XCTAssertFalse(AgentJSONValue.object(["type": .string("text"), "text": .string(raw)]).isBounded())
        }
    }

    func testOutputUnderTheHostBoundIsKeptWhole() {
        let output = String(repeating: "a", count: 15_000)
        XCTAssertEqual(normalize(.claude, "<bash-stdout>\(output)</bash-stdout><bash-stderr></bash-stderr>")?.blocks,
            [.toolResult(preview: output, truncated: false, callID: nil)])
        XCTAssertEqual(normalize(.codex, codex(output: output))?.blocks,
            [.shellCommand(command: "ls", output: output, exitCode: 0, outputTruncated: false)])
    }

    func testNearMissesAndOtherProvidersKeepExistingBehavior() {
        for raw in ["before <bash-input>ls</bash-input>", "<bash-input>ls</bash-input> after", "<bash-input>ls</bash-input>\n"] {
            XCTAssertEqual(normalize(.claude, raw)?.blocks, [.text(raw)])
        }
        for raw in [codex().replacingOccurrences(of: "</result>", with: ""), codex(exit: "unknown"), "before " + codex(), codex() + "after",
                    // No number: the end marker's leading space then sits inside the label.
                    codex().replacingOccurrences(of: "Duration: 0.0123 seconds", with: "Duration: seconds"),
                    codex().replacingOccurrences(of: "Duration: 0.0123 seconds", with: "Duration:  seconds"),
                    codex().replacingOccurrences(of: "Duration: 0.0123 seconds", with: "Duration: soon seconds")] {
            XCTAssertEqual(normalize(.codex, raw)?.blocks, [.text(raw)])
            XCTAssertNil(normalize(.codex, raw, role: "system"))
        }
        for provider in [AgentProviderID.pi, .kimi, .opencode] {
            for raw in ["<bash-input>ls</bash-input>", codex()] {
                XCTAssertEqual(normalize(provider, raw)?.blocks, [.text(raw)])
            }
        }
        XCTAssertEqual(normalize(.claude, "<bash-input>ls</bash-input>", role: "assistant")?.blocks, [.text("<bash-input>ls</bash-input>")])
        XCTAssertNil(normalize(.codex, codex(), role: "developer"))
        var multi = record("<bash-input>ls</bash-input>").record.objectValue!
        multi["blocks"] = .array([.object(["type": .string("text"), "text": .string("<bash-input>ls</bash-input>")]), .object(["type": .string("text"), "text": .string("extra")])])
        let mixed = AgentProjectionRecord(sequence: 1, recordID: "mixed", record: .object(multi))!
        XCTAssertFalse(AgentTranscriptNormalizer().normalize(providerID: .claude, record: mixed).message!.blocks.contains(where: \.isShellCommand))
    }

    func testShellRuleAndExactReceiptMatching() {
        let shell: [AgentBlock] = [.shellCommand(command: "ls", output: nil, exitCode: nil, outputTruncated: false)]
        for provider in ["claude", "codex"] {
            for text in ["!ls", "! ls", " \t\n!ls\n", "\u{0085}!ls"] {
                XCTAssertNotNil(AgentTextInsertion.shellCommand(provider: provider, text: text))
                XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: provider, text: text, blocks: shell))
            }
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: provider, text: "!pwd", blocks: shell))
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: provider, text: "ls", blocks: shell))
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: provider, text: "", blocks: shell))
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: provider, text: "!ls", blocks: shell + [.text("!ls")]))
            XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: provider, text: "!ls", blocks: [.text("!ls")]))
            XCTAssertTrue(AgentTextInsertion.matchesReceipt(provider: provider, text: "!ls\r\npwd", blocks:
                [.shellCommand(command: "ls\npwd", output: nil, exitCode: nil, outputTruncated: false)]))
            XCTAssertEqual(AgentTextInsertion.shellCommand(provider: provider, text: "!"), "")
            XCTAssertNil(AgentTextInsertion.shellCommand(provider: provider, text: "hello !ls"))
            XCTAssertNil(AgentTextInsertion.shellCommand(provider: provider, text: "\u{001C}!ls"))
            for prefix in ["\t", "\r\n", "\u{00A0}", "\u{1680}", "\u{2007}", "\u{202F}", "\u{3000}"] {
                XCTAssertEqual(AgentTextInsertion.shellCommand(provider: provider, text: prefix + "!ls"), "ls")
            }
        }
        for provider in ["pi", "kimi", "opencode"] {
            XCTAssertNil(AgentTextInsertion.shellCommand(provider: provider, text: "!ls"))
            XCTAssertFalse(AgentTextInsertion.matchesReceipt(provider: provider, text: "!ls", blocks: shell))
        }
    }

    func testShellRecordsNeverSeedTitlesIncludingPageMetadata() async throws {
        for provider in [AgentProviderID.claude, .codex] {
            for windowed in [false, true] {
                for longMetadata in [false, true] {
                    let runtime = AgentCenterRuntime()
                    let id = AgentThreadID(hostID: UUID(), providerID: provider, providerSessionID: "shell-title")!
                    await runtime.register(.init(id: id, providerName: provider.rawValue, availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: true)))
                    let raw = provider == .claude ? "<bash-input>\(longMetadata ? String(repeating: "a", count: 5_000) : "ls")</bash-input>"
                        : codex(output: longMetadata ? String(repeating: "o", count: 5_000) : "OUT")
                    let records = [record(raw), record("explain the files", sequence: 2)]
                    let ingestion: AgentIngestionRange?
                    if windowed {
                        let tx = try AgentIngestionWindowTransaction(lane: .bootstrap, version: 1, segmentID: "shell-head", before: "before", after: "after", hasOlder: false)
                        ingestion = .init(epoch: "epoch", requestID: "shell", operation: .bootstrap, liveCursor: "live", window: tx)
                    } else { ingestion = nil }
                    let page = AgentProjectionPage(sourceIdentity: "fixture", records: records, cursor: nil, hasMore: false,
                        summary: .object(["openingPrompt": .string(String(raw.prefix(4_096)))]), ingestion: ingestion)!
                    let result = await runtime.apply(page: page, to: id)
                    XCTAssertTrue(result.accepted)
                    let snapshot = await runtime.snapshot(for: id)
                    XCTAssertEqual(snapshot?.summary.titleSeed, "explain the files")
                    let shellOnly = AgentTranscriptNormalizer().authoredOpeningPrompt(providerID: provider, text: raw)
                    XCTAssertNil(shellOnly)
                }
            }
        }
    }

    func testShellCommandAndOutputAreSearchable() throws {
        let id = AgentThreadID(hostID: UUID(), providerID: .codex, providerSessionID: "search")!
        let page = AgentProjectionPage(sourceIdentity: "fixture", records: [record(codex("unique-command", output: "unique-output"), role: "system")], cursor: nil, hasMore: false)!
        for query in ["unique-command", "unique-output"] {
            XCTAssertEqual(AgentNativePageSearch.matches(page: page, threadID: id, query: query).map(\.recordID), ["r-1"])
        }
    }
}
