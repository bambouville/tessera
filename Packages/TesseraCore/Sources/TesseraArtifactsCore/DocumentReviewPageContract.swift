import Foundation

public struct ReviewPageMessage: Codable, Equatable, Sendable {
    public var version: Int
    public var type: String
    public var requestID: String
    public var blocks: [ReviewRenderedBlock]?
    public var selection: ReviewTextSelection?
    public var quote: String?
    public var element: ReviewMarkedElement?
    public init(version: Int = 1, type: String, requestID: String, blocks: [ReviewRenderedBlock]? = nil,
                selection: ReviewTextSelection? = nil, quote: String? = nil, element: ReviewMarkedElement? = nil) {
        self.version = version; self.type = type; self.requestID = requestID; self.blocks = blocks
        self.selection = selection; self.quote = quote; self.element = element
    }
}
public struct ReviewPagePin: Codable, Equatable, Sendable {
    /// Ephemeral UI token, not a stored comment ID. Never comment text/times.
    public var token: Int
    public var quote: ReviewBytes?
    public var position: Int?
    public var locator: String?
}
public struct ReviewPagePins: Codable, Equatable, Sendable {
    public var version = 1
    public var type = "pins"
    public var pins: [ReviewPagePin]
}
public enum DocumentReviewPageContract {
    public static let version = 1
    public static let tags: Set<String> = ["img", "table", "pre", "button", "a", "input", "textarea", "select", "svg", "canvas"]
    public static func element(_ value: ReviewMarkedElement) throws -> ReviewMarkedElement {
        var e = value; e.tag = e.tag.lowercased()
        guard tags.contains(e.tag), !e.locator.isEmpty, e.locator.utf8.count <= 2048,
              !e.locator.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              (e.alt?.utf8.count ?? 0) <= 2048,
              (e.src?.utf8.count ?? 0) <= 4096, (e.excerpt?.utf8.count ?? 0) <= 2048 else { throw ChangesetError.invalidArgument }
        if let source = e.source { try DocumentReviewAnchoring.validateRange(source) }
        guard (e.headingPath?.count ?? 0) <= 16, e.headingPath?.allSatisfy({ $0.utf8.count <= 1024 }) ?? true else { throw ChangesetError.invalidArgument }
        if let b = e.box {
            guard b.unit == "css_px", [b.x, b.y, b.width, b.height].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }), b.width > 0, b.height > 0 else { throw ChangesetError.invalidArgument }
        }
        if let excerpt = e.excerpt { e.excerpt = String(decoding: DocumentReviewAnchoring.normalize(Data(excerpt.utf8)), as: UTF8.self) }
        if let alt = e.alt { e.alt = String(decoding: DocumentReviewAnchoring.normalize(Data(alt.utf8)), as: UTF8.self) }
        return e
    }
    /// Strict schema for untrusted page JSON (not the more extensible ABI).
    /// Native-supplied requestID is checked in addition to navigation/frame and
    /// user-action checks performed by the app. It is not an authorization token.
    public static func decode(_ bytes: Data, expectedRequestID: String) throws -> ReviewPageMessage {
        let canonical = try DocumentReviewCodec.canonical(bytes, maximum: 393_216)
        let root = try JSONSerialization.jsonObject(with: canonical) as! [String: Any]
        func keys(_ o: [String: Any], _ allowed: Set<String>) -> Bool { Set(o.keys).isSubset(of: allowed) }
        guard keys(root, ["version", "type", "requestID", "blocks", "selection", "quote", "element"]) else { throw ChangesetError.invalidArgument }
        if let blocks = root["blocks"] as? [[String: Any]] {
            guard blocks.allSatisfy({ keys($0, ["id", "text", "headingPath"]) && ($0["headingPath"] == nil || ($0["headingPath"] as? [Any])?.isEmpty == true) && ($0["text"] as? [String: Any]).map { keys($0, ["bytes", "preview"]) } == true }) else { throw ChangesetError.invalidArgument }
        }
        if let s = root["selection"] as? [String: Any] {
            guard keys(s, ["start", "end"]), ["start", "end"].allSatisfy({ (s[$0] as? [String: Any]).map { keys($0, ["blockID", "offset"]) } == true }) else { throw ChangesetError.invalidArgument }
        }
        if let e = root["element"] as? [String: Any] {
            guard keys(e, ["locator", "tag", "alt", "src", "excerpt", "box"]),
                  (e["box"] as? [String: Any]).map({ keys($0, ["x", "y", "width", "height", "unit"]) }) == true else { throw ChangesetError.invalidArgument }
        }
        var m = try JSONDecoder().decode(ReviewPageMessage.self, from: canonical)
        guard m.requestID == expectedRequestID else { throw ChangesetError.invalidArgument }
        if m.type == "noTarget" {
            // Empty element hits finish the native request without creating an anchor.
            guard Set(root.keys) == ["version", "type", "requestID"] else { throw ChangesetError.invalidArgument }
            try validateHeader(m)
        } else {
            let doc = try DocumentReviewCodec.identity(address: "http://page.invalid/", kind: .html, contents: Data())
            _ = try anchor(m, document: doc)
            m.element = try m.element.map { try element($0) }
        }
        m.quote = m.quote.map { String(decoding: DocumentReviewAnchoring.normalize(Data($0.utf8)), as: UTF8.self) }
        return m
    }
    private static func validateHeader(_ m: ReviewPageMessage) throws {
        guard m.version == version, !m.requestID.isEmpty, m.requestID.utf8.count <= 128 else { throw ChangesetError.invalidArgument }
    }
    public static func anchor(_ message: ReviewPageMessage, document: ReviewDocumentIdentity, contents: Data? = nil) throws -> ReviewAnchor {
        try validateHeader(message)
        guard document.kind == .html else { throw ChangesetError.invalidArgument }
        if message.type == "element" {
            guard let e = message.element, e.box != nil, e.source == nil, e.headingPath == nil,
                  message.blocks == nil, message.selection == nil, message.quote == nil else { throw ChangesetError.invalidArgument }
            return try DocumentReviewAnchoring.element(document: document, element: e)
        }
        // The typed ABI includes previews. Validate fields directly so those
        // previews do not count against the compact WebView message budget.
        guard message.type == "selection", message.element == nil,
              let blocks = message.blocks, let selection = message.selection, let quote = message.quote,
              quote.utf8.count <= DocumentReviewLimits.quoteBytes,
              blocks.allSatisfy({ $0.source == nil && $0.headingPath.isEmpty }) else { throw ChangesetError.invalidArgument }
        let anchor = try DocumentReviewAnchoring.selection(document: document, blocks: blocks, selection: selection, contents: contents)
        guard anchor.document?.quote.bytes == DocumentReviewAnchoring.normalize(Data(quote.utf8)) else { throw ChangesetError.invalidArgument }
        return anchor
    }
    public static func pins(_ comments: [ReviewComment]) throws -> ReviewPagePins {
        guard comments.count <= DocumentReviewLimits.comments else { throw ChangesetError.invalidArgument }
        var pins: [ReviewPagePin] = []
        for (i, c) in comments.enumerated() where c.placement != "noLongerOnPage" {
            try DocumentReviewCodec.validateAnchor(c.anchor)
            guard c.anchor.resourceKind == "html" else { throw ChangesetError.invalidArgument }
            // Only page-owned selection text/locator crosses back. Host paths,
            // saved IDs, comments and send metadata never enter JS.
            let d = c.anchor.document!
            pins.append(.init(token: i + 1, quote: d.kind == "selection" ? d.quote : nil,
                              position: d.kind == "selection" ? d.position : nil, locator: d.element?.locator))
        }
        return .init(pins: pins)
    }
}
