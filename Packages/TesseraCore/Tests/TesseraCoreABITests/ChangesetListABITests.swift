import Foundation
import XCTest
import TesseraArtifactsCore
import TesseraCoreABI

/// List paging, list-scale bounds and host-problem classification across the
/// changeset ABI (the Android reader's contract). Host-free: frames are built
/// here exactly as review_list_capture prints them.
final class ChangesetListABITests: XCTestCase {
    private func raw(_ request: [String: Any]) throws -> (Int32, Data) {
        let data = try JSONSerialization.data(withJSONObject: request)
        return data.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: UInt8.self).baseAddress
            let size = tesseraChangesetReviewV1(requestBytes: input, requestCount: data.count, outputBytes: nil, outputCapacity: 0)
            guard size > 0 else { return (size, Data()) }
            var output = [UInt8](repeating: 0, count: Int(size))
            let written = tesseraChangesetReviewV1(requestBytes: input, requestCount: data.count, outputBytes: &output, outputCapacity: output.count)
            return (written, written > 0 ? Data(output.prefix(Int(written))) : Data())
        }
    }
    private func call(_ request: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let result = try raw(request); XCTAssertGreaterThan(result.0, 0, file: file, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.1) as? [String: Any], file: file, line: line)
    }
    private func refused(_ request: [String: Any], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try raw(request).0, -1, message, file: file, line: line)
    }
    private func bytes(_ text: String) -> [String: String] { ["bytes": Data(text.utf8).base64EncodedString()] }
    private func request(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        ["version": 1, "operation": op].merging(fields) { _, new in new }
    }
    private let head = String(repeating: "a", count: 40)
    /// One record-list page exactly as the host frames it.
    private func wire(_ output: Data, operation: String, offset: Int, cap: Int, entries: Int) -> Data {
        let window = output.dropFirst(offset).prefix(cap)
        let checksum = ChangesetParsers.prefixChecksumValue(Data(output.prefix(offset)))
        let hex = window.map { String(format: "%02x", $0) }.joined()
        return Data("TESSERA_LIST_PAGE_V1\n\(operation)\n\(offset)\n\(output.count)\n\(offset == 0 ? String(entries) : "-1")\n\(checksum)\n\(hex)\n".utf8)
    }
    private func pageCommand(_ operation: String, offset: Int, cap: Int = 32_000) -> [String: Any] {
        ["operation": operation, "directory": bytes("/repo"), "offset": offset, "maximumBytes": cap]
    }
    private func assembly(_ operation: String, maximumEntries: Int = ChangesetCommands.maximumListedEntries) -> [String: Any] {
        ["operation": operation, "maximumEntries": maximumEntries, "bytes": "", "nextOffset": 0, "checksum": 1,
         "entries": 0, "totalEntries": 0, "complete": false, "restarts": 0]
    }
    private struct Assembled { var slices: [Data]; var state: [String: Any]; var pages: Int; var steps: [String] }
    /// Pages through the ABI as Android does: listPage, then listAssemblyAppend
    /// with the accumulated bytes kept by the caller.
    private func assemble(_ operation: String, output: (Int) -> Data, entries: Int, cap: Int = 32_000,
                          maximumEntries: Int = ChangesetCommands.maximumListedEntries) throws -> Assembled {
        var state = assembly(operation, maximumEntries: maximumEntries)
        var slices: [Data] = [], pages = 0, steps: [String] = []
        while state["complete"] as? Bool != true {
            let offset = try XCTUnwrap(state["nextOffset"] as? Int)
            let command = pageCommand(operation, offset: offset, cap: cap)
            let shell = try XCTUnwrap((try call(request("command", ["command": command]))["command"] as? [String: Any])?["shell"] as? String)
            XCTAssertTrue(shell.contains("TESSERA_LIST_PAGE_V1"))
            let page = try XCTUnwrap(try call(request("listPage", ["bytes": wire(output(pages), operation: operation, offset: offset, cap: cap, entries: entries).base64EncodedString(),
                                                                    "command": command]))["listPage"] as? [String: Any])
            let appended = try call(request("listAssemblyAppend", ["assembly": state, "listPage": page]))
            var next = try XCTUnwrap(appended["assembly"] as? [String: Any])
            let consumed = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(next["bytes"] as? String)))
            let step = try XCTUnwrap(appended["step"] as? String)
            steps.append(step)
            if step == "restarted" { slices.removeAll(); XCTAssertTrue(consumed.isEmpty) } else { slices.append(consumed) }
            next["bytes"] = ""; state = next; pages += 1
            XCTAssertEqual(appended["omittedEntries"] as? Int, (next["complete"] as? Bool == true) ? max(0, (next["totalEntries"] as? Int ?? 0) - (next["entries"] as? Int ?? 0)) : 0)
            if pages > 200 { XCTFail("no progress"); break }
        }
        return Assembled(slices: slices, state: state, pages: pages, steps: steps)
    }
    private func tracked(_ count: Int, prefix: String = "f") -> Data {
        var output = Data("# branch.oid \(head)\0# branch.head main\0".utf8)
        for i in 1...count { output.append(Data("1 .M N... 100644 100644 100644 \(head) \(head) \(prefix)/\(String(format: "%04d", i)).txt\0".utf8)) }
        output.append(Data("2 R. N... 100644 100644 100644 \(head) \(head) R100 renamed/new.txt\0renamed/old.txt\0".utf8))
        return output
    }

    func testStatusPagesAssembleAndParsePageByPage() throws {
        let output = tracked(600)
        XCTAssertGreaterThan(output.count, 65_536)
        let assembled = try assemble("status", output: { _ in output }, entries: 601)
        XCTAssertGreaterThan(assembled.pages, 2)
        XCTAssertEqual(assembled.slices.reduce(Data(), +), output)
        XCTAssertEqual(assembled.state["entries"] as? Int, 601); XCTAssertEqual(assembled.state["totalEntries"] as? Int, 601)
        XCTAssertEqual(assembled.steps.last, "done")
        var entries: [[String: Any]] = [], headers: [String: Any] = [:]
        for slice in assembled.slices {
            let parsed = try XCTUnwrap(try call(request("status", ["bytes": slice.base64EncodedString(), "maximumEntries": ChangesetCommands.maximumListedEntries,
                                                                   "maximumBytes": ChangesetCommands.maximumBytes]))["status"] as? [String: Any])
            XCTAssertEqual(parsed["complete"] as? Bool, true)
            entries += try XCTUnwrap(parsed["entries"] as? [[String: Any]])
            headers.merge(parsed["headers"] as? [String: Any] ?? [:]) { first, _ in first }
        }
        XCTAssertEqual(entries.count, 601); XCTAssertEqual(headers["branch.head"] as? String, "main")
        XCTAssertEqual((entries.last?["originalPath"] as? [String: Any])?["bytes"] as? String, Data("renamed/old.txt".utf8).base64EncodedString())
        // The v1 single-shot parse keeps its 512-entry bound.
        let single = try XCTUnwrap(try call(request("status", ["bytes": output.base64EncodedString()]))["status"] as? [String: Any])
        XCTAssertEqual(single["complete"] as? Bool, false)
        // Parse budgets are bounded.
        for (entries, cap) in [(0, 1000), (ChangesetCommands.maximumListedEntries + 1, 1000), (10, 0), (10, ChangesetCommands.maximumBytes + 1)] {
            try refused(request("status", ["bytes": "", "maximumEntries": entries, "maximumBytes": cap]))
            try refused(request("numstat", ["bytes": "", "maximumEntries": entries, "maximumBytes": cap]))
        }
    }

    func testNumstatPagesKeepRenamesWholeAndParsePastTheSingleShotLimit() throws {
        var output = Data()
        for i in 1...700 { output.append(Data("3\t1\tsrc/module-\(String(format: "%04d", i)).swift\0".utf8)) }
        output.append(Data("0\t0\t\0old name\0new name\0".utf8))
        let assembled = try assemble("numstat", output: { _ in output }, entries: 701, cap: 4096)
        XCTAssertGreaterThan(assembled.pages, 3)
        XCTAssertEqual(assembled.slices.reduce(Data(), +), output)
        var stats: [[String: Any]] = []
        for slice in assembled.slices {
            stats += try XCTUnwrap(try call(request("numstat", ["bytes": slice.base64EncodedString(), "maximumEntries": ChangesetCommands.maximumListedEntries]))["stats"] as? [[String: Any]])
        }
        XCTAssertEqual(stats.count, 701)
        XCTAssertEqual((stats.last?["originalPath"] as? [String: Any])?["bytes"] as? String, Data("old name".utf8).base64EncodedString())
        // The v1 numstat op still refuses more than 512 records.
        try refused(request("numstat", ["bytes": output.base64EncodedString()]))
    }

    func testAChangedEarlierPageRestartsAndTheCapCountsTheRest() throws {
        let before = tracked(400), after = tracked(401, prefix: "e")
        let restarted = try assemble("status", output: { $0 == 0 ? before : after }, entries: 402)
        XCTAssertEqual(restarted.steps.prefix(2), ["next", "restarted"])
        XCTAssertEqual(restarted.state["restarts"] as? Int, 1)
        XCTAssertEqual(restarted.slices.reduce(Data(), +), after)
        // Cap + 1: the first `cap` entries list and one more is counted.
        var untracked = Data()
        for i in 1...5 { untracked.append(Data("? node_modules/m\(i).js\0".utf8)) }
        let capped = try assemble("status", output: { _ in untracked }, entries: 5, maximumEntries: 4)
        XCTAssertEqual(capped.state["entries"] as? Int, 4); XCTAssertEqual(capped.state["complete"] as? Bool, true)
        let last = try call(request("listAssemblyAppend", ["assembly": assembly("status", maximumEntries: 4),
            "listPage": ["operation": "status", "offset": 0, "totalBytes": untracked.count, "totalEntries": 5, "prefixChecksum": 1, "bytes": untracked.base64EncodedString()]]))
        XCTAssertEqual(last["omittedEntries"] as? Int, 1); XCTAssertEqual(last["step"] as? String, "done")
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap((last["assembly"] as? [String: Any])?["bytes"] as? String))?.split(separator: 0).count, 4)
    }

    func testListPagesRefuseOversizeCapsForgedStateAndReportProducerFailures() throws {
        // Commands whose wire could not cross back are refused at build time.
        for cap in [nil, 0, 32_001, 98_304] as [Int?] {
            var command = pageCommand("status", offset: 0)
            if let cap { command["maximumBytes"] = cap } else { command.removeValue(forKey: "maximumBytes") }
            try refused(request("command", ["command": command]), "cap \(String(describing: cap))")
            try refused(request("listPage", ["bytes": "", "command": command]))
        }
        // Single-shot status is unchanged.
        XCTAssertNotNil(try call(request("command", ["command": ["operation": "status", "directory": bytes("/repo")]]))["command"])
        try refused(request("command", ["command": ["operation": "status", "directory": bytes("/repo"), "offset": 0, "maximumBytes": 1000, "path": bytes("f")]]))
        let failed = try call(request("listPage", ["bytes": Data("TESSERA_LIST_EXIT:127\n".utf8).base64EncodedString(), "command": pageCommand("status", offset: 0)]))
        XCTAssertEqual(failed["exitCode"] as? Int, 127); XCTAssertNil(failed["listPage"])
        try refused(request("listPage", ["bytes": Data("garbage\n".utf8).base64EncodedString(), "command": pageCommand("status", offset: 0)]))
        let output = Data("? a\0".utf8)
        try refused(request("listPage", ["bytes": wire(output, operation: "status", offset: 0, cap: 32_000, entries: 1).base64EncodedString(),
                                         "command": pageCommand("numstat", offset: 0)]))
        let page: [String: Any] = ["operation": "status", "offset": 0, "totalBytes": 4, "totalEntries": 1, "prefixChecksum": 1, "bytes": output.base64EncodedString()]
        XCTAssertEqual(try call(request("listAssemblyAppend", ["assembly": assembly("status"), "listPage": page]))["step"] as? String, "done")
        let forged: [(String, Any)] = [("bytes", output.base64EncodedString()), ("restarts", 65), ("entries", 10_001), ("nextOffset", -1),
                                       ("nextOffset", Int.max), ("totalEntries", Int.max), ("maximumEntries", 0), ("operation", "diff")]
        for (key, value) in forged {
            var state = assembly("status"); state[key] = value
            try refused(request("listAssemblyAppend", ["assembly": state, "listPage": page]), key)
        }
        for (key, value) in [("offset", Int.max), ("totalBytes", Int.max), ("totalEntries", -1), ("operation", "numstat")] as [(String, Any)] {
            var bad = page; bad[key] = value
            try refused(request("listAssemblyAppend", ["assembly": assembly("status"), "listPage": bad]), key)
        }
        var elsewhere = page; elsewhere["offset"] = 8
        try refused(request("listAssemblyAppend", ["assembly": assembly("status"), "listPage": elsewhere]), "a page from another offset is a caller error")
    }

    func testHostProblemsAndGitVersionsAreClassifiedOnce() throws {
        func problem(_ code: Int?, _ stderr: String, timedOut: Bool = false) throws -> String? {
            var fields: [String: Any] = ["stderr": Data(stderr.utf8).base64EncodedString(), "timedOut": timedOut]
            if let code { fields["exitCode"] = code }
            return try call(request("classifyHostProblem", fields))["hostProblem"] as? String
        }
        XCTAssertEqual(try problem(127, "sh: 1: git: not found\n"), "gitMissing")
        XCTAssertEqual(try problem(1, "bash: git: command not found\n"), "gitMissing")
        XCTAssertEqual(try problem(129, "unknown option: --config-env=core.fsmonitor=GIT_CONFIG_VALUE_0\nusage: git [--version]\n"), "gitTooOld")
        XCTAssertEqual(try problem(nil, "", timedOut: true), "timedOut")
        XCTAssertNil(try problem(128, "fatal: not a git repository\n"))
        XCTAssertNil(try call(request("classifyHostProblem"))["hostProblem"])
        try refused(request("classifyHostProblem", ["stderr": Data(count: ChangesetABIBoundsProbe.stderrLimit + 1).base64EncodedString()]))
        let version = try call(request("gitVersion", ["bytes": Data("git version 2.25.1\n".utf8).base64EncodedString()]))
        XCTAssertEqual(version["gitVersion"] as? String, "2.25.1"); XCTAssertEqual(version["gitTooOld"] as? Bool, true)
        let current = try call(request("gitVersion", ["bytes": Data("git version 2.39.3 (Apple Git-146)\n".utf8).base64EncodedString()]))
        XCTAssertEqual(current["gitVersion"] as? String, "2.39.3"); XCTAssertEqual(current["gitTooOld"] as? Bool, false)
        XCTAssertNil(try call(request("gitVersion", ["bytes": Data("bash: git: command not found".utf8).base64EncodedString()]))["gitVersion"])
    }

    func testOptInBatchesAndBatchFingerprints() throws {
        let paths = (1...ChangesetCommands.maximumBatchPaths).map { bytes(String(format: "node_modules/pkg/m%04d.js", $0)) }
        for op in ["fingerprints", "untrackedNumstats"] {
            let command: [String: Any] = ["operation": op, "directory": bytes("/repo"), "paths": paths]
            try refused(request("command", ["command": command]), "v1 keeps 32 paths")
            let built = try XCTUnwrap(try call(request("command", ["command": command, "batchPaths": 256]))["command"] as? [String: Any])
            XCTAssertLessThanOrEqual((built["shell"] as? String)?.utf8.count ?? .max, ChangesetCommands.maximumCommandBytes)
            try refused(request("command", ["command": command, "batchPaths": 257]))
            try refused(request("command", ["command": command, "batchPaths": 0]))
        }
        try refused(request("command", ["command": ["operation": "diffs", "directory": bytes("/repo"), "paths": Array(paths.prefix(33))], "batchPaths": 256]))
        let frames = Data(String(repeating: "m-rw-r--r--:" + head + "\n", count: 33).utf8).base64EncodedString()
        try refused(request("decodeFingerprints", ["bytes": frames, "paths": Array(paths.prefix(33))]))
        XCTAssertEqual((try call(request("decodeFingerprints", ["bytes": frames, "paths": Array(paths.prefix(33)), "maximumPaths": 256]))["pathFingerprints"] as? [Any])?.count, 33)
        try refused(request("decodeFingerprints", ["bytes": frames, "paths": Array(paths.prefix(33)), "maximumPaths": 257]))
        // A batch of per-file signatures equals the single-file operation.
        let inputs: [[String: Any]] = (0..<3).map { ["path": bytes("f\($0)"), "statusBytes": Data("s\($0)".utf8).base64EncodedString(),
                                                    "numstatBytes": Data("1:1:false".utf8).base64EncodedString(), "contentHash": Data("h".utf8).base64EncodedString()] }
        let batch = try XCTUnwrap(try call(request("fileFingerprints", ["fileInputs": inputs]))["fileFingerprints"] as? [NSDictionary])
        for (index, input) in inputs.enumerated() {
            XCTAssertEqual(batch[index], try call(request("fileFingerprint", input))["fileFingerprint"] as? NSDictionary)
        }
    }

    /// Readers hand whole lists (up to the listed-entry cap plus untracked
    /// counts) to the list operations; everything else keeps v1 bounds.
    func testListOperationsCarryTenThousandEntriesAndOthersKeepTheirBounds() throws {
        let count = ChangesetCommands.maximumListedEntries
        let entries: [[String: Any]] = (0..<count).map { i in
            ["kind": "1", "xy": ".M", "submodule": "N...", "path": bytes(String(format: "src/area-%02d/file-%05d.kt", i % 50, i)),
             "fields": [".M", "N...", "100644", "100644", "100644", head, head]]
        }
        let stats: [[String: Any]] = (0..<(count + 512)).map { i in
            ["path": bytes(String(format: "src/area-%02d/file-%05d.kt", i % 50, i)), "additions": 3, "deletions": 1, "binary": false]
        }
        let status: [String: Any] = ["headers": ["branch.head": "main"], "entries": entries, "complete": true]
        let list = try XCTUnwrap(try call(request("fileList", ["status": status, "stats": stats, "hasHead": true]))["fileList"] as? [String: Any])
        XCTAssertEqual((list["files"] as? [Any])?.count, count + 512); XCTAssertEqual(list["complete"] as? Bool, true)
        let files: [[String: Any]] = (0..<count).map { ["path": bytes(String(format: "f-%05d", $0)), "signature": String(format: "%016x", $0)] }
        let fingerprint: [String: Any] = ["scope": "s", "metadata": "m", "files": files, "complete": true]
        XCTAssertEqual(try call(request("acceptRefresh", ["fingerprint": fingerprint, "afterFingerprint": fingerprint]))["accepted"] as? Bool, true)
        let decision = try XCTUnwrap(try call(request("refresh", ["refreshState": ["fingerprint": fingerprint, "nextPollMillis": 0, "failures": 0, "wasVisible": true],
            "nowMillis": 1, "visible": true, "fingerprint": fingerprint]))["refresh"] as? [String: Any])
        XCTAssertEqual((decision["fetchPaths"] as? [Any])?.count, 0)
        let statusBytes = Data(repeating: 65, count: 2 * 1_048_576).base64EncodedString()
        let built = try XCTUnwrap(try call(request("fingerprint", ["scope": "s", "statusBytes": statusBytes, "numstatBytes": "", "fingerprints": files, "complete": true]))["fingerprint"] as? [String: Any])
        XCTAssertEqual((built["files"] as? [Any])?.count, count)
        XCTAssertEqual(try call(request("interpretationChanged", ["fingerprint": fingerprint, "afterFingerprint": fingerprint, "previousStatus": status, "status": status]))["interpretationChanged"] as? Bool, false)
        // Past the list bound, refused cleanly.
        let tooMany = Array(repeating: stats[0], count: ChangesetABIBoundsProbe.listElements + 1)
        try refused(request("fileList", ["stats": tooMany, "hasHead": true]))
        // Non-list operations keep 1536 elements and a 1 MiB request.
        let target: [String: Any] = ["fileID": "f", "fileIndex": 0, "changeIndex": 0]
        try refused(request("step", ["targets": Array(repeating: target, count: 1537), "fileIndex": 0, "forward": true]))
        let padding = Array(repeating: String(repeating: "x", count: 4000), count: 300)
        try refused(request("stepFile", ["fileCount": 1, "fileIndex": 0, "forward": true, "ignored": padding]), "over 1 MiB")
        XCTAssertGreaterThan(try raw(request("stepFile", ["fileCount": 1, "fileIndex": 0, "forward": true, "ignored": Array(padding.prefix(100))])).0, 0)
        try refused(request("status", ["bytes": Data(repeating: 65, count: 98_369).base64EncodedString(), "maximumEntries": 10]))
    }
}

/// Mirrors the ABI's documented bounds for assertions (the ABI type is internal).
private enum ChangesetABIBoundsProbe {
    static let listElements = ChangesetCommands.maximumListedEntries + 1_024
    static let stderrLimit = 16_384
}
