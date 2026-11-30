#if DEBUG
import SwiftUI
import TesseraArtifactsCore

@MainActor
struct DocumentReviewHarnessView: View {
    static var isEnabled: Bool { ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_HARNESS"] == "1" }
    @State private var artifactOpener = StableOpenArtifactAction()
    @State private var store: ArtifactsBrowserPreviewStore
    init() {
        let env = ProcessInfo.processInfo.environment
        let scene = env["TESSERA_DOCUMENT_REVIEW_STATE"] ?? "drafts"
        let kind = env["TESSERA_DOCUMENT_REVIEW_KIND"] ?? "markdown"
        let store = ArtifactsBrowserPreviewStore(scene: "empty")
        do {
            let fixture = try DocumentReviewHarness.make(scene: scene == "tabs" ? "reading" : scene, kind: kind)
            store.seedDocument(fixture.model, content: fixture.content, title: fixture.title)
            if scene == "tabs" {
                let second = try DocumentReviewHarness.make(scene: "reading", kind: "text")
                store.seedDocument(second.model, content: second.content, title: "second document", tabID: "second-review-fixture")
                store.select("document-review-fixture")
            }
        } catch { NSLog("Document review fixture: %@", error.localizedDescription) }
        _store = State(initialValue: store)
    }
    var body: some View {
        ArtifactsBrowserView(store: store)
            .accessibilityElement(children: .contain)
            .environment(\.openArtifact, artifactOpener.update { [store] in store.open($0) })
    }
}

@MainActor
enum DocumentReviewHarness {
    static let states = ["empty", "drafts", "sent", "missing", "mark", "composer", "send", "send-failure", "agent-off", "no-agent", "restored", "offline", "loaded", "load-failure", "stale", "pending-delivery", "retry-refused", "limit", "comparison", "reading", "reading-problem", "unreadable", "changed"]
    struct Fixture { var model: DocumentReviewModel; var content: ArtifactContent; var title: String }
    static func make(scene: String, kind: String) throws -> Fixture {
        let host = "D0C5A11E-0000-4000-8000-00000000D0C5"
        if ["large-log", "long-markdown", "large-html", "many-blocks-html"].contains(kind) { return try overLimit(kind: kind, scene: scene, host: host) }
        let pictures = kind == "pictures"
        let html = kind == "html" || kind == "forwarded" || pictures
        let markdown = kind == "markdown" || kind == "source"
        let bytes = Data((pictures ? picturesPage : html ? page : markdown ? plan : checklist).utf8)
        let path = pictures ? "/fixture/pictures.html" : html ? "/fixture/dashboard.html" : markdown ? "/fixture/rate-limits.md" : kind == "code" ? "/fixture/rollout.swift" : "/fixture/rollout.txt"
        let identity = try DocumentReviewCodec.identity(path: kind == "forwarded" ? nil : ReviewBytes(path),
            address: kind == "forwarded" ? "http://localhost:5173/settings" : nil, kind: html ? .html : markdown ? .markdown : .text, contents: bytes)
        let transport = DocumentReviewHarnessTransport(scene: scene, contents: bytes)
        let model = try DocumentReviewModel(hostID: host, identity: identity, execute: { command, stdin, maximum in
            try await transport.execute(command, stdin: stdin, maximum: maximum)
        })
        model.harnessAgentCenter = scene != "agent-off"
        model.harnessAgents = scene == "no-agent" || scene == "agent-off" ? [] : [.init(id: "fixture-agent", title: "lead", detail: "claude · working", cwd: ReviewBytes("/fixture"), enqueue: { _ in })]
        model.harnessSend = { _, _ in }; model.harnessScene = scene
        model.selectedAgent = model.harnessAgents?.first?.id
        model.sourceMode = kind == "source"
        let projection = try DocumentReviewTextProjection.make(contents: bytes, markdown: markdown)
        let snapshot = DocumentReviewSnapshot(identity: identity, contents: bytes, blocks: projection.spans.map(\.block), elements: projection.marks.map(\.element))
        var state = DocumentReviewDeviceDrafts(host: host, document: identity)
        if !["empty"].contains(scene) {
            let anchor: ReviewAnchor
            // TESSERA_DOCUMENT_REVIEW_LONG_QUOTE=1 anchors on the whole Approach list,
            // a quote taller than the composer's quote viewport at large text.
            if markdown, ProcessInfo.processInfo.environment["TESSERA_DOCUMENT_REVIEW_LONG_QUOTE"] == "1",
               let first = projection.spans.first(where: { $0.block.text.text.contains("rateLimit") }),
               let last = projection.spans.first(where: { $0.block.text.text.contains("Keep counts in memory") }) {
                anchor = try DocumentReviewAnchoring.selection(document: identity, blocks: snapshot.blocks,
                    selection: .init(start: .init(blockID: first.block.id, offset: 0),
                                     end: .init(blockID: last.block.id, offset: last.block.text.text.utf8.count)), contents: bytes)
            } else if markdown, let span = projection.spans.first(where: { $0.block.text.text.contains("per account") }),
               let range = span.block.text.text.range(of: "per account") {
                let text = span.block.text.text
                anchor = try DocumentReviewAnchoring.selection(document: identity, blocks: snapshot.blocks,
                    selection: .init(start: .init(blockID: span.block.id, offset: text[..<range.lowerBound].utf8.count),
                                     end: .init(blockID: span.block.id, offset: text[..<range.upperBound].utf8.count)), contents: bytes)
            } else if html {
                let block = ReviewRenderedBlock(id: "fixture", text: ReviewBytes("Count attempts per account."))
                anchor = try DocumentReviewAnchoring.selection(document: identity, blocks: [block], selection: .init(start: .init(blockID: "fixture", offset: 15), end: .init(blockID: "fixture", offset: 26)), contents: bytes)
            } else { anchor = try DocumentReviewAnchoring.lines(document: identity, contents: bytes, range: .init(startLine: 5, endLine: 6)) }
            var comment = ReviewComment(id: "comment-account", anchor: anchor, text: "The code counts by address today. Which do you mean?")
            comment.placement = "onPage"
            state.comments = [comment]
            if scene == "composer" { state.composer = .init(id: "unfinished", anchor: anchor, text: "Decide this before rollout.") }
            if ["missing", "restored"].contains(scene) {
                var missing = comment; missing.id = "comment-earlier"; missing.placement = "noLongerOnPage"; missing.text = "The code counted by address when I reviewed it."
                let earlier = Data("the earlier wording\n".utf8)
                let oldIdentity = try DocumentReviewCodec.identity(path: identity.path, address: identity.address, kind: identity.kind, contents: earlier)
                if html {
                    let block = ReviewRenderedBlock(id: "old", text: ReviewBytes("the earlier wording"))
                    missing.anchor = try DocumentReviewAnchoring.selection(document: oldIdentity, blocks: [block],
                        selection: .init(start: .init(blockID: "old", offset: 0), end: .init(blockID: "old", offset: 19)), contents: earlier)
                } else {
                    missing.anchor = try DocumentReviewAnchoring.lines(document: oldIdentity, contents: earlier, range: .init(startLine: 1, endLine: 1))
                }
                state.comments.append(missing)
            }
        }
        if scene == "limit", let comment = state.comments.first {
            state.comments = (1...3).map { n in var c = comment; c.id = "large-\(n)"; c.text = String(repeating: "x", count: 16_384); return c }
            state.composer = .init(id: "rejected", anchor: comment.anchor, text: String(repeating: "y", count: 16_384))
        }
        var saved: DocumentReviewSavedReview?
        if ["sent", "restored", "loaded", "load-failure", "stale", "comparison", "changed"].contains(scene), let draft = state.comments.first {
            var sent = draft; sent.id = "host-sent"; sent.firstSavedAt = "2026-11-15T10:12:00.000Z"; sent.recipient = "lead"
            var copied = draft; copied.id = "host-copied"; copied.firstSavedAt = "2026-11-15T10:12:00.000Z"; copied.text = "Keep the copied note too."
            var hostIdentity = identity
            if scene == "comparison" || scene == "changed" {
                hostIdentity = try DocumentReviewCodec.identity(path: identity.path, address: identity.address, kind: identity.kind, contents: Data((String(decoding: bytes, as: UTF8.self) + "\nEarlier revision.\n").utf8))
            }
            var hostComments = [sent, copied]
            if scene == "restored", var missing = state.comments.last { missing.id = "host-missing"; missing.firstSavedAt = sent.firstSavedAt; hostComments.append(missing) }
            let review = DocumentReviewDocument(document: hostIdentity, savedAt: "2026-11-15T10:12:00.000Z", recipient: "lead", summary: "Confirm the account rule.", comments: hostComments)
            _ = try DocumentReviewDelivery.write(review, contents: (scene == "comparison" || scene == "changed") ? Data((String(decoding: bytes, as: UTF8.self) + "\nEarlier revision.\n").utf8) : bytes, nonce: "fixture")
            saved = .init(review: review, bundlePath: "/tmp/tessera-review/" + (try DocumentReviewDelivery.bundleName(review, nonce: "fixture")))
            if ["sent", "restored"].contains(scene) { state.comments = [] }
        }
        var pending: DocumentReviewPendingDelivery?
        if ["pending-delivery", "retry-refused"].contains(scene) {
            pending = .init(deliveryID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, recipient: "lead", recipientID: "fixture-agent",
                pointer: "Review comments: \"/tmp/tessera-review/recovery.json\" (tessera.document-review v1).", savedAt: "2026-11-15T10:12:00.000Z", commentIDs: state.comments.map(\.id))
        }
        let status: DocumentReviewSavedStatus = scene == "offline" ? .notLoaded : saved == nil ? .none : .loaded
        model.seed(snapshot, state: state, saved: saved, status: status, pending: pending)
        // Configure the actor before the view schedules any reads; exact core
        // framed bytes are generated from the same validated saved document.
        let hostSaved = saved
        model.harnessSetup = { await transport.configure(saved: hostSaved) }
        if scene == "reading-problem" || scene == "unreadable" { model.failure = DocumentReviewError.unavailable.localizedDescription }
        if scene == "limit" { model.failure = DocumentReviewError.saveLimit.localizedDescription }
        if scene == "retry-refused" {
            model.harnessSend = { _, _ in throw DocumentReviewError.notWritten }
            model.failure = DocumentReviewError.retryNotWritten.localizedDescription
        }
        if scene == "stale" { model.failure = DocumentReviewModel.staleSaveFailure }
        if scene == "load-failure" { model.harnessLoadFailure() }

        model.commentMode = scene != "reading" && scene != "reading-problem"
        model.marking = scene == "mark"
        model.outlinedElement = projection.marks.first?.element.locator
        let content: ArtifactContent
        if html {
            let handler = try ArtifactSchemeHandler(tabID: "document-review-fixture", pagePath: path,
                                                    reader: Reader(bytes: bytes, resources: pictures ? pictureFiles() : [:]))
            content = .servedPage(url: handler.pageURL, registration: .init(scheme: ArtifactSchemeHandler.scheme, handler: handler))
        } else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-document-review-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent((path as NSString).lastPathComponent)
            try bytes.write(to: url, options: .atomic)
            if markdown {
                let imageURL = directory.appendingPathComponent("image-flow.png")
                let image = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 80)).image { context in
                    UIColor.darkGray.setFill(); context.cgContext.fill(CGRect(x: 0, y: 0, width: 420, height: 80))
                    ("/login  →  rate limit  →  session" as NSString).draw(at: CGPoint(x: 24, y: 30), withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: UIColor.white])
                }
                try image.pngData()?.write(to: imageURL)
                try JSONEncoder().encode(["flow.png": "image-flow.png"]).write(to: MarkdownImageStaging.manifestURL(for: url))
            }
            content = .document(localURL: url, title: url.lastPathComponent, reloadToken: 0, prepareImages: nil)
        }
        return .init(model: model, content: content, title: (path as NSString).lastPathComponent)
    }
    /// A 300 KiB log, a 1,100-block Markdown file, a 300 KiB page and a small
    /// page with 1,100 linked paragraphs (the page script's block and element
    /// limits): past the review limits, each must read normally with the
    /// quiet comment line.
    private static func overLimit(kind: String, scene: String, host: String) throws -> Fixture {
        let log = kind == "large-log", blocks = kind == "many-blocks-html", html = kind == "large-html" || blocks
        let bytes: Data
        if blocks {
            let rows = (1...1_100).map { "<p><a href=\"#row-\($0)\">row \($0)</a> passed</p>" }.joined()
            bytes = Data(("<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Link index</title></head><body><h1>Link index</h1>" + rows + "</body></html>").utf8)
        } else if html {
            let rows = (1...6_000).map { "<tr><td>job \($0)</td><td>finished in \($0 % 97) s</td></tr>" }.joined()
            bytes = Data(("<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Build report</title></head><body><h1>Build report</h1><table>" + rows + "</table></body></html>").utf8)
        } else if log {
            var lines: [String] = []; var size = 0; var n = 0
            while size < 300 * 1024 {
                n += 1
                let line = "2026-11-22T10:\(String(format: "%02d:%02d", (n / 60) % 60, n % 60))Z build step \(String(format: "%05d", n)) finished"
                lines.append(line); size += line.utf8.count + 1
            }
            bytes = Data((lines.joined(separator: "\n") + "\n").utf8)
        } else {
            bytes = Data(("# Long notes\n\n" + (1...1_100).map { "Paragraph \($0) of the long notes." }.joined(separator: "\n\n") + "\n").utf8)
        }
        let path = html ? "/fixture/build-report.html" : log ? "/fixture/build.log" : "/fixture/long-notes.md"
        // The app keys a document before it reads it; the revision is a placeholder.
        let identity = ReviewDocumentIdentity(path: ReviewBytes(path), kind: html ? .html : log ? .text : .markdown, revision: "sha256:" + String(repeating: "0", count: 64))
        let model = try DocumentReviewModel(hostID: host, identity: identity, execute: { _, _, _ in throw FileBridgeError.notConnected })
        model.harnessAgentCenter = true
        model.harnessAgents = [.init(id: "fixture-agent", title: "lead", detail: "claude · working", cwd: ReviewBytes("/fixture"), enqueue: { _ in })]
        model.harnessSend = { _, _ in }; model.harnessScene = scene
        model.selectedAgent = "fixture-agent"
        model.commentMode = scene != "reading"
        if html {
            let handler = try ArtifactSchemeHandler(tabID: "document-review-fixture", pagePath: path, reader: Reader(bytes: bytes))
            return .init(model: model, content: .servedPage(url: handler.pageURL, registration: .init(scheme: ArtifactSchemeHandler.scheme, handler: handler)),
                         title: (path as NSString).lastPathComponent)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-document-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent((path as NSString).lastPathComponent)
        try bytes.write(to: url, options: .atomic)
        return .init(model: model, content: .document(localURL: url, title: url.lastPathComponent, reloadToken: 0, prepareImages: nil),
                     title: url.lastPathComponent)
    }
    private struct Reader: ArtifactRemoteReader {
        let bytes: Data
        /// Files beside the page by name; any other path reads the page.
        var resources: [String: Data] = [:]
        func read(absolutePath: String, allowedRoot: String?, maxBytes: Int) async throws -> Data {
            let data = resources[(absolutePath as NSString).lastPathComponent] ?? bytes
            guard data.count <= maxBytes else { throw DocumentReviewError.limit }; return data
        }
    }
    /// A page whose pictures load from `images/` beside it, as a device
    /// review's sample does: a JPEG and an SVG file, with its figure CSS.
    static let picturesPage = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><title>Pictures</title>
    <style>body{font:15px system-ui;line-height:1.6;padding:16px 24px;color:CanvasText;background:Canvas}figure{margin:12px 0}figure img{display:block;max-width:100%;height:auto;border:1px solid GrayText;border-radius:8px}figcaption{font-size:13px}</style></head><body>
    <h1>Pictures</h1><p>Count attempts per account.</p>
    <figure><img src="images/ridge.jpg" width="360" height="200" alt="A dark ridge under a green sky"><figcaption>Ridge (JPEG).</figcaption></figure>
    <figure><img src="images/orbit.svg" width="320" height="180" alt="Three moons around a ringed planet"><figcaption>Orbit (SVG file).</figcaption></figure>
    </body></html>
    """
    private static func pictureFiles() -> [String: Data] {
        let ridge = UIGraphicsImageRenderer(size: CGSize(width: 720, height: 400)).image { context in
            UIColor(red: 0.1, green: 0.35, blue: 0.25, alpha: 1).setFill(); context.cgContext.fill(CGRect(x: 0, y: 0, width: 720, height: 400))
            UIColor.black.setFill(); context.cgContext.fill(CGRect(x: 0, y: 260, width: 720, height: 140))
        }
        let orbit = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 180"><rect width="320" height="180" fill="#1c1c3a"/><circle cx="160" cy="90" r="34" fill="#c9a"/><ellipse cx="160" cy="90" rx="62" ry="12" fill="none" stroke="#eee"/><circle cx="60" cy="50" r="8" fill="#ddd"/><circle cx="260" cy="130" r="6" fill="#ddd"/><circle cx="250" cy="40" r="5" fill="#ddd"/></svg>"##
        return ["ridge.jpg": ridge.jpegData(compressionQuality: 0.8) ?? Data(), "orbit.svg": Data(orbit.utf8)]
    }
    static let plan = """
    # Rate limits for sign-in — plan

    ## Goal

    Keep sign-in available when a client sends too many requests.

    ![Sign-in flow](flow.png)

    ## Approach

    1. Add a **rateLimit** middleware with a pluggable store.
    2. Count attempts per account, falling back to the address.
    3. Keep counts in memory for now.

    | route | limit |
    | --- | --- |
    | /login | 5/min |

    ```yaml
    limit: 5
    window: 60s
    ```

    ## Rollout

    Ship to 100 % of logins behind the flag.

    Read the [rollout checklist](rollout.txt).
    """
    static let checklist = "Rollout checklist\n\n[x] middleware merged\n[x] login route uses it\n[ ] flag on for everyone\n[ ] old throttle deleted\n[ ] dashboard shows 429 rate\n\nOwner: lead\n"
    static let page = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><title>Sign-in health</title>
    <style>body{font:15px system-ui;line-height:1.7;padding:24px;color:CanvasText;background:Canvas}table{width:100%;border-collapse:collapse}td,th{padding:8px;border:1px solid GrayText}svg{width:100%;height:100px}button,input,a{min-height:44px}</style></head><body>
    <h1>Sign-in health</h1><p>Count attempts per account.</p><svg id="chart" viewBox="0 0 300 100" aria-label="Sign-in refusals, six hourly bars"><g fill="gray"><rect x="18" y="72" width="28" height="20"/><rect x="62" y="65" width="28" height="27"/><rect x="106" y="8" width="28" height="84"/></g></svg>
    <table><tr><th>route</th><th>limit</th></tr><tr><td>/login</td><td>5/min</td></tr></table><pre>limit: 5\nwindow: 60s</pre>
    <button onclick="this.textContent='activated'">Export CSV</button> <a href="next.html">Details</a><p><input placeholder="Email address" aria-label="Email address"></p><canvas width="200" height="50" aria-label="whole chart"></canvas>
    </body></html>
    """
}
actor DocumentReviewHarnessTransport {
    private let scene: String
    private var contents: Data
    private var saved: DocumentReviewSavedReview?
    private(set) var reads = 0
    private(set) var snapshots = 0
    private(set) var writes = 0
    init(scene: String, contents: Data) { self.scene = scene; self.contents = contents }
    func configure(saved: DocumentReviewSavedReview?) {
        self.saved = saved
        if scene == "comparison" || scene == "changed" { contents.append(Data("\nEarlier revision.\n".utf8)) }
    }
    func execute(_ command: String, stdin: Data, maximum: Int) throws -> ChangesetExecOutput {
        if maximum == DocumentReviewDelivery.loadOutputBytes {
            reads += 1
            if scene == "load-failure" { throw DocumentReviewError.unavailable }
            guard let saved else { return .init(stdout: Data("TDR1\0none\0".utf8)) }
            var frame = Data(("TDR1\0found\0" + saved.bundlePath + "\0").utf8); frame.append(try saved.review.json())
            return .init(stdout: frame)
        }
        if maximum == DocumentReviewDelivery.snapshotOutputBytes {
            snapshots += 1; var frame = Data("TDS1\0".utf8); frame.append(contents); return .init(stdout: frame)
        }
        writes += 1
        if scene == "send-failure" { throw DocumentReviewError.unavailable }
        if scene == "stale" { return .init(exitCode: 3) }
        // Records: reviewed source, the agent's file, then the history JSON.
        let records = String(decoding: stdin, as: UTF8.self).split(separator: "\n")
        guard records.count == 3, let bytes = Data(base64Encoded: String(records[2])),
              let match = command.range(of: #"document-[0-9a-f]{64}-[0-9]{8}T[0-9]{9}Z-[A-Za-z0-9_-]+\.json"#, options: .regularExpression) else { throw DocumentReviewError.unavailable }
        let review = try DocumentReviewCodec.decodeDocument(bytes)
        let name = String(command[match]), path = "/tmp/tessera-review/" + String(name.dropLast(5))
        saved = .init(review: review, bundlePath: path)
        contents = Data(base64Encoded: String(records[0])) ?? Data()
        return .init(stdout: Data((path + "/" + DocumentReviewDelivery.outgoingName + "\0").utf8))
    }
}
#endif
