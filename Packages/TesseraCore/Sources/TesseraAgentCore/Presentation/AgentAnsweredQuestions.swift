import Foundation

/// The person's answers in an agent's own question dialog, as transcripts
/// record them. Codex writes either a user message that wraps a JSON array in
/// `<send_user_message_question_reply>`, or (the TUI, 0.162) its
/// request_user_input call's output, `{"answers":{"<id>":{"answers":[…]}}}`;
/// Claude writes its AskUserQuestion result as a sentence
/// (`Your questions have been answered: "Q"="A", …`). Agent Center showed the
/// first raw and buried the others in a tool run.
///
/// Presentation only: the runtime's own messages keep the records as they
/// are, so waiting-question and interrupt tracking still read Claude's tool
/// result and the person's text. Anything that doesn't parse whole stays raw.
enum AgentAnsweredQuestions {
    static func presentationMessages(_ messages: [AgentMessage], providerID: AgentProviderID) -> [AgentMessage] {
        switch providerID {
        case .codex: return codexMessages(messages)
        case .claude: return claudeMessages(messages)
        default: return messages
        }
    }

    // MARK: Codex

    static let codexOpen = "<send_user_message_question_reply>"
    static let codexClose = "</send_user_message_question_reply>"

    static let codexAskTool = "request_user_input"
    /// The choice Codex's TUI adds to every question; typed text follows it as a note.
    static let codexOtherLabel = "None of the above"
    static let codexNotePrefix = "user_note: "

    struct CodexAsked: Equatable {
        var id: String
        var header: String?
        var question: String
        var labels: Set<String>
    }

    private static func codexMessages(_ messages: [AgentMessage]) -> [AgentMessage] {
        var asked: [String: [CodexAsked]] = [:]
        var tools: [String: String] = [:]
        var result = messages
        var changed = false
        for (index, message) in messages.enumerated() {
            if message.role == .user, message.blocks.count == 1, case .text(let text) = message.blocks[0],
               text.contains(codexOpen), let answers = codexReply(text) {
                result[index] = .init(recordID: message.recordID, role: .user, displayTime: message.displayTime,
                                      blocks: [.answeredQuestions(answers)])
                changed = true
                continue
            }
            var blocks = message.blocks
            var replaced = false
            for (position, block) in message.blocks.enumerated() {
                switch block {
                case .toolCall(name: let name, preview: let preview, callID: let id?):
                    tools[id] = name
                    if name == codexAskTool, let questions = codexAsked(preview) { asked[id] = questions }
                case .toolResult(preview: let preview, truncated: false, callID: let id?):
                    // Only the output of this call's own request_user_input, read with its questions.
                    guard tools[id] == codexAskTool, let questions = asked[id],
                          let answers = codexToolReply(preview, asked: questions) else { continue }
                    blocks[position] = .answeredQuestions(answers)
                    replaced = true
                default:
                    continue
                }
            }
            guard replaced else { continue }
            // The answers alone are the person's: they sit on their side like a message.
            result[index] = .init(recordID: message.recordID, role: blocks.count == 1 ? .user : message.role,
                                  displayTime: message.displayTime, blocks: blocks)
            changed = true
        }
        return changed ? result : messages
    }

    /// request_user_input's questions, from its call's arguments.
    static func codexAsked(_ arguments: String) -> [CodexAsked]? {
        guard let questions = (try? JSONDecoder().decode(AgentJSONValue.self, from: Data(arguments.utf8)))?
                .objectValue?["questions"]?.arrayValue,
              !questions.isEmpty, questions.count <= 64 else { return nil }
        var asked: [CodexAsked] = []
        for item in questions {
            guard let object = item.objectValue, let id = object["id"]?.stringValue, !id.isEmpty,
                  let question = object["question"]?.stringValue else { return nil }
            let labels = (object["options"]?.arrayValue ?? []).compactMap { $0.objectValue?["label"]?.stringValue }
            asked.append(.init(id: id, header: object["header"]?.stringValue, question: question, labels: Set(labels)))
        }
        // Answers map by id: a repeated id can't say which question it answers.
        return Set(asked.map(\.id)).count == asked.count ? asked : nil
    }

    /// The answers in request_user_input's output, in the order asked, or nil to keep
    /// the output as it is. An unanswered question is left out; an answer for a
    /// question that wasn't asked means this isn't that call's output.
    static func codexToolReply(_ output: String, asked: [CodexAsked]) -> [AgentAnsweredQuestion]? {
        guard let map = (try? JSONDecoder().decode(AgentJSONValue.self, from: Data(output.utf8)))?
                .objectValue?["answers"]?.objectValue else { return nil }
        let ids = Set(asked.map(\.id))
        guard map.keys.allSatisfy(ids.contains) else { return nil }
        var answers: [AgentAnsweredQuestion] = []
        for question in asked {
            guard let entry = map[question.id] else { continue }
            guard let list = entry.objectValue?["answers"]?.arrayValue else { return nil }
            let items = list.compactMap(\.stringValue)
            guard items.count == list.count else { return nil }
            let notes = items.filter { $0.hasPrefix(codexNotePrefix) }.map { String($0.dropFirst(codexNotePrefix.count)) }
            let choices = items.filter { !$0.hasPrefix(codexNotePrefix) }
            guard !choices.isEmpty || !notes.isEmpty else { continue }
            let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
            // "Other" with typed text: the text is the answer (unless the agent offered
            // a choice of that name itself).
            if choices == [codexOtherLabel], !question.labels.contains(codexOtherLabel), let note {
                answers.append(.init(header: question.header, question: question.question, answer: note))
                continue
            }
            answers.append(.init(header: question.header, question: question.question,
                                 answer: choices.isEmpty ? nil : choices.joined(separator: ", "), note: note))
        }
        return answers.isEmpty ? nil : answers
    }

    /// The answers of a whole reply, or nil to keep the text as it is.
    static func codexReply(_ text: String) -> [AgentAnsweredQuestion]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(codexOpen), trimmed.hasSuffix(codexClose),
              trimmed.count > codexOpen.count + codexClose.count else { return nil }
        let body = trimmed.dropFirst(codexOpen.count).dropLast(codexClose.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let items = (try? JSONDecoder().decode(AgentJSONValue.self, from: Data(body.utf8)))?.arrayValue,
              !items.isEmpty, items.count <= 64 else { return nil }
        var answers: [AgentAnsweredQuestion] = []
        for item in items {
            guard let object = item.objectValue, let question = object["question"]?.stringValue,
                  let answer = answerText(object["answer"] ?? object["answers"]) else { return nil }
            answers.append(.init(header: object["header"]?.stringValue, question: question, answer: answer))
        }
        return answers
    }

    /// A choice, or a multiple choice's list.
    private static func answerText(_ value: AgentJSONValue?) -> String? {
        if let text = value?.stringValue { return text }
        guard let list = value?.arrayValue, !list.isEmpty else { return nil }
        let texts = list.compactMap(\.stringValue)
        return texts.count == list.count ? texts.joined(separator: ", ") : nil
    }

    // MARK: Claude

    /// Claude Code's sentences around the answers, newest first: the answers
    /// matched the options, the person typed or noted something, and the
    /// wording of releases before 2.1.3xx.
    static let claudeSentences: [(prefix: String, suffix: String)] = [
        ("Your questions have been answered: ", ". You can now continue with these answers in mind."),
        ("The user answered: ", ". Read the answers carefully \u{2014} they may request clarification, changes, or that you not proceed \u{2014} and follow what they actually say."),
        ("User has answered your questions: ", ". You can now continue with the user's answers in mind."),
    ]

    private static func claudeMessages(_ messages: [AgentMessage]) -> [AgentMessage] {
        var asked: [String: [AgentClaudeQuestion.Asked]] = [:]
        // Every call's tool: another tool's result quoting the sentence (an agent
        // echoing it) is that tool's output, not the person's answers.
        var tools: [String: String] = [:]
        var result = messages
        var changed = false
        for (index, message) in messages.enumerated() {
            var blocks = message.blocks
            var replaced = false
            for (position, block) in message.blocks.enumerated() {
                switch block {
                case .toolCall(name: let name, preview: let preview, callID: let id?):
                    tools[id] = name
                    if name == "AskUserQuestion", let questions = AgentClaudeQuestion.asked(preview) { asked[id] = questions }
                case .toolResult(preview: let preview, truncated: false, callID: let id):
                    if let id, let tool = tools[id], tool != "AskUserQuestion" { continue }
                    guard let answers = claudeReply(preview, asked: id.flatMap { asked[$0] }) else { continue }
                    blocks[position] = .answeredQuestions(answers)
                    replaced = true
                default:
                    continue
                }
            }
            guard replaced else { continue }
            // The answers alone are the person's: they sit on their side like a message.
            result[index] = .init(recordID: message.recordID, role: blocks.count == 1 ? .user : message.role,
                                  displayTime: message.displayTime, blocks: blocks)
            changed = true
        }
        return changed ? result : messages
    }

    /// Claude quotes each question and answer without escaping either. With
    /// the call's own questions the sentence splits exactly; without them
    /// (the call is on an older page, or its preview was cut short) it splits
    /// at each `", "Q"=`, which only text quoting that pattern can mislead.
    static func claudeReply(_ text: String, asked: [AgentClaudeQuestion.Asked]?) -> [AgentAnsweredQuestion]? {
        guard let sentence = claudeSentences.first(where: { text.hasPrefix($0.prefix) && text.hasSuffix($0.suffix) }),
              text.count > sentence.prefix.count + sentence.suffix.count else { return nil }
        let body = text.dropFirst(sentence.prefix.count).dropLast(sentence.suffix.count)
        var rest = Substring(body)
        var remaining = (asked ?? [])[...]
        var answers: [AgentAnsweredQuestion] = []
        while !rest.isEmpty {
            guard rest.hasPrefix("\""), answers.count < 64 else { return nil }
            let header: String?, question: Substring, answerStart: Substring.Index, next: Substring.Index?
            // The question's option previews by label, when the call is known.
            let previews: [String: String]?
            if !remaining.isEmpty {
                // A question left unanswered is left out of the sentence.
                guard let found = remaining.firstIndex(where: { rest.hasPrefix(lead($0.question)) }) else { return nil }
                let item = remaining[found]
                remaining = remaining[remaining.index(after: found)...]
                header = item.header
                previews = Dictionary(item.options.compactMap { option in option.preview.map { (option.label, $0) } },
                                      uniquingKeysWith: { first, _ in first })
                question = rest.dropFirst().prefix(item.question.count)
                answerStart = rest.index(rest.startIndex, offsetBy: lead(item.question).count)
                next = remaining.compactMap { rest[answerStart...].range(of: ", " + lead($0.question))?.lowerBound }.min()
            } else {
                guard let marker = self.marker(in: rest.dropFirst()) else { return nil }
                header = nil
                previews = nil
                question = rest[rest.index(after: rest.startIndex)..<marker]
                answerStart = rest.index(marker, offsetBy: 2)
                // The next item starts at the last `, "` before its own marker.
                next = self.marker(in: rest[rest.index(after: answerStart)...]).flatMap {
                    rest[answerStart..<$0].range(of: ", \"", options: .backwards)?.lowerBound
                }
            }
            guard !question.isEmpty, let parts = split(rest[answerStart..<(next ?? rest.endIndex)], previews: previews) else { return nil }
            answers.append(.init(header: header, question: String(question), answer: parts.answer, note: parts.note))
            rest = next.map { rest[rest.index($0, offsetBy: 2)...] } ?? ""
        }
        return answers.isEmpty ? nil : answers
    }

    private static let unselected = "(no option selected)"

    /// `"Q"=`, which an answer or `(no option selected)` follows.
    private static func lead(_ question: String) -> String { "\"" + question + "\"=" }

    /// Where the first `"="` or `"=(no option selected)` starts.
    private static func marker(in text: Substring) -> Substring.Index? {
        [text.range(of: "\"=\""), text.range(of: "\"=" + unselected)].compactMap { $0?.lowerBound }.min()
    }

    /// `"A"` or `(no option selected)`, then the preview the person chose and
    /// their notes: ` selected preview:\n…` and ` notes: …`. The preview
    /// repeats what the dialog showed, so only the notes are kept. Either may
    /// contain ` notes: `, so a preview is removed only as the call wrote it
    /// (`previews`, by option label); without the call it stays raw.
    private static func split(_ part: Substring, previews: [String: String]?) -> (answer: String?, note: String?)? {
        let answer: String?
        var tail: Substring
        if part.hasPrefix(unselected) {
            answer = nil
            tail = part.dropFirst(unselected.count)
        } else {
            guard part.hasPrefix("\"") else { return nil }
            let quoted = part.dropFirst()
            let end = [quoted.range(of: "\" selected preview:\n"), quoted.range(of: "\" notes: ")]
                .compactMap { $0?.lowerBound }.min()
            if let end {
                answer = String(quoted[..<end])
                tail = quoted[quoted.index(after: end)...]
            } else {
                guard quoted.hasSuffix("\"") else { return nil }
                answer = String(quoted.dropLast())
                tail = ""
            }
        }
        var note: String?
        if tail.hasPrefix(" notes: ") {
            note = String(tail.dropFirst(" notes: ".count))
        } else if tail.hasPrefix(" selected preview:\n") {
            guard let answer, let preview = previews?[answer], tail.hasPrefix(" selected preview:\n" + preview) else { return nil }
            let after = tail.dropFirst(" selected preview:\n".count + preview.count)
            if after.hasPrefix(" notes: ") { note = String(after.dropFirst(" notes: ".count)) } else if !after.isEmpty { return nil }
        } else if !tail.isEmpty {
            return nil
        }
        note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        if note?.isEmpty == true { note = nil }
        guard answer != nil || note != nil else { return nil }
        return (answer, note)
    }
}
