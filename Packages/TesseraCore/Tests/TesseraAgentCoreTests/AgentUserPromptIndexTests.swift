import XCTest
@testable import TesseraAgentCore

final class AgentUserPromptIndexTests: XCTestCase {
    private let epoch = "epoch_1"
    private let requestID = "request_1"

    private func frame(_ kind: String, _ fields: [String: AgentJSONValue] = [:]) -> [String: AgentJSONValue] {
        fields.merging(["kind": .string(kind), "id": .string(requestID), "serviceEpoch": .string(epoch)]) { _, envelope in envelope }
    }

    private func candidate(_ id: String, _ order: Int, _ body: [String: AgentJSONValue], thread: String = "t1") -> [String: AgentJSONValue] {
        frame("search.record", ["thread": .string(thread), "recordID": .string(id), "sourceIdentity": .string("jsonl:1:2"),
                                "order": .number(Decimal(order)), "revision": .number(1), "record": .object(body),
                                "seekToken": .string("0123456789abcdef:" + id)])
    }

    private func message(_ role: String, _ text: String) -> [String: AgentJSONValue] {
        ["type": .string("message"), "role": .string(role),
         "blocks": .array([.object(["type": .string("text"), "text": .string(text)])])]
    }

    private func normalized(_ body: [String: AgentJSONValue], provider: AgentProviderID = .claude) throws -> AgentNormalizedRecord {
        let record = try XCTUnwrap(AgentProjectionRecord(sequence: 1, recordID: "r", record: .object(body)))
        return AgentTranscriptNormalizer().normalize(providerID: provider, record: record)
    }

    private func user(_ id: String, _ blocks: [AgentBlock]) -> AgentMessage {
        AgentMessage(recordID: id, role: .user, displayTime: nil, blocks: blocks)
    }

    // MARK: Slash commands

    func testSlashCommandTagsParseInEitherOrderAndNothingElseDoes() {
        XCTAssertEqual(AgentSlashCommand.parse("<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args>api</command-args>"), "/review api")
        XCTAssertEqual(AgentSlashCommand.parse("<command-message>compact is running…</command-message>\n<command-name>/compact</command-name>"), "/compact")
        XCTAssertEqual(AgentSlashCommand.parse("  <command-name>/model</command-name>\n<command-args></command-args>  "), "/model")
        XCTAssertNil(AgentSlashCommand.parse("<command-name>review</command-name>"), "a name starts with /")
        XCTAssertNil(AgentSlashCommand.parse("<command-name>/review</command-name> and more"), "nothing but tags")
        XCTAssertNil(AgentSlashCommand.parse("<command-args>api</command-args>"), "a name is required")
        XCTAssertNil(AgentSlashCommand.parse("<command-name>/a</command-name><command-name>/b</command-name>"))
        XCTAssertNil(AgentSlashCommand.parse("<command-name>/review"), "unclosed")
        XCTAssertNil(AgentSlashCommand.parse("/review api"), "typed prose is not a record of a command")
    }

    func testSlashCommandMarkdownRoundTripsThroughTheMessage() {
        for line in ["/review api", "/review", "/plan first\nthen `this`", "/x ``` y"] {
            let message = AgentMessage(recordID: "c", role: .user, displayTime: nil,
                blocks: [.text(AgentSlashCommand.markdown(line))], slashCommandLine: line)
            XCTAssertEqual(AgentSlashCommand.line(of: message), line)
            XCTAssertTrue(message.isSlashCommand)
        }
        XCTAssertEqual(AgentSlashCommand.markdown("/review api"), "`/review api`")
        XCTAssertNil(AgentSlashCommand.line(of: user("p", [.text("`code` here")])))
        XCTAssertNil(AgentSlashCommand.line(of: user("p", [.text("/review api")])), "prose starting with / is a prompt")
        XCTAssertNil(AgentSlashCommand.line(of: user("p", [.text("`/tmp/example`")])))
        XCTAssertNil(AgentSlashCommand.line(of: user("p", [.text("`x`")])), "inline code that is not a command")
        XCTAssertNil(AgentSlashCommand.line(of: AgentMessage(recordID: "a", role: .assistant, displayTime: nil, blocks: [.text("`/review`")])))
    }

    func testClaudeCommandRecordsBecomeTheirPersonsMessageAndOutputStaysHidden() throws {
        let command = try normalized(message("system", "<command-name>/review</command-name>\n<command-args>api</command-args>"))
        XCTAssertEqual(command.message?.role, .user)
        XCTAssertEqual(command.message?.slashCommandLine, "/review api")
        XCTAssertEqual(command.message?.blocks, [.text("`/review api`")])
        // The shape older fixtures use: a user-type record with the system role.
        let legacy = try normalized(["type": .string("user"), "role": .string("system"), "text": .string("<command-name>/clear</command-name>")])
        XCTAssertEqual(legacy.message?.blocks, [.text("`/clear`")])
        XCTAssertNil(try normalized(message("system", "<local-command-stdout>Compacted</local-command-stdout>")).message)
        var meta = message("user", "<command-name>/review</command-name>"); meta["isMeta"] = .bool(true)
        XCTAssertNil(try normalized(meta).message, "injected content stays hidden")
        XCTAssertNil(try normalized(message("system", "<command-name>/review</command-name>"), provider: .codex).message,
                     "only Claude records commands this way")
    }

    // MARK: Classification

    func testPromptsAreThePersonsTextAttachmentsAndCommands() throws {
        XCTAssertEqual(AgentUserPromptIndex.entry(for: user("p", [.text("  Fix the   upload\ntests ")]))?.line, "Fix the upload tests")
        let attached = try XCTUnwrap(AgentUserPromptIndex.entry(for: user("i", [.attachment(name: "shot.png", mediaType: "image/png")])))
        XCTAssertEqual(attached.attachments, ["shot.png"]); XCTAssertEqual(attached.line, "")
        let command = try XCTUnwrap(AgentUserPromptIndex.entry(for: AgentMessage(recordID: "c", role: .user, displayTime: nil, blocks: [.text("`/review api`")], slashCommandLine: "/review api")))
        XCTAssertTrue(command.isCommand); XCTAssertEqual(command.line, "/review api")
        XCTAssertEqual(AgentUserPromptIndex.entry(for: user("q", [.queuedMessage("queued while working")]))?.line, "queued while working")
        for (name, message) in [
            ("interrupt", user("x", [.text("[Request interrupted by user]")])),
            ("tool result", user("t", [.toolResult(preview: "out", truncated: false)])),
            ("shell", user("s", [.shellCommand(command: "ls", output: nil, exitCode: nil, outputTruncated: false)])),
            ("answers", user("a", [.answeredQuestions([])])),
            ("blank", user("b", [.text(" \n ")])),
            ("assistant", AgentMessage(recordID: "r", role: .assistant, displayTime: nil, blocks: [.text("reply")])),
        ] { XCTAssertNil(AgentUserPromptIndex.entry(for: message), name) }
    }

    func testTheLineFoldsBreaksAndFencesAndStopsAtItsLength() throws {
        let pasted = "Add a test.\n\n```swift\nlet x = 1\n```\n\nKeep it short."
        let entry = try XCTUnwrap(AgentUserPromptIndex.entry(for: user("p", [.text(pasted)])))
        XCTAssertEqual(entry.line, "Add a test. let x = 1 Keep it short.")
        XCTAssertTrue(entry.longer)
        let long = String(repeating: "word ", count: 200)
        let line = AgentUserPromptIndex.fold(long)
        XCTAssertEqual(line.count, AgentUserPromptIndex.maximumLineCharacters)
        XCTAssertTrue(line.hasSuffix("…"))
        XCTAssertFalse(try XCTUnwrap(AgentUserPromptIndex.entry(for: user("s", [.text("short")]))).longer)
    }

    func testClaudePasteUsesTheSameTextInTheTranscriptAndPromptList() throws {
        let authored = "Keep the formatting.\n\n  more text\n```swift\nlet x = 1\n```"
        let raw = "Before\n<pasted_content id=\"42\">\n" + authored + "\n</pasted_content>\nAfter"
        let expected = "Before\n" + authored + "\nAfter"
        let shown = try XCTUnwrap(normalized(message("user", raw)).message)
        XCTAssertEqual(shown.blocks, [.text(expected)])
        let entry = try XCTUnwrap(AgentUserPromptIndex.entry(for: shown, includesText: true))
        XCTAssertEqual(entry.line, AgentUserPromptIndex.fold(expected))
        XCTAssertEqual(entry.availableText, expected)
        XCTAssertTrue(entry.hasWholeText)

        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "s"))
        let reply = try AgentHostSearchReply(frames: [
            frame("search.begin"), candidate("paste", 1, message("user", raw)),
            frame("search.end", ["records": .number(1)]),
        ], epoch: epoch, requestID: requestID)
        let scanned = try XCTUnwrap(AgentUserPromptIndex.entries(in: reply, thread: "t1", threadID: thread).first)
        XCTAssertEqual(scanned.availableText, expected)
        XCTAssertEqual(try normalized(message("user", raw), provider: .codex).message?.blocks, [.text(raw)])
    }

    func testTruncatedPasteHasOnlyPreviewTextAndCompleteLoadedTextWins() throws {
        var body = message("user", "<pasted_content id=3>\nA pasted paragraph </pasted_cont")
        body["truncated"] = .bool(true)
        let shown = try XCTUnwrap(normalized(body).message)
        let clipped = try XCTUnwrap(AgentUserPromptIndex.entry(for: shown, includesText: true))
        XCTAssertFalse(clipped.hasWholeText)
        XCTAssertEqual(clipped.availableText, "A pasted paragraph ")

        let command = "/review " + String(repeating: "long  argument ", count: 50)
        let loaded = try XCTUnwrap(AgentUserPromptIndex.entry(for: AgentMessage(recordID: "r", role: .user, displayTime: nil, blocks: [.text(AgentSlashCommand.markdown(command))], slashCommandLine: command),
            includesText: true))
        let completeCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(loaded.availableText, command)
        var index = AgentUserPromptIndex()
        index.beginScan()
        index.appendScan([.init(recordID: "r", sequence: 42, line: "/review earlier", text: "/review earlier",
                                 isCommand: true, textIsIncomplete: true)], finished: true)
        let merged = try XCTUnwrap(index.merged(with: [loaded]).first)
        XCTAssertTrue(merged.hasWholeText)
        XCTAssertEqual(merged.availableText.trimmingCharacters(in: .whitespacesAndNewlines), completeCommand)
        XCTAssertEqual(merged.sequence, 42)
    }

    // MARK: Host scan

    func testAScanReplyListsThePromptsAmongItsCandidatesNewestFirst() throws {
        let thread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "s"))
        let long = "First line\n" + String(repeating: "more ", count: 200)
        let reply = try AgentHostSearchReply(frames: [
            frame("search.begin"),
            candidate("p3", 30, message("user", long)),
            candidate("cmd", 20, message("system", "<command-name>/review</command-name>")),
            candidate("int", 15, message("user", "[Request interrupted by user]")),
            candidate("p1", 10, message("user", "first prompt")),
            candidate("other", 5, message("user", "another thread's"), thread: "t2"),
            frame("search.end", ["records": .number(5), "threadsLeft": .number(0)]),
        ], epoch: epoch, requestID: requestID)
        let entries = AgentUserPromptIndex.entries(in: reply, thread: "t1", threadID: thread)
        XCTAssertEqual(entries.map(\.recordID), ["p3", "cmd", "p1"])
        XCTAssertEqual(entries.map(\.sequence), [30, 20, 10])
        XCTAssertEqual(entries.first?.seekToken, "0123456789abcdef:p3")
        XCTAssertEqual(entries.first?.text, long, "a long prompt keeps its whole text")
        XCTAssertNil(entries.last?.text)
        XCTAssertEqual(entries[1].line, "/review"); XCTAssertTrue(entries[1].isCommand)
        let landing = entries[0].landing(threadID: thread)
        XCTAssertEqual(landing.recordID, "p3"); XCTAssertEqual(landing.sequence, 30); XCTAssertEqual(landing.seekToken, "0123456789abcdef:p3")
    }

    func testAScanStopsAtItsCapAndKnowsWhenItIsComplete() {
        var index = AgentUserPromptIndex()
        index.beginScan()
        XCTAssertFalse(index.appendScan((0..<3).map { .init(recordID: "n\($0)", sequence: UInt64(100 - $0), line: "p") }, finished: false))
        XCTAssertTrue(index.appendScan([.init(recordID: "n3", sequence: 50, line: "p")], finished: true))
        XCTAssertTrue(index.scanComplete); XCTAssertFalse(index.capped)
        index.beginScan()
        let many = (0..<(AgentUserPromptIndex.maximumPrompts + 5)).map { AgentUserPrompt(recordID: "m\($0)", line: "p") }
        XCTAssertTrue(index.appendScan(many, finished: false))
        XCTAssertTrue(index.capped); XCTAssertFalse(index.scanComplete)
        XCTAssertEqual(index.scanned.count, AgentUserPromptIndex.maximumPrompts)
        XCTAssertEqual(index.scanned.first?.recordID, "m0", "the newest are kept")
    }

    func testWholeTextsStopAtTheirBudget() {
        var index = AgentUserPromptIndex()
        index.beginScan()
        let text = String(repeating: "x", count: 16_000)
        let count = AgentUserPromptIndex.maximumTextBudget / 16_000 + 3
        index.appendScan((0..<count).map { .init(recordID: "t\($0)", line: "x", text: text) }, finished: true)
        XCTAssertNotNil(index.scanned.first?.text)
        XCTAssertNil(index.scanned.last?.text)
        XCTAssertTrue(index.scanned.last?.longer == true, "still expands, by jumping to it")
    }

    // MARK: Merge

    func testLoadedPromptsJoinTheScanByRecord() {
        var index = AgentUserPromptIndex()
        XCTAssertEqual(index.merged(with: [.init(recordID: "a", line: "a"), .init(recordID: "b", line: "b")]).map(\.recordID), ["a", "b"],
                       "without a scan, loaded history is the list")
        index.beginScan()
        index.appendScan([.init(recordID: "s3", sequence: 3, seekToken: "t3", line: "three"), .init(recordID: "s1", sequence: 1, line: "one")],
                         finished: true)
        let merged = index.merged(with: [
            .init(recordID: "s2", line: "two, loaded between"),
            .init(recordID: "s3", line: "three as loaded"),
            .init(recordID: "s4", line: "sent after the scan"),
        ])
        XCTAssertEqual(merged.map(\.recordID), ["s1", "s2", "s3", "s4"])
        XCTAssertEqual(merged[2].sequence, 3, "a loaded copy keeps the scan's position")
        XCTAssertEqual(merged[2].seekToken, "t3")
        XCTAssertEqual(merged[2].line, "three as loaded")
        index.abandonScan()
        XCTAssertFalse(index.hasScan)
        XCTAssertEqual(index.merged(with: [.init(recordID: "x", line: "x")]).map(\.recordID), ["x"])
    }

    func testDisjointCanonicalWindowOrdersByItsGenerationAndKeepsNewestAtCap() {
        func entry(_ order: Int, source: String = "claude-chain:g1") -> AgentUserPrompt {
            .init(recordID: "\(source):\(order)", sequence: UInt64(order), line: "\(order)")
        }
        var index = AgentUserPromptIndex()
        index.beginScan()
        index.appendScan([entry(100), entry(90)], finished: true)
        let ordered = index.merge(with: [entry(1), entry(2)], hasOlder: false, hasNewer: true)
        XCTAssertEqual(ordered.entries.map(\.sequence), [1, 2, 90, 100])
        XCTAssertTrue(ordered.exact)

        let unrelated = index.merge(with: [entry(3, source: "claude-chain:g2")], hasOlder: false, hasNewer: true)
        XCTAssertEqual(unrelated.entries.map(\.sequence), [3])
        XCTAssertFalse(unrelated.usedScan)
        XCTAssertFalse(unrelated.exact)

        let limit = AgentUserPromptIndex.maximumPrompts
        index.beginScan()
        index.appendScan((3...(limit + 2)).reversed().map { entry($0) }, finished: true)
        let capped = index.merge(with: [entry(1), entry(2)], hasOlder: false, hasNewer: true)
        XCTAssertFalse(capped.exact)
        XCTAssertTrue(capped.capped)
        XCTAssertEqual(capped.entries.first?.sequence, 3)
        XCTAssertEqual(capped.entries.last?.sequence, UInt64(limit + 2))
    }

    func testLoadedCoverageNeedsBothEndsAndACompletedScanCanHaveOmissions() {
        var index = AgentUserPromptIndex()
        let prompt = AgentUserPrompt(recordID: "a", line: "a")
        XCTAssertFalse(index.merge(with: [prompt], hasOlder: false, hasNewer: true).exact)
        XCTAssertTrue(index.merge(with: [prompt], hasOlder: false, hasNewer: false).exact)
        index.beginScan()
        index.appendScan([prompt], finished: true, omitted: true)
        XCTAssertTrue(index.scanComplete)
        XCTAssertFalse(index.merge(with: [], hasOlder: true, hasNewer: false).exact)
    }

    // MARK: Runtime rules that commands must not change

    func testACommandIsNotTheThreadsOpeningPromptOrTitle() async throws {
        let core = AgentCenterRuntime()
        let id = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "title"))
        await core.register(.init(id: id, providerName: "Claude", availability: .init(content: true, status: true, actions: true,
            spawn: false, fork: false, search: true)), binding: nil)
        let records: [AgentProjectionRecord] = [
            .init(sequence: 1, recordID: "clear", record: .object(message("system", "<command-name>/clear</command-name>")))!,
            .init(sequence: 2, recordID: "prompt", record: .object(message("user", "Fix the upload tests")))!,
        ]
        _ = await core.apply(page: AgentProjectionPage(sourceIdentity: "1:2:t:1", records: records, cursor: nil, hasMore: false)!, to: id)
        let snapshot = await core.snapshot(for: id)
        XCTAssertEqual(snapshot?.summary.titleSeed, "Fix the upload tests")
        XCTAssertEqual(snapshot.map { AgentUserPromptIndex.entries(in: $0.messages).map(\.recordID) }, ["clear", "prompt"])
    }
}
