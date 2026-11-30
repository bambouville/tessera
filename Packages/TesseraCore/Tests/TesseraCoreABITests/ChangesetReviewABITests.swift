import Foundation
import XCTest
import TesseraAgentCore
import TesseraArtifactsCore
import TesseraCoreABI

final class ChangesetReviewABITests: XCTestCase {
    func testReviewPointersRoundTripThroughAgentCenterParser() throws {
        let paths = ["/tmp/review.json", "/tmp/review with space.json", "/tmp/\"quote\".json",
                     "/tmp/back\\slash.json", "/tmp/審閱-é-📝.json"]
        let kinds: [(String, AgentReviewPointer.Kind)] = [
            ("tessera.changeset-review", .changeset),
            ("tessera.document-review", .document),
        ]
        for (kind, expected) in kinds {
            for path in paths {
                let pointer = try ReviewDelivery.pointer(path: path, kind: kind)
                XCTAssertEqual(AgentReviewPointer.kind(of: pointer), expected, pointer)
            }
        }
    }

    private func raw(_ request: [String: Any], capacity: Int? = nil) throws -> (Int32, Data) {
        let data = try JSONSerialization.data(withJSONObject: request)
        return data.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: UInt8.self).baseAddress
            let size = tesseraChangesetReviewV1(requestBytes: input, requestCount: data.count, outputBytes: nil, outputCapacity: 0)
            guard size > 0 else { return (size, Data()) }
            var output = [UInt8](repeating: 0, count: capacity ?? Int(size))
            let written = tesseraChangesetReviewV1(requestBytes: input, requestCount: data.count, outputBytes: &output, outputCapacity: output.count)
            return (written, written > 0 ? Data(output.prefix(Int(written))) : Data())
        }
    }
    private func call(_ request: [String: Any]) throws -> [String: Any] {
        let result = try raw(request); XCTAssertGreaterThan(result.0, 0)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
    }
    private func bytes(_ text: String) -> [String: String] { ["bytes": Data(text.utf8).base64EncodedString()] }
    private func request(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        ["version": 1, "operation": op].merging(fields) { _, new in new }
    }
    func testBatchCommandAndFingerprintDecoderABI() throws {
        let paths = [bytes("new\nname"), ["bytes": Data([255]).base64EncodedString()]]
        let decoded = try call(request("decodeFingerprints", ["bytes": Data("000aff\n31320a\n".utf8).base64EncodedString(), "paths": paths]))
        let frames = try XCTUnwrap(decoded["pathFingerprints"] as? [[String: Any]])
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0]["bytes"] as? String, Data([0, 10, 255]).base64EncodedString())
        XCTAssertEqual((frames[1]["path"] as? [String: Any])?["bytes"] as? String, Data([255]).base64EncodedString())
        for op in ["diffs", "fingerprints", "untrackedNumstats"] {
            let result = try call(request("command", ["command": ["operation": op, "directory": bytes("/repo"), "paths": paths, "originalPaths": [NSNull(), bytes("old")]]]))
            let command = try XCTUnwrap(result["command"] as? [String: Any])
            XCTAssertEqual(command["readOnly"] as? Bool, true)
            XCTAssertLessThan((command["shell"] as? String)?.utf8.count ?? Int.max, 1_000_000)
        }
        XCTAssertEqual(try raw(request("decodeFingerprints", ["bytes": Data("0\n".utf8).base64EncodedString(), "paths": paths])).0, -1)
        XCTAssertEqual(try raw(request("command", ["command": ["operation": "diffs", "directory": bytes("/repo"), "paths": [bytes("../bad")]]])).0, -1)
        let tooLong = ["bytes": Data(repeating: 120, count: 4097).base64EncodedString()]
        XCTAssertEqual(try raw(request("command", ["command": ["operation": "fingerprints", "directory": bytes("/repo"), "paths": [tooLong]]])).0, -1)
    }
    func testSharedAndroidGoldenVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "changeset-review-v1", withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.module.url(forResource: "changeset-review-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for vector in vectors {
            let request = try XCTUnwrap(vector["request"] as? [String: Any])
            if vector["refused"] as? Bool == true {
                XCTAssertEqual(try raw(request).0, -1, "\(vector["name"] ?? "vector")")
            } else {
                let actual = try call(request)
                XCTAssertEqual(actual as NSDictionary, try XCTUnwrap(vector["response"] as? NSDictionary), "\(vector["name"] ?? "vector")")
            }
        }
    }
    func testPreviewDistinguishesRealEncodedSizeLimit() throws {
        let anchor: [String: Any] = ["resourceKind": "git", "path": bytes("f"), "startLine": 1, "endLine": 1,
                                   "quotedLines": [bytes("x")], "contextBefore": [], "contextAfter": []]
        let comments = (0..<5).map { ["id": String($0), "anchor": anchor, "text": String(repeating: "x", count: 14_000)] as [String: Any] }
        let document: [String: Any] = ["kind": "tessera.changeset-review", "version": 1, "workingTree": bytes("/repo"),
            "branch": "main", "createdAt": "2026-11-16", "comments": comments, "overallComment": ""]
        let response = try call(request("preview", ["document": document, "overallNote": ""]))
        let preview = try XCTUnwrap(response["preview"] as? [String: Any])
        XCTAssertEqual(preview["failure"] as? String, "tooLarge")
        XCTAssertNil(preview["text"])
    }

    func testVersionInvalidOperationAndBufferContracts() throws {
        XCTAssertEqual(tesseraChangesetReviewV1(requestBytes: nil, requestCount: 1, outputBytes: nil, outputCapacity: 0), -1)
        XCTAssertEqual(try raw(["version": 2, "operation": "status", "bytes": ""]).0, -1)
        XCTAssertEqual(try raw(request("unknown")).0, -1)
        XCTAssertEqual(try raw(request("numstat", ["bytes": "", "capped": true])).0, -1)
        XCTAssertEqual(try raw(request("status", ["bytes": ""]), capacity: 1).0, -1)
        let oversized = Data(repeating: 32, count: 1_048_577)
        oversized.withUnsafeBytes { raw in
            XCTAssertEqual(tesseraChangesetReviewV1(requestBytes: raw.bindMemory(to: UInt8.self).baseAddress, requestCount: oversized.count, outputBytes: nil, outputCapacity: 0), -1)
        }
    }
    func testDiffPairingStreamsNavigationAndAnchorRoundTrip() throws {
        let patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-old\n+new\n"
        let parsed = try call(request("diff", ["bytes": Data(patch.utf8).base64EncodedString()]))
        let diff = try XCTUnwrap(parsed["diff"] as? [String: Any]), files = try XCTUnwrap(diff["files"] as? [[String: Any]])
        let file = try XCTUnwrap(files.first), hunks = try XCTUnwrap(file["hunks"] as? [[String: Any]])
        let pairs = try call(request("pairedRows", ["hunk": try XCTUnwrap(hunks.first)]))
        XCTAssertEqual((pairs["rows"] as? [Any])?.count, 1)
        let changes = try call(request("changes", ["file": file]))
        XCTAssertEqual(((changes["stream"] as? [String: Any])?["rows"] as? [Any])?.count, 3)
        let full = try call(request("fullFile", ["file": file, "oldContents": Data("old\n".utf8).base64EncodedString(), "newContents": Data("new\n".utf8).base64EncodedString()]))
        XCTAssertEqual((full["stream"] as? [String: Any])?["complete"] as? Bool, true)
        let index = try call(request("changeIndex", ["files": files]))
        let targets = try XCTUnwrap(index["targets"] as? [[String: Any]])
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(try call(request("step", ["targets": targets, "fileIndex": 0, "forward": true]))["target"] as? NSDictionary, targets[0] as NSDictionary)
    }
    func testModelBudgetSupportsFollowupOperations() throws {
        let patch = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,10000 @@\n" + String(repeating: "+x\n", count: 10000)
        let parsed = try call(request("diff", ["bytes": Data(patch.utf8).base64EncodedString()]))
        let diff = try XCTUnwrap(parsed["diff"] as? [String: Any])
        XCTAssertEqual(diff["capped"] as? Bool, true)
        let files = try XCTUnwrap(diff["files"] as? [[String: Any]]), file = files[0]
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: request("changeIndex", ["files": files])).count, 1_048_576)
        _ = try call(request("changes", ["file": file]))
        _ = try call(request("changeIndex", ["files": files]))
        let hunk = try XCTUnwrap((file["hunks"] as? [[String: Any]])?.first)
        _ = try call(request("pairedRows", ["hunk": hunk]))
    }
    func testCommandDocumentDeliveryAndFingerprints() throws {
        let command = try call(request("command", ["command": ["operation": "diff", "directory": bytes("/repo"), "base": "abc", "revision": "def"]]))
        XCTAssertTrue(((command["command"] as? [String: Any])?["shell"] as? String)?.contains("'abc' 'def' --") == true)
        let doc: [String: Any] = ["kind": "tessera.changeset-review", "version": 1, "workingTree": bytes("/repo"), "branch": "feature", "headCommit": "abc", "createdAt": "2026-11-15T00:00:00Z", "comments": [], "overallComment": "check this"]
        let encoded = try call(request("document", ["document": doc]))
        let data = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(encoded["documentBytes"] as? String)))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["kind"] as? String, "tessera.changeset-review")
        let write = try call(request("write", ["document": doc, "timestamp": "20261115", "nonce": "a"]))
        XCTAssertEqual((write["write"] as? [String: Any])?["filename"] as? String, "changeset-20261115-a.json")
        let fingerprint = try call(request("fileFingerprint", ["path": bytes("f"), "statusBytes": "", "numstatBytes": "", "contentHash": "YQ=="]))
        _ = try call(request("fingerprint", ["scope": "tree", "statusBytes": "", "numstatBytes": "", "fingerprints": [try XCTUnwrap(fingerprint["fileFingerprint"])], "complete": true]))
    }
    func testMalformedHunkAndHugeFailureCountDoNotTrap() throws {
        let hunk: [String: Any] = ["id": "h", "header": bytes("@@"), "oldStart": Int.max, "oldCount": 0, "newStart": Int.max, "newCount": 0, "lines": []]
        let file: [String: Any] = ["id": "f", "newPath": bytes("f"), "headers": [], "hunks": [hunk], "binary": false, "complete": true]
        XCTAssertEqual(try raw(request("fullFile", ["file": file, "oldContents": "", "newContents": ""])).0, -1)
        let response = try call(request("refresh", ["refreshState": ["failures": Int.max, "nextPollMillis": 0, "wasVisible": true], "nowMillis": Int64.max, "visible": true, "failed": true]))
        XCTAssertEqual((response["refresh"] as? [String: Any])?["delayMillis"] as? Int, 60000)
    }
    func testAllOperationsRefuseOversizedDecodedStringsBeforeDispatch() throws {
        let emptyFile: [String: Any] = ["id": "f", "newPath": bytes("f"), "headers": [], "hunks": [], "binary": false, "complete": true]
        let hunk: [String: Any] = ["id": "h", "header": bytes("@@"), "oldStart": 0, "oldCount": 0, "newStart": 0, "newCount": 0, "lines": []]
        let fingerprint: [String: Any] = ["scope": "s", "metadata": "m", "files": [], "complete": true]
        let anchor: [String: Any] = ["resourceKind": "git", "path": bytes("f"), "startLine": 1, "endLine": 1, "quotedLines": [bytes("same")], "contextBefore": [], "contextAfter": []]
        let document: [String: Any] = ["kind": "tessera.changeset-review", "version": 1, "workingTree": bytes("/repo"), "branch": "main", "createdAt": "now", "comments": [], "overallComment": ""]
        let operations: [String: [String: Any]] = [
            "comparisonRange": ["head": "h", "chosen": "c", "swapped": true],
            "command": ["command": ["operation": "status", "directory": bytes("/repo")]],
            "decodeOutput": ["bytes": "", "maximumBytes": 100], "status": ["bytes": ""], "numstat": ["bytes": ""], "diff": ["bytes": ""],
            "repository": ["bytes": Data("/r\0/r/.git\0/r/.git\0main\0\0".utf8).base64EncodedString()],
            "worktrees": ["bytes": ""], "branches": ["bytes": ""], "pairedRows": ["hunk": hunk], "changes": ["file": emptyFile],
            "fullFile": ["file": emptyFile, "oldContents": "", "newContents": ""], "changeIndex": ["files": []],
            "step": ["targets": [], "fileIndex": 0, "forward": true], "stepFile": ["fileCount": 1, "fileIndex": 0, "forward": true],
            "reanchor": ["anchor": anchor, "path": bytes("f"), "bytes": ""], "document": ["document": document],
            "write": ["document": document, "timestamp": "20261115", "nonce": "a"], "pointer": ["pointerPath": "/tmp/f"],
            "agents": ["agents": [], "host": "h", "workingTree": bytes("/r"), "worktrees": []],
            "refresh": ["refreshState": ["nextPollMillis": 0, "failures": 0, "wasVisible": false], "nowMillis": 0, "visible": true],
            "fingerprint": ["scope": "s", "statusBytes": "", "numstatBytes": "", "fingerprints": [], "complete": true],
            "fileFingerprint": ["path": bytes("f"), "statusBytes": "", "numstatBytes": "", "contentHash": ""],
            "fileList": ["stats": [], "hasHead": true], "scopeKey": ["host": "h", "workingTree": bytes("/r")],
            "acceptRefresh": ["fingerprint": fingerprint, "afterFingerprint": fingerprint]
        ]
        for (operation, fields) in operations {
            XCTAssertGreaterThan(try raw(request(operation, fields)).0, 0, operation)
            // Valid ignored/optional fields still require the same decode bounds
            // on EVERY operation. Prior code returned the normal response here.
            let huge = fields.merging(["pointerPath": "/" + String(repeating: "x", count: 500_000)]) { _, new in new }
            XCTAssertEqual(try raw(request(operation, huge)).0, -1, operation)
        }
    }
    func testFullFileAmplificationAndNestedFieldBounds() throws {
        var file: [String: Any] = ["id": String(repeating: "x", count: 500_000), "newPath": bytes("f"), "headers": [], "hunks": [], "binary": false, "complete": true]
        let contents = Data(String(repeating: "x\n", count: 10000).utf8).base64EncodedString()
        let start = Date()
        XCTAssertEqual(try raw(request("fullFile", ["file": file, "oldContents": contents, "newContents": contents])).0, -1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        file["id"] = "f"
        let stream = try call(request("fullFile", ["file": file, "oldContents": contents, "newContents": contents]))
        XCTAssertEqual((stream["stream"] as? [String: Any])?["capped"] as? Bool, true)
        XCTAssertEqual(((stream["stream"] as? [String: Any])?["rows"] as? [Any])?.count, 1536)
        file["id"] = String(repeating: "f", count: 128)
        let small = Data("x\n".utf8).base64EncodedString()
        let maximumIDStream = try call(request("fullFile", ["file": file, "oldContents": small, "newContents": small]))
        let rows = try XCTUnwrap((maximumIDStream["stream"] as? [String: Any])?["rows"] as? [[String: Any]])
        let line = try XCTUnwrap(rows.first?["line"] as? [String: Any])
        let target: [String: Any] = ["fileID": try XCTUnwrap(file["id"]), "lineID": try XCTUnwrap(line["id"]), "fileIndex": 0, "changeIndex": 0]
        _ = try call(request("step", ["targets": [target], "current": target, "fileIndex": 0, "forward": true]))
        file["id"] = String(repeating: "f", count: 129)
        XCTAssertEqual(try raw(request("changes", ["file": file])).0, -1)
        file["id"] = "f"
        file["newPath"] = bytes(String(repeating: "x", count: 4097))
        XCTAssertEqual(try raw(request("changes", ["file": file])).0, -1)
        let anchor: [String: Any] = ["resourceKind": "git", "path": bytes("f"), "startLine": 1, "endLine": 1,
            "quotedLines": [bytes(String(repeating: "x", count: 16_385))], "contextBefore": [], "contextAfter": []]
        XCTAssertEqual(try raw(request("reanchor", ["anchor": anchor, "path": bytes("f"), "bytes": ""])).0, -1)
        var shortAnchor = anchor; shortAnchor["quotedLines"] = [bytes("x")]
        let comment: [String: Any] = ["id": "c", "anchor": shortAnchor, "text": String(repeating: "x", count: 16_385)]
        let document: [String: Any] = ["kind": "tessera.changeset-review", "version": 1, "workingTree": bytes("/r"), "branch": "main", "createdAt": "now", "comments": [comment], "overallComment": ""]
        XCTAssertEqual(try raw(request("document", ["document": document])).0, -1)
        file["newPath"] = bytes("f")
        XCTAssertEqual(try raw(request("changeIndex", ["files": Array(repeating: file, count: 1537)])).0, -1)
    }
    func testResponseBudgetRefusesExpansionEvenForSizeProbe() throws {
        // Bounded identifiers on many rows still fit the response budget.
        let line: [String: Any] = ["id": "l", "kind": "addition", "content": bytes("x"), "hasNewline": true]
        let hunk: [String: Any] = ["id": String(repeating: "h", count: 256), "header": bytes("@@"), "oldStart": 0, "oldCount": 0,
            "newStart": 1, "newCount": 1536, "lines": Array(repeating: line, count: 1536)]
        let file: [String: Any] = ["id": "f", "newPath": bytes("f"), "headers": [], "hunks": [hunk], "binary": false, "complete": true]
        _ = try call(request("changes", ["file": file]))
        // Pairing duplicates context; this request fits in 1 MiB but its
        // response would not. Refuse even the initial size probe.
        let longLine: [String: Any] = ["id": String(repeating: "l", count: 256), "kind": "context", "content": bytes(String(repeating: "x", count: 3000)), "hasNewline": true]
        let paired: [String: Any] = ["id": "h", "header": bytes("@@"), "oldStart": 1, "oldCount": 200, "newStart": 1,
            "newCount": 200, "lines": Array(repeating: longLine, count: 200)]
        XCTAssertEqual(try raw(request("pairedRows", ["hunk": paired])).0, -1)
    }

    func testDuplicateJSONKeysCannotBypassIdentifierValidation() throws {
        let huge = String(repeating: "x", count: 500_000)
        for ids in ["\"id\":\"\(huge)\",\"id\":\"f\"", "\"id\":\"f\",\"id\":\"\(huge)\""] {
            let fullFile = "{\"version\":1,\"operation\":\"fullFile\",\"file\":{\(ids),\"headers\":[],\"hunks\":[],\"binary\":false,\"complete\":true},\"oldContents\":\"\",\"newContents\":\"\"}"
            let agents = "{\"version\":1,\"operation\":\"agents\",\"agents\":[{\(ids),\"host\":\"h\"}],\"host\":\"h\",\"workingTree\":{\"bytes\":\"L3I=\"},\"worktrees\":[]}"
            for json in [fullFile, agents] {
                let data = Data(json.utf8)
                data.withUnsafeBytes { raw in
                    let size = tesseraChangesetReviewV1(requestBytes: raw.bindMemory(to: UInt8.self).baseAddress, requestCount: data.count, outputBytes: nil, outputCapacity: 0)
                    XCTAssertTrue(size == -1 || (0 < size && size < 1024))
                }
            }
        }
    }
    func testCheckedRequestsLargeWireBoundsAndPagingABI() throws {
        let head = String(repeating: "a", count: 40)
        let command: [String: Any] = ["operation": "diff", "directory": bytes("/repo"), "path": bytes("f"), "checked": true, "offset": 7, "maximumBytes": 98_304]
        let built = try call(request("command", ["command": command]))
        XCTAssertGreaterThan((built["command"] as? [String: Any])?["maximumWireBytes"] as? Int ?? 0, 196_608)
        let patch = Data(repeating: 255, count: 98_304)
        let fingerprint = Data((head+"\n").utf8)
        let evidence = [fingerprint, fingerprint, fingerprint, fingerprint, Data(), Data(), Data(), Data()]
        let hex: (Data) -> String = { $0.map { String(format: "%02x", $0) }.joined() }
        let wire = "TESSERA_DIFF_PAGE_V2\nworking\n7\n98312\n-1\n" + (evidence + [patch]).map(hex).joined(separator: "\n") + "\n"
        let decoded = try call(request("decodeCheckedDiff", ["bytes": Data(wire.utf8).base64EncodedString(), "command": command]))
        let value = try XCTUnwrap(decoded["checkedDiff"] as? [String: Any])
        XCTAssertEqual(value["patch"] as? String, patch.base64EncodedString()); XCTAssertEqual(value["patchCapped"] as? Bool, true)
        XCTAssertEqual(value["before"] as? String, fingerprint.base64EncodedString())
        XCTAssertEqual(try raw(request("decodeCheckedDiff", ["bytes": Data(wire.dropLast().utf8).base64EncodedString(), "command": command])).0, -1)
        XCTAssertEqual(try raw(request("diffPage", ["bytes": Data(repeating: 65, count: 98_369).base64EncodedString()])).0, -1)
        let patchText = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-a\n+b\n@@ -20 +20 @@\n-c\n+d\n"
        let first = try call(request("diffPage", ["bytes": Data(patchText.utf8).base64EncodedString()]))
        let page = try XCTUnwrap(first["page"] as? [String: Any]), file = try XCTUnwrap(page["file"] as? [String: Any])
        let hunks = try XCTUnwrap(file["hunks"] as? [[String: Any]])
        XCTAssertEqual(hunks.count, 2)
        let hunkOffset = try XCTUnwrap(patchText.range(of: "@@ -20")).lowerBound
        let offset = patchText.utf8.distance(from: patchText.utf8.startIndex, to: hunkOffset)
        var metadata = file; metadata["hunks"] = []
        let last = try call(request("diffPage", ["bytes": Data(patchText[hunkOffset...].utf8).base64EncodedString(),
            "file": metadata, "offset": offset, "firstHunkIndex": 1]))
        let lastPage = try XCTUnwrap(last["page"] as? [String: Any]), lastFile = try XCTUnwrap(lastPage["file"] as? [String: Any])
        XCTAssertEqual((lastFile["hunks"] as? [NSDictionary])?.first, hunks[1] as NSDictionary)
        XCTAssertEqual(try raw(request("diffPage", ["bytes": "", "file": file, "offset": offset])).0, -1)
    }

    func testMidHunkContinuationAndInterpretationGuardABI() throws {
        let patch = Data(("diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1,1000 @@\n" + String(repeating: "+x\r\n", count: 1000)).utf8)
        let first = try call(request("diffPage", ["bytes": patch.base64EncodedString()]))
        let page = try XCTUnwrap(first["page"] as? [String: Any])
        let token = try XCTUnwrap(page["continuation"] as? [String: Any])
        let offset = try XCTUnwrap(page["nextOffset"] as? Int)
        XCTAssertEqual(token["offset"] as? Int, offset)
        XCTAssertEqual(token["lineIndex"] as? Int, 512)
        XCTAssertEqual(page["nextHunkIndex"] as? Int, 0)
        var metadata = try XCTUnwrap(page["file"] as? [String: Any]); metadata["hunks"] = []
        let tail = try call(request("diffPage", ["bytes": Data(patch.dropFirst(offset)).base64EncodedString(),
            "offset": offset, "file": metadata, "continuation": token]))
        let last = try XCTUnwrap(tail["page"] as? [String: Any])
        XCTAssertEqual(last["continuesHunk"] as? Bool, true); XCTAssertNil(last["nextOffset"])
        let hunks = (last["file"] as? [String: Any])?["hunks"] as? [[String: Any]]
        XCTAssertEqual((hunks?.first?["lines"] as? [Any])?.count, 488)
        var invalid = token; invalid["offset"] = offset+1
        XCTAssertEqual(try raw(request("diffPage", ["bytes": Data(patch.dropFirst(offset)).base64EncodedString(),
            "offset": offset, "file": metadata, "continuation": invalid])).0, -1)
        let status: [String: Any] = ["headers": [:], "entries": [], "complete": true]
        let fp: [String: Any] = ["scope": "s", "metadata": "m", "files": [["path": bytes("nested/.gitattributes"), "signature": "a"]], "complete": true]
        let same = try call(request("interpretationChanged", ["fingerprint": fp, "afterFingerprint": fp,
            "previousStatus": status, "status": status]))
        XCTAssertEqual(same["interpretationChanged"] as? Bool, false)
        let initial = try call(request("interpretationChanged", ["afterFingerprint": fp, "status": status]))
        XCTAssertEqual(initial["interpretationChanged"] as? Bool, true)
    }

    func testTypeChangeSectionBoundaryAndOverflowFallbackABI() throws {
        let first = "diff --git a/f b/f\ndeleted file mode 120000\n--- a/f\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n"
        let second = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1 @@\n+new\n"
        let full = try call(request("diffPage", ["bytes": Data((first+second).utf8).base64EncodedString()]))
        let fullFile = try XCTUnwrap((full["page"] as? [String: Any])?["file"] as? [String: Any])
        let fullHunks = try XCTUnwrap(fullFile["hunks"] as? [NSDictionary])
        XCTAssertEqual(fullHunks.count, 2)
        let page1 = try call(request("diffPage", ["bytes": Data((first+"diff --git a/f b/f\n").utf8).base64EncodedString(), "capped": true]))
        let page = try XCTUnwrap(page1["page"] as? [String: Any])
        var metadata = try XCTUnwrap(page["file"] as? [String: Any]); metadata["hunks"] = []
        let offset = try XCTUnwrap(page["nextOffset"] as? Int)
        XCTAssertEqual(offset, first.utf8.count)
        let page2 = try call(request("diffPage", ["bytes": Data((first+second).utf8.dropFirst(offset)).base64EncodedString(),
            "offset": offset, "file": metadata, "firstHunkIndex": page["nextHunkIndex"] ?? 0,
            "continuation": page["continuation"] ?? NSNull()]))
        let last = try XCTUnwrap(page2["page"] as? [String: Any])
        XCTAssertNil(last["failure"])
        XCTAssertEqual(((last["file"] as? [String: Any])?["hunks"] as? [NSDictionary])?.last, fullHunks.last)
        let command: [String: Any] = ["operation": "diff", "directory": bytes("/repo"), "path": bytes("f"), "checked": true]
        let marker = Data("TESSERA_EVIDENCE_OVERFLOW\n".utf8)
        let hex = marker.map { String(format: "%02x", $0) }.joined()
        let wire = "TESSERA_DIFF_PAGE_V3\nworking\n0\n0\n-1\n1\n\n\n" + hex + "\n" + hex + "\n\n\n\n\n\n"
        let decoded = try call(request("decodeCheckedDiff", ["bytes": Data(wire.utf8).base64EncodedString(), "command": command]))
        let evidence = try XCTUnwrap(decoded["checkedDiff"] as? [String: Any])
        let result = try call(request("validateCheckedDiff", ["checkedDiff": evidence, "command": command,
            "status": ["headers": [:], "entries": [], "complete": true], "expected": "", "stableInterpretation": true]))
        XCTAssertEqual(result["validation"] as? String, "unverifiable")
        var changedCommand = command; changedCommand["prefixChecksum"] = 2
        let changed = try call(request("validateCheckedDiff", ["checkedDiff": evidence, "command": changedCommand,
            "status": ["headers": [:], "entries": [], "complete": true], "expected": "", "stableInterpretation": true]))
        XCTAssertEqual(changed["validation"] as? String, "changed")
    }

}
