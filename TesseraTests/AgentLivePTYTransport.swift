import Foundation

/// Acknowledgement is sent as two words so terminal echo cannot satisfy a wait.
enum AgentLivePTYTransport {
    static let maximumLineBytes = 1000
    static let maximumUploadCommandBytes = 512
    enum Failure: Error { case invalidBase64, lineTooLong(Int) }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func line(command: String, seconds: Int, token: String) throws -> String {
        let middle = token.index(token.startIndex, offsetBy: token.count / 2)
        let line = "timeout -k 2 \(seconds) sh -c \(quote(command)); _tessera_rc=$?; "
            + "printf '%s%s=%s\\n' \(quote(String(token[..<middle]))) \(quote(String(token[middle...]))) \"$_tessera_rc\"\n"
        guard line.utf8.count <= maximumLineBytes, !command.contains("\n"), !command.contains("\r") else {
            throw Failure.lineTooLong(line.utf8.count)
        }
        return line
    }

    static func uploadCommands(base64: String, destination: String) throws -> [String] {
        guard base64.utf8.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || byte == 43 || byte == 47 || byte == 61
        }), Data(base64Encoded: base64) != nil else { throw Failure.invalidBase64 }
        let path = quote(destination + ".b64")
        let overhead = "printf %s '' >> \(path)".utf8.count
        let size = min(384, (maximumUploadCommandBytes - overhead) / 4 * 4)
        guard size >= 4 else { throw Failure.lineTooLong(overhead) }
        var commands = [": > \(path)"]
        var offset = base64.startIndex
        while offset < base64.endIndex {
            let end = base64.index(offset, offsetBy: size, limitedBy: base64.endIndex) ?? base64.endIndex
            commands.append("printf %s '\(base64[offset..<end])' >> \(path)")
            offset = end
        }
        commands.append("base64 -d < \(path) > \(quote(destination)) && rm -- \(path)")
        return commands
    }

    static func exitStatus(in output: String, token: String) -> Int? {
        let pattern = NSRegularExpression.escapedPattern(for: token) + "=([0-9]+)\r?\n"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output) else { return nil }
        return Int(output[range])
    }

    static func continuationPrompt(_ output: String) -> Bool {
        let clean = output.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        return clean.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last == ">"
    }
}
