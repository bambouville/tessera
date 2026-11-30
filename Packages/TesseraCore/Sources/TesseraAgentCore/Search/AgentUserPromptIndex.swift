import Foundation

/// A Claude slash command as the person typed it (`/review api`). Claude
/// records one as tags (`<command-name>/review</command-name>`, with
/// `<command-message>` and `<command-args>` in either order), which the Agent
/// Host gives the system role. The transcript shows it on the person's side
/// in monospace, and the prompt list lists it as typed.
public enum AgentSlashCommand {
    /// Tags holding more than this are not a command line.
    static let maximumBytes = 16_384

    /// The command line of a record's text made only of command tags: a name
    /// starting with "/", its arguments when there are any, nothing else.
    public static func parse(_ raw: String) -> String? {
        guard raw.utf8.count <= maximumBytes else { return nil }
        var rest = Substring(raw).drop(while: \.isWhitespace)
        var name: String?
        var args = ""
        while !rest.isEmpty {
            guard rest.hasPrefix("<command-"), let close = rest.firstIndex(of: ">") else { return nil }
            let tag = rest[rest.index(rest.startIndex, offsetBy: 9)..<close]
            guard !tag.isEmpty, tag.count <= 32, tag.allSatisfy({ $0.isASCII && ($0.isLowercase || $0 == "-") }) else { return nil }
            let body = rest[rest.index(after: close)...]
            guard let end = body.range(of: "</command-\(tag)>") else { return nil }
            let value = body[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            switch tag {
            case "name":
                guard name == nil, value.hasPrefix("/"), value.count > 1, !value.contains(where: \.isWhitespace) else { return nil }
                name = value
            case "args": args = value
            default: break
            }
            rest = body[end.upperBound...].drop(while: \.isWhitespace)
        }
        guard let name else { return nil }
        return args.isEmpty ? name : name + " " + args
    }

    /// Markdown for the transcript: inline code on one line, else a fence
    /// longer than any backtick run inside.
    public static func markdown(_ line: String) -> String {
        if !line.contains("`"), !line.contains(where: \.isNewline) { return "`" + line + "`" }
        var longest = 0, run = 0
        for character in line { run = character == "`" ? run + 1 : 0; longest = max(longest, run) }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + "\n" + line + "\n" + fence
    }

    /// The command line of a message the normalizer made from one; nil for
    /// anything else, prose that happens to start with "/" included.
    public static func line(of message: AgentMessage) -> String? {
        message.role == .user ? message.slashCommandLine : nil
    }
}

extension AgentMessage {
    /// A slash command the transcript shows on the person's side. Status,
    /// receipt, title and question tracking treat it as they treated the
    /// system record it came from: not a prompt they wrote.
    public var isSlashCommand: Bool { AgentSlashCommand.line(of: self) != nil }
}

/// One prompt the person sent, as the prompt bar and list show it.
public struct AgentUserPrompt: Equatable, Codable, Sendable, Identifiable {
    public let recordID: String
    /// Where the record stands, for opening the conversation there (a seek),
    /// as a search result carries it. Older sources may omit some coordinates.
    public let sequence: UInt64?
    public let sourceOffset: UInt64?
    public let seekToken: String?
    /// Canonical generation within which sequence is comparable.
    public let positionSource: String?
    public let displayTime: Date?
    /// One line: line breaks and code fences folded away, at most
    /// `AgentUserPromptIndex.maximumLineCharacters`.
    public let line: String
    /// The available authored body when it differs from the folded line.
    public let text: String?
    /// Whether the prompt says more than `line` shows.
    public let longer: Bool
    /// True when the available text was clipped by the host or by Core.
    public let textIsIncomplete: Bool?
    public let attachments: [String]
    public let isCommand: Bool

    public var id: String { recordID }

    public init(recordID: String, sequence: UInt64? = nil, sourceOffset: UInt64? = nil, seekToken: String? = nil,
                displayTime: Date? = nil, line: String, text: String? = nil, longer: Bool = false,
                attachments: [String] = [], isCommand: Bool = false, textIsIncomplete: Bool? = nil) {
        self.recordID = recordID; self.sequence = sequence; self.sourceOffset = sourceOffset
        self.positionSource = sequence.flatMap { Self.positionSource(recordID: recordID, sequence: $0) }
        self.textIsIncomplete = textIsIncomplete
        self.seekToken = seekToken; self.displayTime = displayTime; self.line = line; self.text = text
        self.longer = longer || text != nil; self.attachments = attachments; self.isCommand = isCommand
    }

    /// The jump to this prompt, as a search match opens.
    public func landing(threadID: AgentThreadID) -> AgentSearchResult {
        AgentSearchResult(threadID: threadID, recordID: recordID, excerpt: String(line.prefix(200)),
                          sequence: sequence, sourceOffset: sourceOffset, seekToken: seekToken)
    }

    public var availableText: String { text ?? line }
    public var hasWholeText: Bool { textIsIncomplete != true && (text != nil || !longer) }

    public static func positionSource(recordID: String, sequence: UInt64) -> String? {
        let suffix = ":\(sequence)"
        guard recordID.hasSuffix(suffix),
              ["claude-chain:", "pi-chain:", "kimi-history:", "codex-history:"].contains(where: recordID.hasPrefix)
        else { return nil }
        return String(recordID.dropLast(suffix.count))
    }

    func keepingPosition(of other: AgentUserPrompt) -> AgentUserPrompt {
        // Loaded text wins if complete. Otherwise keep a complete scan copy,
        // or the longer available preview.
        let body = hasWholeText || !other.hasWholeText && availableText.utf8.count >= other.availableText.utf8.count ? self : other
        return .init(recordID: recordID, sequence: sequence ?? other.sequence, sourceOffset: sourceOffset ?? other.sourceOffset,
              seekToken: seekToken ?? other.seekToken, displayTime: displayTime ?? other.displayTime,
              line: line, text: body.text ?? (body.line != line ? body.line : nil),
              longer: body.longer, attachments: attachments, isCommand: isCommand,
              textIsIncomplete: body.textIsIncomplete)
    }

}

/// The prompts of one thread: what the Agent Host's scan found (`prompts.v1`)
/// and what loaded history holds, merged by record. Shared by both apps, so
/// what counts as a prompt is the transcript's own rule.
public struct AgentUserPromptIndex: Equatable, Codable, Sendable {
    public static let maximumPrompts = 2_000
    public static let maximumLineCharacters = 400
    public static let maximumTextBytes = 16_384
    /// Whole prompts kept from scans; past it, older prompts keep their line
    /// and expand by jumping to them.
    public static let maximumTextBudget = 2 * 1_048_576

    /// The host's scan, newest first as found.
    public private(set) var scanned: [AgentUserPrompt] = []
    /// The scan reached the transcript's start: numbering is exact.
    public private(set) var scanComplete = false
    /// The scan stopped at `maximumPrompts`: older prompts exist unlisted.
    public private(set) var capped = false
    /// A scan ran or runs; without one, the list is loaded history.
    public private(set) var hasScan = false
    private var textBytes = 0
    private var scanOmitted: Bool?

    public init() {}

    // MARK: Classification

    /// The prompt a transcript message is, if it is one: the person's text or
    /// attachments, or a slash command they typed. Not tool results, the
    /// interrupt marker, `!` shell commands or answered questions.
    public static func entry(for message: AgentMessage, record: AgentProjectionRecord? = nil,
                             sequence: UInt64? = nil, includesText: Bool = false) -> AgentUserPrompt? {
        guard message.role == .user, !AgentClaudeQuestion.isInterruptMarker(message) else { return nil }
        let command = AgentSlashCommand.line(of: message)
        let whole = command ?? fullText(of: message) ?? ""
        let attachments = message.blocks.lazy.compactMap { block -> String? in
            guard case .attachment(let name, _) = block else { return nil }
            return String(name.prefix(120))
        }.prefix(4)
        guard !whole.isEmpty || !attachments.isEmpty else { return nil }
        let line = fold(whole)
        let longer = line != whole
        let retainsText = includesText && longer
        let limitText = retainsText && record != nil && whole.utf8.count > maximumTextBytes
        let text = retainsText ? (limitText ? clip(whole) : whole) : nil
        let incomplete = message.blocks.contains(.shortenedPreviewNotice) || limitText
        return .init(recordID: message.recordID, sequence: record?.sequence ?? sequence, sourceOffset: record?.sourceOffset,
                     seekToken: record?.seekToken, displayTime: message.displayTime, line: line, text: text,
                     longer: longer || incomplete, attachments: Array(attachments), isCommand: command != nil,
                     textIsIncomplete: incomplete ? true : nil)
    }

    /// The prompts among loaded messages, in transcript order.
    public static func entries(in messages: [AgentMessage]) -> [AgentUserPrompt] {
        messages.compactMap { entry(for: $0) }
    }

    /// The whole prompt a loaded message holds, as the list expands it.
    public static func fullText(of message: AgentMessage) -> String? {
        if let command = AgentSlashCommand.line(of: message) { return command }
        let texts = message.blocks.compactMap { block -> String? in
            switch block {
            case .text(let value), .queuedMessage(let value): return AgentDisplayText.sanitize(value)
            default: return nil
            }
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    /// Line breaks and runs of space folded to one space, code fences
    /// dropped, cut on a character at `maximumLineCharacters` with "…".
    public static func fold(_ text: String) -> String {
        var line = ""
        var remaining = maximumLineCharacters
        var start = text.startIndex
        while start < text.endIndex {
            let end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let word = text[start..<end]
            start = end == text.endIndex ? end : text.index(after: end)
            // A fence's info string goes with it.
            guard !word.isEmpty, !word.hasPrefix("```") else { continue }
            if !line.isEmpty {
                guard remaining > 0 else { return String(line.dropLast()) + "…" }
                line.append(" ")
                remaining -= 1
            }
            let prefix = word.prefix(remaining + 1)
            line += prefix
            remaining -= prefix.count
            if remaining < 0 { break }
        }
        if remaining < 0 {
            return String(line.prefix(maximumLineCharacters - 1)) + "…"
        }
        return line
    }

    // MARK: Host scan

    /// The prompts among one scan reply's candidates, newest first as the host
    /// sent them. A candidate of another thread is dropped.
    public static func entries(in reply: AgentHostSearchReply, thread: String, threadID: AgentThreadID) -> [AgentUserPrompt] {
        let normalizer = AgentTranscriptNormalizer()
        return reply.candidates.compactMap { candidate in
            guard candidate.thread == thread,
                  let message = normalizer.normalize(providerID: threadID.providerID, record: candidate.record).message else { return nil }
            // The transcript's own presentation (answered questions).
            let shown = AgentCenterRuntime.presentationMessages([message], providerID: threadID.providerID)
            return shown.first.flatMap { entry(for: $0, record: candidate.record, includesText: true) }
        }
    }

    private static func clip(_ text: String) -> String {
        guard text.utf8.count > maximumTextBytes else { return text }
        let limit = maximumTextBytes - 3
        var bytes = 0
        let prefix = text.prefix(while: { character in
            bytes += String(character).utf8.count
            return bytes <= limit
        })
        return prefix + "…"

    }

    /// A scan starts (again): what it finds replaces the last one's.
    public mutating func beginScan() {
        scanned = []; scanComplete = false; capped = false; hasScan = true; textBytes = 0; scanOmitted = nil
    }

    /// One scan reply's prompts, older than those before it. `finished` when
    /// the host has no more of the thread. Returns whether the scan should
    /// stop (finished or capped).
    @discardableResult
    public mutating func appendScan(_ found: [AgentUserPrompt], finished: Bool, omitted: Bool = false) -> Bool {
        if omitted { scanOmitted = true }
        var known = Set(scanned.map(\.recordID))
        for var entry in found where known.insert(entry.recordID).inserted {
            guard scanned.count < Self.maximumPrompts else { capped = true; break }
            if let text = entry.text {
                if textBytes + text.utf8.count > Self.maximumTextBudget {
                    entry = .init(recordID: entry.recordID, sequence: entry.sequence, sourceOffset: entry.sourceOffset,
                                  seekToken: entry.seekToken, displayTime: entry.displayTime, line: entry.line,
                                  longer: true, attachments: entry.attachments, isCommand: entry.isCommand,
                                  textIsIncomplete: entry.textIsIncomplete)
                } else { textBytes += text.utf8.count }
            }
            scanned.append(entry)
        }
        if scanned.count >= Self.maximumPrompts && !finished { capped = true }
        if finished && !capped { scanComplete = true }
        return finished || capped
    }

    /// The host could not scan (an older host, a provider it cannot read):
    /// the list covers loaded history.
    public mutating func abandonScan() {
        scanned = []; scanComplete = false; capped = false; hasScan = false; textBytes = 0; scanOmitted = nil
    }

    // MARK: Merge

    public struct Merge {
        public let entries: [AgentUserPrompt]
        public let exact: Bool
        public let capped: Bool
        public let usedScan: Bool
    }

    public func merged(with loaded: [AgentUserPrompt]) -> [AgentUserPrompt] {
        merge(with: loaded, hasOlder: false, hasNewer: false).entries
    }

    public func merge(with loaded: [AgentUserPrompt], hasOlder: Bool, hasNewer: Bool) -> Merge {
        let scan = Array(scanned.reversed())
        let positions = Dictionary(scan.enumerated().map { ($1.recordID, $0) }, uniquingKeysWith: { first, _ in first })
        let source = scan.first?.positionSource
        let comparable = source != nil && scan.allSatisfy { $0.positionSource == source && $0.sequence != nil }
            && loaded.allSatisfy { $0.positionSource == source && $0.sequence != nil }
        let anchors = loaded.compactMap { positions[$0.recordID] }
        // Relative positions (OpenCode, for example) need a shared record.
        // When even that is missing, show the readable window on its own.
        let useScan = hasScan && (loaded.isEmpty || scan.isEmpty || comparable || !anchors.isEmpty)
        var result: [AgentUserPrompt] = []
        if !useScan || scan.isEmpty {
            result = loaded
        } else if comparable {
            var next = 0
            for entry in loaded {
                while next < scan.count, scan[next].sequence! < entry.sequence! {
                    result.append(scan[next])
                    next += 1
                }
                if next < scan.count, scan[next].recordID == entry.recordID {
                    result.append(entry.keepingPosition(of: scan[next]))
                    next += 1
                } else {
                    result.append(entry)
                }
            }
            result += scan[next...]
        } else {
            var next = 0
            var pending: [AgentUserPrompt] = []
            for entry in loaded {
                guard let anchor = positions[entry.recordID], anchor >= next else {
                    if positions[entry.recordID] == nil { pending.append(entry) }
                    continue
                }
                result += scan[next..<anchor]
                result += pending
                pending.removeAll(keepingCapacity: true)
                result.append(entry.keepingPosition(of: scan[anchor]))
                next = anchor + 1
            }
            result += scan[next...]
            result += pending
        }
        let truncated = result.count > Self.maximumPrompts
        let capped = truncated || useScan && self.capped
        return .init(entries: truncated ? Array(result.suffix(Self.maximumPrompts)) : result,
                     exact: !capped && (useScan ? scanComplete && scanOmitted != true : !hasOlder && !hasNewer),
                     capped: capped, usedScan: useScan)
    }
}
