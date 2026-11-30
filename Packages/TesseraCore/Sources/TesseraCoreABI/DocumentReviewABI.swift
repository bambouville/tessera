import Foundation
import TesseraArtifactsCore

private struct DocumentReviewABIRequest: Decodable {
    var version: Int
    var operation: String
    var script: String?
    var identity: ReviewDocumentIdentity?
    var path: ReviewBytes?
    var address: String?
    var documentKind: ReviewDocumentKind?
    var contents: Data?
    var blocks: [ReviewRenderedBlock]?
    var selection: ReviewTextSelection?
    var range: ReviewSourceRange?
    var element: ReviewMarkedElement?
    var elements: [ReviewMarkedElement]?
    var anchor: ReviewAnchor?
    var comments: [ReviewComment]?
    var document: DocumentReviewDocument?
    var documentBytes: Data?
    var drafts: DocumentReviewDeviceDrafts?
    var draftBytes: Data?
    var saved: DocumentReviewSavedReview?
    var savedStatus: DocumentReviewSavedStatus?
    var savedAt: String?
    var recipient: String?
    var summary: String?
    var host: String?
    var nonce: String?
    var pointerPath: String?
    var stdout: Data?
    var exitCode: Int?
    var filename: String?
    var pageBytes: Data?
    var requestID: String?
    var pageMessage: ReviewPageMessage?
}
private struct DocumentReviewABIResponse: Encodable {
    var version = 1
    var command: String?
    var identity: ReviewDocumentIdentity?
    var revision: String?
    var storageKey: String?
    var anchor: ReviewAnchor?
    var result: ReviewAnchorResult?
    var blockIDs: [String]?
    var comments: [ReviewComment]?
    var document: DocumentReviewDocument?
    var documentBytes: Data?
    var drafts: DocumentReviewDeviceDrafts?
    var draftBytes: Data?
    var collection: DocumentReviewDisplayedCollection?
    var preview: String?
    var documentKey: String?
    var read: DocumentReviewReadPlan?
    var loadResult: DocumentReviewLoadResult?
    var contents: Data?
    var write: ReviewWritePlan?
    var message: String?
    var path: String?
    var pageMessage: ReviewPageMessage?
    var pins: ReviewPagePins?
}

/// Stateless v1 JSON, exact size probe/copy out; no storage, network or UI.
/// Every malformed/version/limit/operation failure returns -1 on either phase.
@_cdecl("tessera_document_review_v1")
public func tesseraDocumentReviewV1(requestBytes: UnsafePointer<UInt8>?, requestCount: Int,
                                  outputBytes: UnsafeMutablePointer<UInt8>?, outputCapacity: Int) -> Int32 {
    guard let raw = SharedABI.requiredData(requestBytes, requestCount),
          let data = try? DocumentReviewCodec.canonical(raw),
          let r = try? JSONDecoder().decode(DocumentReviewABIRequest.self, from: data), r.version == 1 else { return -1 }
    var out = DocumentReviewABIResponse()
    do {
        switch r.operation {
        case "portableCommand":
            guard let script = r.script else { return -1 }; out.command = try DocumentReviewDelivery.portableCommand(script)
        case "identity":
            guard let kind = r.documentKind, let contents = r.contents else { return -1 }
            out.identity = try DocumentReviewCodec.identity(path: r.path, address: r.address, kind: kind, contents: contents)
        case "revision":
            guard let contents = r.contents else { return -1 }; out.revision = try DocumentReviewCodec.revision(contents)
        case "storageKey":
            guard let host = r.host, let d = r.identity else { return -1 }; out.storageKey = try DocumentReviewCodec.storageKey(host: host, document: d)
        case "documentKey":
            guard let d = r.identity else { return -1 }; out.documentKey = try DocumentReviewCodec.documentKey(d)
        case "selection":
            guard let d = r.identity, let b = r.blocks, let s = r.selection else { return -1 }
            out.anchor = try DocumentReviewAnchoring.selection(document: d, blocks: b, selection: s, contents: r.contents)
        case "lines":
            guard let d = r.identity, let contents = r.contents, let range = r.range else { return -1 }
            out.anchor = try DocumentReviewAnchoring.lines(document: d, contents: contents, range: range)
        case "element":
            guard let d = r.identity, let e = r.element else { return -1 }; out.anchor = try DocumentReviewAnchoring.element(document: d, element: e)
        case "reanchor":
            guard let a = r.anchor, let d = r.identity else { return -1 }
            out.result = try DocumentReviewAnchoring.reanchor(a, document: d, contents: r.contents, blocks: r.blocks ?? [], elements: r.elements ?? [])
        case "renderedBlockIDs":
            guard let a = r.anchor, let b = r.blocks else { return -1 }
            out.blockIDs = try DocumentReviewAnchoring.renderedBlockIDs(a, blocks: b)
        case "reanchorComments":
            guard let c = r.comments, let d = r.identity else { return -1 }
            out.comments = try DocumentReviewAnchoring.reanchorComments(c, document: d, contents: r.contents, blocks: r.blocks ?? [], elements: r.elements ?? [])
        case "document":
            guard let d = r.document, ChangesetABIBounds.outputFits(d, maximum: DocumentReviewLimits.jsonBytes) else { return -1 }
            out.documentBytes = try d.json()
        case "decodeDocument":
            guard let bytes = r.documentBytes else { return -1 }; out.document = try DocumentReviewCodec.decodeDocument(bytes)
        case "encodeDrafts":
            guard let s = r.drafts, ChangesetABIBounds.outputFits(s, maximum: DocumentReviewLimits.draftBytes) else { return -1 }; out.draftBytes = try s.json()
        case "decodeDrafts":
            guard let bytes = r.draftBytes, let h = r.host, let d = r.identity else { return -1 }
            out.drafts = try DocumentReviewCodec.decodeDrafts(bytes, host: h, document: d)
        case "merge":
            guard let drafts = r.drafts, let status = r.savedStatus else { return -1 }
            out.collection = try DocumentReviewCodec.merge(drafts, saved: r.saved, status: status)
        case "prepareSave":
            guard let drafts = r.drafts, let status = r.savedStatus, let time = r.savedAt else { return -1 }
            out.document = try DocumentReviewCodec.prepareSave(drafts: drafts, saved: r.saved, status: status, savedAt: time, recipient: r.recipient, summary: r.summary)
        case "preview":
            guard let d = r.document else { return -1 }; out.preview = try DocumentReviewCodec.readablePreview(d)
        case "write":
            guard let d = r.document, let contents = r.contents, let n = r.nonce,
                  ChangesetABIBounds.outputFits(d, maximum: DocumentReviewLimits.jsonBytes) else { return -1 }
            out.write = try DocumentReviewDelivery.write(d, contents: contents, nonce: n, saved: r.saved)
        case "load":
            guard let d = r.identity else { return -1 }; out.read = try DocumentReviewDelivery.load(document: d)
        case "decodeLoad":
            guard let stdout = r.stdout, let code = r.exitCode, let d = r.identity else { return -1 }
            out.loadResult = try DocumentReviewDelivery.decodeLoad(stdout: stdout, exitCode: code, document: d)
        case "snapshot":
            guard let saved = r.saved else { return -1 }; out.read = try DocumentReviewDelivery.snapshot(saved)
        case "decodeSnapshot":
            guard let stdout = r.stdout, let code = r.exitCode, let saved = r.saved else { return -1 }
            out.contents = try DocumentReviewDelivery.decodeSnapshot(stdout: stdout, exitCode: code, saved: saved)
        case "receipt":
            guard let stdout = r.stdout, let code = r.exitCode, let filename = r.filename else { return -1 }
            out.path = try DocumentReviewDelivery.receipt(stdout: stdout, exitCode: code, filename: filename)
        case "pointer":
            guard let p = r.pointerPath else { return -1 }; out.message = try DocumentReviewDelivery.pointer(path: p)
        case "pageMessage":
            guard let bytes = r.pageBytes, let id = r.requestID else { return -1 }; out.pageMessage = try DocumentReviewPageContract.decode(bytes, expectedRequestID: id)
        case "pageAnchor":
            guard let message = r.pageMessage, let d = r.identity else { return -1 }; out.anchor = try DocumentReviewPageContract.anchor(message, document: d, contents: r.contents)
        case "pins":
            guard let comments = r.comments else { return -1 }; out.pins = try DocumentReviewPageContract.pins(comments)
        default: return -1
        }
    } catch { return -1 }
    guard ChangesetABIBounds.outputFits(out), let bytes = try? SharedABI.encoder.encode(out), bytes.count <= 1_048_576 else { return -1 }
    return SharedABI.copyOut([UInt8](bytes), outputBytes, outputCapacity)
}
