import Foundation
import XCTest
import TesseraAgentCore

final class AgentReviewPointerTests: XCTestCase {
    private struct Vector: Decodable {
        struct Padding: Decodable {
            let unit: String
            let count: Int
        }

        let name: String
        let input: String
        let kind: String?
        let padding: Padding?
    }

    func testPointerVectors() throws {
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(Self.vectors.utf8))
        for vector in vectors {
            let text = vector.padding.map { padding in
                vector.input.replacingOccurrences(of: "{pad}", with: String(repeating: padding.unit, count: padding.count))
            } ?? vector.input
            let actual = AgentReviewPointer.kind(of: text)
            XCTAssertEqual(actual.map { String(describing: $0) }, vector.kind, vector.name)
        }
    }

    // Copied verbatim in the Android AgentReviewPointerTest. Keep both lists identical.
    private static let vectors = #"""
    [
        {"name":"changeset with space, quote, backslash and non-ASCII","input":"Review comments: \"/tmp/review with space \\\"quote\\\" \\\\ café.json\" (tessera.changeset-review v1).","kind":"changeset"},
        {"name":"document with space, quote, backslash and non-ASCII","input":"Review comments: \"/tmp/review with space \\\"quote\\\" \\\\ café.json\" (tessera.document-review v1).","kind":"document"},
        {"name":"surrounding whitespace","input":"\r\n\t \u0085\u00a0Review comments: \"/tmp/review.json\" (tessera.changeset-review v1).\u2028\u3000 \n","kind":"changeset"},
        {"name":"escaped slash, Unicode and surrogate pair","input":"Review comments: \"\\/tmp\\/r\\u00e9sum\\u00e9-\\uD83D\\uDCDD.json\" (tessera.document-review v1).","kind":"document"},
        {"name":"escaped absolute slash, tab, backspace and form feed","input":"Review comments: \"\\u002Ftmp/review\\t\\b\\f.json\" (tessera.changeset-review v1).","kind":"changeset"},
        {"name":"unescaped supplementary scalar","input":"Review comments: \"/tmp/📝.json\" (tessera.changeset-review v1).","kind":"changeset"},
        {"name":"root path","input":"Review comments: \"/\" (tessera.changeset-review v1).","kind":"changeset"},
        {"name":"trailing words","input":"Review comments: \"/tmp/review.json\" (tessera.changeset-review v1). More text"},
        {"name":"leading words","input":"Please read. Review comments: \"/tmp/review.json\" (tessera.changeset-review v1)."},
        {"name":"extra internal space","input":"Review comments:  \"/tmp/review.json\" (tessera.changeset-review v1)."},
        {"name":"missing separator space","input":"Review comments: \"/tmp/review.json\"(tessera.changeset-review v1)."},
        {"name":"unknown kind","input":"Review comments: \"/tmp/review.json\" (tessera.code-review v1)."},
        {"name":"unsupported version","input":"Review comments: \"/tmp/review.json\" (tessera.changeset-review v2)."},
        {"name":"missing period","input":"Review comments: \"/tmp/review.json\" (tessera.changeset-review v1)"},
        {"name":"relative path","input":"Review comments: \"tmp/review.json\" (tessera.changeset-review v1)."},
        {"name":"empty path","input":"Review comments: \"\" (tessera.changeset-review v1)."},
        {"name":"missing string literal","input":"Review comments: (tessera.changeset-review v1)."},
        {"name":"unterminated string","input":"Review comments: \"/tmp/review.json (tessera.changeset-review v1)."},
        {"name":"single quoted string","input":"Review comments: '/tmp/review.json' (tessera.changeset-review v1)."},
        {"name":"extra string after path","input":"Review comments: \"/tmp/review.json\" \"extra\" (tessera.changeset-review v1)."},
        {"name":"invalid escape","input":"Review comments: \"/tmp/review\\q.json\" (tessera.changeset-review v1)."},
        {"name":"invalid hex digit","input":"Review comments: \"/tmp/review\\u12z4.json\" (tessera.changeset-review v1)."},
        {"name":"short Unicode escape","input":"Review comments: \"/tmp/review\\u123\" (tessera.changeset-review v1)."},
        {"name":"unpaired high surrogate","input":"Review comments: \"/tmp/review\\uD83D.json\" (tessera.changeset-review v1)."},
        {"name":"unpaired low surrogate","input":"Review comments: \"/tmp/review\\uDCDD.json\" (tessera.changeset-review v1)."},
        {"name":"high surrogate without low surrogate","input":"Review comments: \"/tmp/review\\uD83D\\u00E9.json\" (tessera.changeset-review v1)."},
        {"name":"raw tab inside string","input":"Review comments: \"/tmp/review\t.json\" (tessera.changeset-review v1)."},
        {"name":"decoded LF","input":"Review comments: \"/tmp/review\\n.json\" (tessera.changeset-review v1)."},
        {"name":"decoded CR","input":"Review comments: \"/tmp/review\\r.json\" (tessera.changeset-review v1)."},
        {"name":"decoded NUL","input":"Review comments: \"/tmp/review\\u0000.json\" (tessera.changeset-review v1)."},
        {"name":"decoded Unicode LF","input":"Review comments: \"/tmp/review\\u000A.json\" (tessera.changeset-review v1)."},
        {"name":"BOM before line","input":"\ufeffReview comments: \"/tmp/review.json\" (tessera.changeset-review v1)."},
        {"name":"file separator before line","input":"\u001cReview comments: \"/tmp/review.json\" (tessera.changeset-review v1)."},
        {"name":"32 KiB exactly","input":"Review comments: \"/tmp/{pad}.json\" (tessera.changeset-review v1).","kind":"changeset","padding":{"unit":"x","count":32708}},
        {"name":"32 KiB plus one byte","input":"Review comments: \"/tmp/{pad}.json\" (tessera.changeset-review v1).","padding":{"unit":"x","count":32709}},
        {"name":"UTF-8 byte cap","input":"Review comments: \"/tmp/{pad}.json\" (tessera.changeset-review v1).","padding":{"unit":"é","count":16355}},
        {"name":"over size before trimming","input":"{pad}Review comments: \"/tmp/review.json\" (tessera.changeset-review v1).","padding":{"unit":" ","count":32768}}
    ]
    """#
}
