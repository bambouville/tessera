import XCTest
@testable import TesseraAgentCore

final class AgentAnsweredQuestionsTests: XCTestCase {
    private func record(_ sequence: UInt64, _ id: String, _ object: [String: AgentJSONValue]) -> AgentProjectionRecord {
        .init(sequence: sequence, recordID: id, record: .object(object))!
    }

    private let askPreview = """
    {"questions":[{"header":"Scope","question":"Which tests should run?","multiSelect":false,"options":[{"label":"Unit","description":"Fast"},{"label":"All","description":"Slow","preview":"line one\\nline \\"two\\"=\\"x\\""}]},{"header":"Host","question":"Where should they run?","multiSelect":false,"options":[{"label":"Fixture","description":"Disposable"},{"label":"Local","description":"This Mac"}]}]}
    """

    // MARK: Codex

    func testCodexReplyAsWrittenByCodex() {
        let text = #"<send_user_message_question_reply> [{"answer":"Approve the scoped run","question":"May I use the fixture for one round?","questionItemId":["request_user_input_async","call_1",0]}] </send_user_message_question_reply>"#
        XCTAssertEqual(AgentAnsweredQuestions.codexReply(text),
                       [.init(question: "May I use the fixture for one round?", answer: "Approve the scoped run")])
    }

    func testCodexReplyWithSeveralQuestionsAndAMultipleChoice() {
        let text = #"<send_user_message_question_reply>[{"answer":"Yes","question":"First?"},{"answer":["A","B"],"question":"Second?","header":"Pick"}]</send_user_message_question_reply>"#
        XCTAssertEqual(AgentAnsweredQuestions.codexReply(text),
                       [.init(question: "First?", answer: "Yes"), .init(header: "Pick", question: "Second?", answer: "A, B")])
    }

    func testCodexTextThatIsNotAWholeReplyStaysText() {
        for text in [
            "Please explain <send_user_message_question_reply> to me",
            "<send_user_message_question_reply> not json </send_user_message_question_reply>",
            "<send_user_message_question_reply> [] </send_user_message_question_reply>",
            #"<send_user_message_question_reply> [{"question":"Q?"}] </send_user_message_question_reply>"#,
            #"<send_user_message_question_reply> [{"answer":"A"}] </send_user_message_question_reply>"#,
            #"before <send_user_message_question_reply> [{"answer":"A","question":"Q"}] </send_user_message_question_reply>"#,
        ] {
            XCTAssertNil(AgentAnsweredQuestions.codexReply(text), text)
        }
    }

    // Codex 0.162's TUI: request_user_input's call and its output, no reply message.
    private let codexArguments = #"{"questions":[{"header":"Accent","id":"accent","question":"Which accent should Codex QA use?","options":[{"label":"Indigo (Recommended)","description":"Use indigo as the accent."},{"label":"Amber","description":"Use amber as the accent."}]},{"header":"Location","id":"location","question":"Where should Codex QA run?","options":[{"label":"Disposable fixture (Recommended)","description":"Run in a disposable fixture."},{"label":"Skip","description":"Skip the run."}]}]}"#

    func testCodexToolReplyAsTheTUIWritesIt() throws {
        let asked = try XCTUnwrap(AgentAnsweredQuestions.codexAsked(codexArguments))
        let output = #"{"answers":{"location":{"answers":["None of the above","user_note: notes: Use only the disposable workspace, codex-note-end."]},"accent":{"answers":["Indigo (Recommended)"]}}}"#
        XCTAssertEqual(AgentAnsweredQuestions.codexToolReply(output, asked: asked), [
            .init(header: "Accent", question: "Which accent should Codex QA use?", answer: "Indigo (Recommended)"),
            // "Other" with typed text: the text is the answer, kept exactly.
            .init(header: "Location", question: "Where should Codex QA run?", answer: "notes: Use only the disposable workspace, codex-note-end."),
        ])
    }

    func testCodexToolReplyWithANoteOnAChoiceAndAnUnansweredQuestion() throws {
        let asked = try XCTUnwrap(AgentAnsweredQuestions.codexAsked(codexArguments))
        XCTAssertEqual(AgentAnsweredQuestions.codexToolReply(#"{"answers":{"accent":{"answers":["Amber","user_note: warmer"]},"location":{"answers":[]}}}"#, asked: asked),
                       [.init(header: "Accent", question: "Which accent should Codex QA use?", answer: "Amber", note: "warmer")])
        // An agent's own choice of that name is a choice, not "Other".
        let own = try XCTUnwrap(AgentAnsweredQuestions.codexAsked(#"{"questions":[{"id":"q","header":"H","question":"Q?","options":[{"label":"None of the above","description":"d"},{"label":"B","description":"d"}]}]}"#))
        XCTAssertEqual(AgentAnsweredQuestions.codexToolReply(#"{"answers":{"q":{"answers":["None of the above","user_note: why"]}}}"#, asked: own),
                       [.init(header: "H", question: "Q?", answer: "None of the above", note: "why")])
    }

    func testCodexToolOutputThatIsNotWholeAnswersStaysTheToolsResult() throws {
        let asked = try XCTUnwrap(AgentAnsweredQuestions.codexAsked(codexArguments))
        for output in [
            "Indigo",
            #"{"answers":{}}"#,
            #"{"answers":{"accent":{"answers":[]},"location":{"answers":[]}}}"#,
            #"{"answers":{"other":{"answers":["Amber"]}}}"#,
            #"{"answers":{"accent":{"answers":["Amber",1]}}}"#,
            #"{"answers":{"accent":{"answer":"Amber"}}}"#,
            #"{"answers":[]}"#,
        ] {
            XCTAssertNil(AgentAnsweredQuestions.codexToolReply(output, asked: asked), output)
        }
        for arguments in ["{}", #"{"questions":[]}"#, #"{"questions":[{"question":"Q?"}]}"#, "not json",
                          #"{"questions":[{"id":"q","question":"A?"},{"id":"q","question":"B?"}]}"#] {
            XCTAssertNil(AgentAnsweredQuestions.codexAsked(arguments), arguments)
        }
    }

    // MARK: Claude

    func testClaudeAnswersSplitByTheCallsOwnQuestions() {
        let asked = AgentClaudeQuestion.asked(askPreview)
        let text = #"Your questions have been answered: "Which tests should run?"="Unit", "Where should they run?"="Fixture". You can now continue with these answers in mind."#
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(text, asked: asked), [
            .init(header: "Scope", question: "Which tests should run?", answer: "Unit"),
            .init(header: "Host", question: "Where should they run?", answer: "Fixture"),
        ])
    }

    func testClaudeAnswersWithNotesPreviewAndNoOption() {
        let asked = AgentClaudeQuestion.asked(askPreview)
        let text = "The user answered: \"Which tests should run?\"=\"All\" selected preview:\nline one\nline \"two\"=\"x\" notes: but skip the slow ones, "
            + "\"Where should they run?\"=(no option selected) notes: ask me again later. Read the answers carefully \u{2014} they may request "
            + "clarification, changes, or that you not proceed \u{2014} and follow what they actually say."
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(text, asked: asked), [
            .init(header: "Scope", question: "Which tests should run?", answer: "All", note: "but skip the slow ones"),
            .init(header: "Host", question: "Where should they run?", answer: nil, note: "ask me again later"),
        ])
    }

    /// A preview or a note may itself say ` notes: `: the call's preview is removed
    /// as written, and without the call the answer stays raw rather than guess.
    func testClaudePreviewIsRemovedOnlyAsTheCallWroteIt() {
        let preview = "Release notes: v2"
        let call = #"{"questions":[{"question":"Ship?","multiSelect":false,"options":[{"label":"Now","description":"","preview":"Release notes: v2"},{"label":"Later","description":""}]}]}"#
        let asked = AgentClaudeQuestion.asked(call)
        XCTAssertEqual(asked?.first?.options.first?.preview, preview)
        func sentence(_ item: String) -> String {
            "Your questions have been answered: " + item + ". You can now continue with these answers in mind."
        }
        let bare = sentence("\"Ship?\"=\"Now\" selected preview:\n" + preview)
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(bare, asked: asked), [.init(question: "Ship?", answer: "Now")])
        let noted = sentence("\"Ship?\"=\"Now\" selected preview:\n" + preview + " notes: see the release notes: v2")
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(noted, asked: asked),
                       [.init(question: "Ship?", answer: "Now", note: "see the release notes: v2")])
        // A preview that isn't the chosen option's, or no call to read it from.
        XCTAssertNil(AgentAnsweredQuestions.claudeReply(sentence("\"Ship?\"=\"Now\" selected preview:\nsomething else"), asked: asked))
        XCTAssertNil(AgentAnsweredQuestions.claudeReply(noted, asked: nil))
    }

    func testClaudeAnswersWithoutTheCall() {
        let text = #"Your questions have been answered: "Which tests should run?"="Unit, then All", "Where?"="Fixture" notes: the second one. You can now continue with these answers in mind."#
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(text, asked: nil), [
            .init(question: "Which tests should run?", answer: "Unit, then All"),
            .init(question: "Where?", answer: "Fixture", note: "the second one"),
        ])
        let older = #"User has answered your questions: "Proceed?"="Yes". You can now continue with the user's answers in mind."#
        XCTAssertEqual(AgentAnsweredQuestions.claudeReply(older, asked: nil), [.init(question: "Proceed?", answer: "Yes")])
    }

    func testClaudeTextThatIsNotAWholeAnswerStaysRaw() {
        for text in [
            "The user did not answer the questions.",
            "The user responded: just do it",
            #"Your questions have been answered: "Proceed?"="Yes"."#,
            #"Your questions have been answered: Proceed=Yes. You can now continue with these answers in mind."#,
            #"Your questions have been answered: "Proceed?"="Yes" trailing. You can now continue with these answers in mind."#,
        ] {
            XCTAssertNil(AgentAnsweredQuestions.claudeReply(text, asked: nil), text)
        }
        // An answer naming none of the call's questions isn't this call's.
        let other = #"Your questions have been answered: "Other?"="Yes". You can now continue with these answers in mind."#
        XCTAssertNil(AgentAnsweredQuestions.claudeReply(other, asked: AgentClaudeQuestion.asked(askPreview)))
    }

    // MARK: Runtime

    private func snapshot(_ provider: AgentProviderID, _ records: [AgentProjectionRecord]) async -> AgentThreadSnapshot {
        let thread = AgentThreadID(hostID: UUID(uuidString: "A11CE000-0000-4000-8000-000000000002")!, providerID: provider, providerSessionID: "answered-\(provider.rawValue)")!
        let runtime = AgentCenterRuntime()
        await runtime.register(.init(id: thread, title: "Answered", providerName: provider.rawValue, availability: .init(content: true, status: true, actions: false, spawn: false, fork: false, search: true)))
        _ = await runtime.apply(page: AgentProjectionPage(sourceIdentity: "answered-fixture", records: records, cursor: nil, hasMore: false)!, to: thread)
        return await runtime.snapshot(for: thread)!
    }

    func testCodexReplyRendersAsTheSnapshotsAnswerCard() async {
        let reply = #"<send_user_message_question_reply> [{"answer":"Yes","question":"Continue?"}] </send_user_message_question_reply>"#
        let snapshot = await snapshot(.codex, [
            record(1, "ask", ["type": .string("tool_call"), "name": .string("request_user_input"), "text": .string("Continue?")]),
            record(2, "reply", ["type": .string("user"), "text": .string(reply)]),
            record(3, "plain", ["type": .string("user"), "text": .string("Thanks")]),
        ])
        let message = snapshot.messages.first { $0.recordID == "reply" }
        XCTAssertEqual(message?.role, .user)
        XCTAssertEqual(message?.blocks, [.answeredQuestions([.init(question: "Continue?", answer: "Yes")])])
        XCTAssertEqual(snapshot.messages.first { $0.recordID == "plain" }?.blocks, [.text("Thanks")])
    }

    func testCodexToolReplyRendersAsTheSnapshotsAnswerCardOutsideTheRun() async {
        let output = #"{"answers":{"accent":{"answers":["Indigo (Recommended)"]},"location":{"answers":["Skip","user_note: not today"]}}}"#
        let snapshot = await snapshot(.codex, [
            record(1, "ask", ["type": .string("tool_call"), "name": .string("request_user_input"), "text": .string(codexArguments), "toolCallID": .string("call_answered")]),
            record(2, "answer", ["type": .string("tool_result"), "text": .string(output), "toolCallID": .string("call_answered")]),
            record(3, "echo", ["type": .string("tool_call"), "name": .string("exec_command"), "text": .string(#"{"cmd":"cat answers.json"}"#), "toolCallID": .string("call_echo")]),
            record(4, "echoed", ["type": .string("tool_result"), "text": .string(output), "toolCallID": .string("call_echo")]),
            record(5, "late", ["type": .string("tool_result"), "text": .string(output), "toolCallID": .string("call_unknown")]),
        ])
        let message = snapshot.messages.first { $0.recordID == "answer" }
        XCTAssertEqual(message?.role, .user)
        XCTAssertEqual(message?.blocks, [.answeredQuestions([
            .init(header: "Accent", question: "Which accent should Codex QA use?", answer: "Indigo (Recommended)"),
            .init(header: "Location", question: "Where should Codex QA run?", answer: "Skip", note: "not today"),
        ])])
        // Another tool's output, or one with no call, stays that output.
        for id in ["echoed", "late"] {
            let blocks = snapshot.messages.first { $0.recordID == id }?.blocks ?? []
            XCTAssertFalse(blocks.contains { if case .answeredQuestions = $0 { return true }; return false }, "\(id): \(blocks)")
        }
        let runs = AgentTranscriptGrouping.toolRunDescriptors(snapshot.messages)
        XCTAssertFalse(runs.flatMap(\.entryIDs).contains { $0.hasPrefix("answer") })
    }

    func testClaudeAnswerLeavesTheToolRunAndKeepsTheRawResultForTracking() async {
        let answer = #"Your questions have been answered: "Which tests should run?"="Unit", "Where should they run?"="Fixture". You can now continue with these answers in mind."#
        let snapshot = await snapshot(.claude, [
            record(1, "ask", ["type": .string("tool_call"), "name": .string("AskUserQuestion"), "text": .string(askPreview), "toolCallID": .string("toolu_01answered")]),
            record(2, "answer", ["type": .string("tool_result"), "text": .string(answer), "toolCallID": .string("toolu_01answered")]),
        ])
        let message = snapshot.messages.first { $0.recordID == "answer" }
        XCTAssertEqual(message?.role, .user)
        XCTAssertEqual(message?.blocks, [.answeredQuestions([
            .init(header: "Scope", question: "Which tests should run?", answer: "Unit"),
            .init(header: "Host", question: "Where should they run?", answer: "Fixture"),
        ])])
        // The answers stand outside the run that keeps the call.
        let runs = AgentTranscriptGrouping.toolRunDescriptors(snapshot.messages)
        XCTAssertEqual(runs.count, 1)
        XCTAssertFalse(runs.flatMap(\.entryIDs).contains { $0.hasPrefix("answer") })
    }

    func testAnotherToolsResultQuotingTheSentenceStaysItsOutput() async {
        let echoed = #"Your questions have been answered: "Proceed?"="Yes". You can now continue with these answers in mind."#
        let snapshot = await snapshot(.claude, [
            record(1, "echo", ["type": .string("tool_call"), "name": .string("Bash"), "text": .string(#"{"command":"cat fixture.txt"}"#), "toolCallID": .string("toolu_01echo")]),
            record(2, "output", ["type": .string("tool_result"), "text": .string(echoed), "toolCallID": .string("toolu_01echo")]),
        ])
        let blocks = snapshot.messages.first { $0.recordID == "output" }?.blocks ?? []
        XCTAssertFalse(blocks.contains { if case .answeredQuestions = $0 { return true }; return false }, "\(blocks)")
    }
}
