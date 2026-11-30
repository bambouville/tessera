import Foundation
import Crypto

/// Agent wire format reuses ReviewComment in memory; only document review maps
/// text/sentAt to comment/sent_at. Change-set v1 keys remain untouched.
private struct DocumentCommentWire: Codable {
    var id: String; var anchor: ReviewAnchor; var comment: String
    var sent_at: String?; var placement: String?; var first_saved_at: String?; var recipient: String?
    init(_ c: ReviewComment) {
        id = c.id; anchor = c.anchor; comment = c.text; sent_at = c.sentAt; placement = c.placement
        first_saved_at = c.firstSavedAt; recipient = c.recipient
    }
    var value: ReviewComment {
        .init(id: id, anchor: anchor, text: comment, sentAt: sent_at, placement: placement,
              firstSavedAt: first_saved_at, recipient: recipient)
    }
}
public struct DocumentReviewDocument: Codable, Equatable, Sendable {
    public var kind = "tessera.document-review"
    public var version = 1
    public var document: ReviewDocumentIdentity
    public var savedAt: String
    /// Intended agent name for this save; absent for Copy. Original per-comment
    /// recipient metadata survives subsequent cumulative saves.
    public var recipient: String?
    /// This save's own note; a later save never inherits it.
    public var summary: String?
    public var comments: [ReviewComment]
    public init(document: ReviewDocumentIdentity, savedAt: String, recipient: String? = nil,
                summary: String? = nil, comments: [ReviewComment]) {
        self.document = document; self.savedAt = savedAt; self.recipient = recipient
        self.summary = summary; self.comments = comments
    }
    private enum CodingKeys: String, CodingKey { case kind, version, document, savedAt = "saved_at", recipient, summary, comments }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind); version = try c.decode(Int.self, forKey: .version)
        document = try c.decode(ReviewDocumentIdentity.self, forKey: .document); savedAt = try c.decode(String.self, forKey: .savedAt)
        recipient = try c.decodeIfPresent(String.self, forKey: .recipient); summary = try c.decodeIfPresent(String.self, forKey: .summary)
        comments = try c.decode([DocumentCommentWire].self, forKey: .comments).map(\.value)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind); try c.encode(version, forKey: .version); try c.encode(document, forKey: .document)
        try c.encode(savedAt, forKey: .savedAt); try c.encodeIfPresent(recipient, forKey: .recipient)
        try c.encodeIfPresent(summary, forKey: .summary); try c.encode(comments.map(DocumentCommentWire.init), forKey: .comments)
    }
    public func json() throws -> Data {
        guard kind == "tessera.document-review", version == 1 else { throw ChangesetError.unsupportedVersion }
        try DocumentReviewCodec.validateIdentity(document)
        let saved = try DocumentReviewCodec.date(savedAt)
        try DocumentReviewCodec.validateRecipient(recipient)
        guard (summary?.utf8.count ?? 0) <= DocumentReviewLimits.quoteBytes else { throw ChangesetError.invalidArgument }
        try DocumentReviewCodec.validateComments(comments, document: document, allowEmpty: false)
        for c in comments {
            guard let firstSavedAt = c.firstSavedAt,
                  try DocumentReviewCodec.date(firstSavedAt) <= saved else { throw ChangesetError.invalidArgument }
        }
        return try DocumentReviewCodec.encode(self, maximum: DocumentReviewLimits.jsonBytes)
    }
}
/// The sole persisted device value: unsent draft comments and an unfinished
/// composer. Saved host reviews are never encoded into this format.
public struct DocumentReviewDeviceDrafts: Codable, Equatable, Sendable {
    public var kind = "tessera.document-review-drafts"
    public var version = 1
    public var host: String
    public var document: ReviewDocumentIdentity
    public var comments: [ReviewComment]
    public var composer: ReviewComment?
    public init(host: String, document: ReviewDocumentIdentity, comments: [ReviewComment] = [], composer: ReviewComment? = nil) {
        self.host = host; self.document = document; self.comments = comments; self.composer = composer
    }
    public func json() throws -> Data {
        try DocumentReviewCodec.validateDrafts(self)
        return try DocumentReviewCodec.encode(self, maximum: DocumentReviewLimits.draftBytes)
    }
}
/// Ephemeral host result. Do not persist this on the device.
public struct DocumentReviewSavedReview: Codable, Equatable, Sendable {
    public var review: DocumentReviewDocument
    public var bundlePath: String
    public init(review: DocumentReviewDocument, bundlePath: String) { self.review = review; self.bundlePath = bundlePath }
}
/// `none` means a successful host lookup found no review; `notLoaded` includes
/// offline and failed lookup. Never turn a read failure into `none`.
public enum DocumentReviewSavedStatus: String, Codable, Sendable { case loaded, none, notLoaded }
public struct DocumentReviewDisplayedCollection: Codable, Equatable, Sendable {
    public var comments: [ReviewComment]
    public var composer: ReviewComment?
    public var savedStatus: DocumentReviewSavedStatus
    public var summary: String?
    public var bundlePath: String?
    public var savedAt: String?
}
public enum DocumentReviewCodec {
    public static func revision(_ bytes: Data) throws -> String {
        guard bytes.count <= DocumentReviewLimits.sourceBytes else { throw ChangesetError.invalidArgument }
        return "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    public static func identity(path: ReviewBytes? = nil, address: String? = nil, kind: ReviewDocumentKind, contents: Data) throws -> ReviewDocumentIdentity {
        let d = ReviewDocumentIdentity(path: path, address: address, kind: kind, revision: try revision(contents))
        try validateIdentity(d); return d
    }
    public static func storageKey(host: String, document: ReviewDocumentIdentity) throws -> String {
        try validateIdentity(document)
        guard !host.isEmpty, host.utf8.count <= 256, !host.utf8.contains(0) else { throw ChangesetError.invalidArgument }
        // Length-framed exact host/resource bytes avoid delimiter collisions;
        // kind/revision are deliberately excluded (source/rendered share state).
        let parts = [Data(host.utf8), Data((document.path != nil ? "path" : "address").utf8), DocumentReviewAnchoring.resource(document).bytes]
        var bytes = Data()
        for part in parts { bytes.append(Data("\(part.count):".utf8)); bytes.append(part) }
        return "document-review-v1-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    /// Cross-device host lookup identity. Device-local host IDs, document kind
    /// and revision are deliberately excluded; exact resource bytes are framed.
    public static func documentKey(_ document: ReviewDocumentIdentity) throws -> String {
        try validateIdentity(document)
        let parts = [Data((document.path != nil ? "path" : "address").utf8), DocumentReviewAnchoring.resource(document).bytes]
        var bytes = Data()
        for part in parts { bytes.append(Data("\(part.count):".utf8)); bytes.append(part) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    public static func verifyContents(_ contents: Data, document: ReviewDocumentIdentity) throws {
        guard try revision(contents) == document.revision else { throw ChangesetError.invalidArgument }
    }
    public static func validateIdentity(_ d: ReviewDocumentIdentity) throws {
        guard (d.path != nil) != (d.address != nil), d.revision.hasPrefix("sha256:"), d.revision.utf8.count == 71,
              d.revision.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw ChangesetError.invalidArgument }
        if let path = d.path {
            guard path.bytes.first == 47, path.bytes.count <= 4096, !path.bytes.contains(0) else { throw ChangesetError.invalidArgument }
        }
        if let address = d.address {
            guard d.kind == .html, address.utf8.count <= 4096, !address.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
                  let url = URLComponents(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !(url.host ?? "").isEmpty, url.user == nil, url.password == nil else { throw ChangesetError.invalidArgument }
        }
    }
    static func date(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        guard value.utf8.count <= 64 else { throw ChangesetError.invalidArgument }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: value) else { throw ChangesetError.invalidArgument }
        return date
    }
    static func validateTime(_ value: String) throws { _ = try date(value) }
    static func validateRecipient(_ recipient: String?) throws {
        if let recipient {
            guard !recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, recipient.utf8.count <= 256,
                  !recipient.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw ChangesetError.invalidArgument }
        }
    }
    public static func validateAnchor(_ a: ReviewAnchor) throws {
        guard ["markdown", "html", "text"].contains(a.resourceKind), !a.path.bytes.isEmpty, a.path.bytes.count <= 4096, !a.path.bytes.contains(0), a.side == nil, a.hunkHeader == nil,
              a.contextBefore.isEmpty, a.contextAfter.isEmpty, let d = a.document,
              ["selection", "lines", "element"].contains(d.kind), d.position >= 0, d.position <= DocumentReviewLimits.sourceBytes + DocumentReviewLimits.blocks,
              d.quote.bytes.count <= DocumentReviewLimits.quoteBytes,
              a.startLine >= 0, a.endLine >= a.startLine, a.endLine <= DocumentReviewLimits.sourceBytes + 1,
              (a.startLine == 0) == (a.endLine == 0), a.quotedLines.count <= DocumentReviewLimits.quoteBytes else { throw ChangesetError.invalidArgument }
        try DocumentReviewAnchoring.validateBlocks(d.blocks, markdown: a.resourceKind == "markdown")
        if d.kind == "element" {
            guard let e = d.element, e.box == nil, a.resourceKind != "text", a.quotedLines.isEmpty else { throw ChangesetError.invalidArgument }
            _ = try DocumentReviewPageContract.element(e)
            guard a.resourceKind == "markdown" || (e.source == nil && e.headingPath == nil),
                  a.startLine == (e.source?.startLine ?? 0), a.endLine == (e.source?.endLine ?? 0) else { throw ChangesetError.invalidArgument }
        } else {
            guard d.element == nil, !d.quote.bytes.isEmpty else { throw ChangesetError.invalidArgument }
            if d.kind == "selection" {
                guard a.resourceKind != "text", a.quotedLines.isEmpty, String(data: d.quote.bytes, encoding: .utf8) != nil,
                      DocumentReviewAnchoring.normalize(d.quote.bytes) == d.quote.bytes else { throw ChangesetError.invalidArgument }
            } else {
                guard a.resourceKind != "html", a.startLine > 0, a.quotedLines.count == a.endLine - a.startLine + 1 else { throw ChangesetError.invalidArgument }
                // quotedLines and quote must describe the identical bytes.
                let records = DocumentReviewAnchoring.rawLines(d.quote.bytes)
                guard records.count == a.quotedLines.count else { throw ChangesetError.invalidArgument }
                for (i, r) in records.enumerated() {
                    var line = d.quote.bytes.subdata(in: r); if line.last == 10 { line.removeLast() }
                    guard line == a.quotedLines[i].bytes else { throw ChangesetError.invalidArgument }
                }
            }
        }
    }
    static func validateComments(_ comments: [ReviewComment], document: ReviewDocumentIdentity, allowEmpty: Bool) throws {
        guard comments.count <= DocumentReviewLimits.comments, Set(comments.map(\.id)).count == comments.count else { throw ChangesetError.invalidArgument }
        for c in comments {
            guard !c.id.isEmpty, c.id.utf8.count <= 128, c.text.utf8.count <= DocumentReviewLimits.quoteBytes,
                  allowEmpty || !c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  c.placement == nil || ["onPage", "noLongerOnPage"].contains(c.placement!),
                  c.anchor.resourceKind == document.kind.rawValue, c.anchor.path == DocumentReviewAnchoring.resource(document) else { throw ChangesetError.invalidArgument }
            try validateAnchor(c.anchor); if let t = c.sentAt { try validateTime(t) }
            if let t = c.firstSavedAt { try validateTime(t) }
            try validateRecipient(c.recipient)
            guard c.recipient == nil || c.firstSavedAt != nil else { throw ChangesetError.invalidArgument }
        }
    }
    static func validateDrafts(_ s: DocumentReviewDeviceDrafts) throws {
        guard s.kind == "tessera.document-review-drafts", s.version == 1 else { throw ChangesetError.unsupportedVersion }
        _ = try storageKey(host: s.host, document: s.document)
        try validateComments(s.comments, document: s.document, allowEmpty: false)
        if let c = s.composer {
            guard !s.comments.contains(where: { $0.id == c.id }) else { throw ChangesetError.invalidArgument }
            try validateComments([c], document: s.document, allowEmpty: true)
        }
        for c in s.comments + (s.composer.map { [$0] } ?? []) {
            guard c.sentAt == nil, c.firstSavedAt == nil, c.recipient == nil else { throw ChangesetError.invalidArgument }
        }
    }
    private static func validateSaved(_ saved: DocumentReviewSavedReview?, status: DocumentReviewSavedStatus,
                                      document: ReviewDocumentIdentity) throws {
        guard (status == .loaded) == (saved != nil) else { throw ChangesetError.invalidArgument }
        if let saved {
            _ = try saved.review.json()
            guard try documentKey(saved.review.document) == documentKey(document),
                  saved.bundlePath.hasPrefix("/"), !saved.bundlePath.utf8.contains(0),
                  saved.bundlePath.utf8.count <= 4096 else { throw ChangesetError.invalidArgument }
        }
    }
    /// Draft IDs take precedence over the same IDs in a loaded host review.
    /// A write without local send confirmation must remain visibly a draft.
    /// Missing anchors/quotes are retained without attempting a page refresh.
    public static func merge(_ drafts: DocumentReviewDeviceDrafts, saved: DocumentReviewSavedReview? = nil,
                             status: DocumentReviewSavedStatus) throws -> DocumentReviewDisplayedCollection {
        try validateDrafts(drafts); try validateSaved(saved, status: status, document: drafts.document)
        let draftIDs = Set(drafts.comments.map(\.id))
        let savedComments = saved?.review.comments ?? []
        if let composer = drafts.composer {
            guard !savedComments.contains(where: { $0.id == composer.id }) else { throw ChangesetError.invalidArgument }
        }
        let comments = drafts.comments + savedComments.filter { !draftIDs.contains($0.id) }
        guard comments.count <= DocumentReviewLimits.comments else { throw ChangesetError.invalidArgument }
        return .init(comments: comments, composer: drafts.composer, savedStatus: status,
                     summary: saved?.review.summary, bundlePath: saved?.bundlePath, savedAt: saved?.review.savedAt)
    }
    /// Produce one complete cumulative host review. An unresolved/offline lookup
    /// cannot safely replace history, so saving requires `loaded` or `none`.
    /// Earlier saved comments keep their first-save/recipient metadata. Every
    /// device draft is this save's comment, stamped with this save's time and
    /// recipient, even when an earlier write holds its ID: that write's send
    /// was never confirmed, so the agent gets it again. Each new save must be
    /// later than the loaded review so earlier comments are never taken for new.
    /// The note belongs to this save alone; nil or empty means none.
    public static func prepareSave(drafts: DocumentReviewDeviceDrafts, saved: DocumentReviewSavedReview? = nil,
                                   status: DocumentReviewSavedStatus, savedAt: String, recipient: String? = nil,
                                   summary: String? = nil) throws -> DocumentReviewDocument {
        guard status != .notLoaded else { throw ChangesetError.invalidArgument }
        if let saved {
            guard try date(savedAt) > date(saved.review.savedAt) else { throw ChangesetError.invalidArgument }
        }
        let collection = try merge(drafts, saved: saved, status: status)
        let draftIDs = Set(drafts.comments.map(\.id))
        let existing = Dictionary(uniqueKeysWithValues: (saved?.review.comments ?? []).map { ($0.id, $0) })
        let comments = collection.comments.map { comment -> ReviewComment in
            var c = comment
            if !draftIDs.contains(c.id), let old = existing[c.id] { c.firstSavedAt = old.firstSavedAt; c.recipient = old.recipient }
            else { c.firstSavedAt = savedAt; c.recipient = recipient }
            return c
        }
        let review = DocumentReviewDocument(document: drafts.document, savedAt: savedAt, recipient: recipient,
                                            summary: summary.flatMap { $0.isEmpty ? nil : $0 }, comments: comments)
        _ = try review.json(); return review
    }
    /// Whether a saved comment was added by this save rather than an earlier one.
    static func isNew(_ comment: ReviewComment, in document: DocumentReviewDocument) -> Bool {
        guard let first = comment.firstSavedAt else { return false }
        if let a = try? date(first), let b = try? date(document.savedAt) { return a == b }
        return first == document.savedAt
    }
    /// What the agent receives for one save: only the comments this save
    /// added, with this save's note. Earlier comments stay in the host's
    /// history and are never sent again.
    public static func outgoing(_ document: DocumentReviewDocument) -> DocumentReviewDocument {
        var sent = document
        sent.comments = document.comments.filter { isNew($0, in: document) }
        return sent
    }
    /// Readable preview of what the agent receives: this save's comments only,
    /// with time, recipient, quote and missing status.
    public static func readablePreview(_ document: DocumentReviewDocument) throws -> String {
        _ = try document.json()
        let document = outgoing(document)
        var lines = ["Document review", "Saved: " + document.savedAt,
                     "Recipient: " + (document.recipient ?? "copied"), "Revision: " + document.document.revision]
        if let summary = document.summary { lines.append("Note: " + summary) }
        for c in document.comments {
            let first = c.firstSavedAt!
            let isNew = try date(first) == date(document.savedAt)
            lines.append("[" + (isNew ? "new" : "earlier") + "] " + c.id + " — first saved " + first + " — " + (c.recipient ?? "copied"))
            if c.placement == "noLongerOnPage" { lines.append("No longer on the page") }
            if let quote = c.anchor.document?.quote { lines.append("Quote: " + quote.text) }
            lines.append(c.text)
        }
        let text = lines.joined(separator: "\n")
        guard text.utf8.count <= DocumentReviewLimits.jsonBytes else { throw ChangesetError.invalidArgument }
        return text
    }
    static func encode<T: Encodable>(_ value: T, maximum: Int) throws -> Data {
        // Conservative preflight prevents constructing huge encoded responses
        // when many individually bounded blocks/quotes repeat in comments.
        guard fits(value, maximum: maximum) else { throw ChangesetError.invalidArgument }
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try e.encode(value)
        guard bytes.count <= maximum else { throw ChangesetError.invalidArgument }; return bytes
    }
    private static func fits<T>(_ value: T, maximum: Int) -> Bool {
        var remaining = maximum
        func spend(_ n: Int) -> Bool { if n > remaining { return false }; remaining -= n; return true }
        func visit(_ v: Any, depth: Int = 0) -> Bool {
            guard depth <= 32 else { return false }
            if let b = v as? ReviewBytes { return spend(40 + 4 * ((b.bytes.count + 2) / 3)) && visit(b.preview, depth: depth + 1) }
            if let b = v as? Data { return spend(2 + 4 * ((b.count + 2) / 3)) }
            if let s = v as? String {
                var n = 2
                for b in s.utf8 { n += b < 32 ? 6 : ((b == 34 || b == 92) ? 2 : 1); if n > remaining { return false } }
                return spend(n)
            }
            let m = Mirror(reflecting: v)
            if m.displayStyle == .optional { return m.children.first.map { visit($0.value, depth: depth + 1) } ?? spend(4) }
            if m.children.isEmpty { return spend(32) }
            guard spend(2) else { return false }
            for c in m.children { guard spend(12 + (c.label?.utf8.count ?? 0)), visit(c.value, depth: depth + 1) else { return false } }
            return true
        }
        return visit(value)
    }
    /// Bounds apply to unknown fields too. Decode the same canonical object
    /// validated here so duplicate-key decoder differences cannot bypass limits.
    public static func canonical(_ data: Data, maximum: Int = 1_048_576) throws -> Data {
        guard data.count <= maximum, String(data: data, encoding: .utf8) != nil,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ChangesetError.invalidArgument }
        var nodes = 0
        func check(_ v: Any, key: String = "", depth: Int = 0) -> Bool {
            nodes += 1; guard nodes <= 20_000, depth <= 32 else { return false }
            if let o = v as? [String: Any] { return o.allSatisfy { $0.key.utf8.count <= 128 && check($0.value, key: $0.key, depth: depth + 1) } }
            if let a = v as? [Any] { return a.count <= 1024 && a.allSatisfy { check($0, key: key, depth: depth + 1) } }
            if let s = v as? String {
                if key == "script", depth == 1, json["operation"] as? String == "portableCommand" { return s.utf8.count <= 49_152 }
                let raw = ["bytes", "contents", "draftBytes", "documentBytes", "pageBytes", "stdout", "snapshotBytes"].contains(key)
                if raw { return s.utf8.count <= 4 * ((DocumentReviewLimits.draftBytes + 2) / 3) && Data(base64Encoded: s) != nil }
                return s.utf8.count <= (["text", "comment", "summary", "quote"].contains(key) ? DocumentReviewLimits.quoteBytes : 4096)
            }
            if let n = v as? NSNumber { return n.doubleValue.isFinite }
            return v is NSNull
        }
        guard check(json) else { throw ChangesetError.invalidArgument }
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    public static func decodeDocument(_ bytes: Data) throws -> DocumentReviewDocument {
        let d = try JSONDecoder().decode(DocumentReviewDocument.self, from: canonical(bytes, maximum: DocumentReviewLimits.jsonBytes))
        _ = try d.json(); return d
    }
    /// v1 is the first format. Unknown versions/kinds are refused, never
    /// overwritten or downgraded by an older app. No legacy format is guessed.
    public static func decodeDrafts(_ bytes: Data, host: String, document: ReviewDocumentIdentity) throws -> DocumentReviewDeviceDrafts {
        let s = try JSONDecoder().decode(DocumentReviewDeviceDrafts.self, from: canonical(bytes, maximum: DocumentReviewLimits.draftBytes))
        try validateDrafts(s)
        guard try storageKey(host: s.host, document: s.document) == storageKey(host: host, document: document) else { throw ChangesetError.invalidArgument }
        return s
    }
}
