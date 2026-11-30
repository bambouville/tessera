import Foundation

/// Delivers a shell launch through an interactive PTY without overflowing its
/// input queue. Darwin's TTYHOG/MAX_INPUT is about 1 KiB: bash can change tty
/// modes between lines while typeahead is still queued. Bounding individual
/// lines alone does not bound that queue. Each <=1000-byte write (including
/// Enter and quoting) waits for the preceding write to execute and acknowledge.
/// This is unnecessary for an SSH exec-channel command, even with a PTY.
public struct TypedLaunchSequencer: Sendable {
    public static let maximumChunkBytes = 1000

    /// The final chunk evaluates the assembled launch and clears it if the
    /// shell survives. The first assignment replaces any abandoned accumulator.
    /// Short launches retain their original bytes, with no shell wrapper.
    public let chunks: [[UInt8]]
    public var first: [UInt8] { chunks[0] }
    /// Complete means every chunk has been released for sending, not that tmux
    /// has attached. The launch watchdog must still wait for control mode.
    public var isComplete: Bool { nextChunkIndex == chunks.count }
    /// No write after the first has been released: the shell may never have
    /// read the first one (a login shell still starting can flush it).
    public var isAwaitingFirstAcknowledgment: Bool { !isComplete && nextChunkIndex == 1 }

    /// Every acknowledgment carries this per-attempt token, so a prompt
    /// (PS2), MOTD, or an earlier attempt's late marker cannot release a write.
    public let nonce: String
    private let text: String
    private let staged: Bool
    private var nextChunkIndex = 1
    private var tail: [UInt8] = []

    /// `staged` sends even a short launch as an acknowledged assignment
    /// followed by its evaluation. Use it when the launch runs code whose
    /// duration the app cannot bound (a user startup snippet): only an
    /// acknowledgment proves the shell read the launch, so a retry is never
    /// typed into a snippet that is still running, or into tmux after it.
    public init(text: String, staged: Bool = false, nonce: String = TypedLaunchSequencer.randomNonce()) {
        self.text = text
        self.staged = staged
        // The nonce is typed as a bare shell word; keep only safe characters.
        let safe = String(String.UnicodeScalarView(nonce.unicodeScalars.filter {
            (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value)
        }))
        self.nonce = safe.isEmpty ? Self.randomNonce() : safe
        let original = Array(text.utf8)
        // Terminal-active bytes would drive readline/ZLE or the tty however
        // short the launch is, so they always take the encoded path.
        let terminalActive = original.contains { $0 == 0 || $0 == 127 || ($0 < 32 && $0 != 10) }
        guard !original.isEmpty, staged || terminalActive || original.count > Self.maximumChunkBytes else {
            chunks = [original]
            return
        }

        // Work in Unicode scalars, not Characters or raw bytes: a long line
        // may split between combining scalars, but never within a UTF-8 scalar.
        let scalars = Array(text.unicodeScalars)
        let markerPrefix = Array("__TESSERA_LAUNCH_".unicodeScalars)
        let encoded = scalars.indices.map { index -> String in
            let scalar = scalars[index]
            // A user prologue may itself mention our marker. Prevent even that
            // literal source text from appearing in the typed command's echo.
            if scalar.value == 95, scalars[index...].starts(with: markerPrefix) {
                return Self.printfByte(95)
            }
            switch scalar.value {
            case 39: return "'\\''"
            // Keep history expansion out of the typed wrapper even when a
            // user-supplied prologue contains a bang. printf restores its byte.
            case 33: return Self.printfByte(33)
            // A shell variable cannot hold NUL.
            case 0: return ""
            // Literal newlines are quoted continuation lines. Every other
            // control byte (Tab, Escape, Backspace, CR, DEL...) would drive
            // readline/ZLE or the tty line discipline instead of being stored.
            case 10: return "\n"
            case 1..<32, 127: return Self.printfByte(UInt8(scalar.value))
            default: return String(scalar)
            }
        }
        var result: [[UInt8]] = []
        var start = 0
        while start < scalars.count {
            let prefix = result.isEmpty ? "tessera_launch_s=" : "tessera_launch_s=$tessera_launch_s"
            // Octal underscores and a separate nonce argument ensure the tty
            // echo cannot contain the assembled acknowledgment.
            let suffix = "; printf '\\137\\137TESSERA_LAUNCH_%s_%s\\137\\137\\n' \(self.nonce) \(result.count)\n"
            let room = Self.maximumChunkBytes - prefix.utf8.count - suffix.utf8.count - 2
            var end = start
            var bytes = 0
            var lineEnd: Int?
            while end < scalars.count, bytes + encoded[end].utf8.count <= room {
                bytes += encoded[end].utf8.count
                if scalars[end].value == 10 { lineEnd = end + 1 }
                end += 1
            }
            // Prefer whole lines, unless the first line itself exceeds room.
            if end < scalars.count, let lineEnd { end = lineEnd }
            let piece = encoded[start..<end].joined()
            result.append(Array((prefix + "'" + piece + "'" + suffix).utf8))
            start = end
        }
        result.append(Array("eval \"$tessera_launch_s\"; unset tessera_launch_s\n".utf8))
        chunks = result
    }

    /// The same launch under a fresh nonce, from its first write. Late
    /// acknowledgments from this attempt can never release the new one's writes.
    public func restarted() -> TypedLaunchSequencer {
        TypedLaunchSequencer(text: text, staged: staged)
    }

    public static func randomNonce() -> String {
        String(UInt64.random(in: 0...UInt64.max), radix: 16)
    }

    public static func acknowledgment(nonce: String, index: Int) -> String {
        "__TESSERA_LAUNCH_\(nonce)_\(index)__"
    }

    /// Close the single quote, insert one byte through printf's octal escape
    /// (command substitution keeps any byte but NUL and trailing newlines),
    /// then reopen the quote.
    private static func printfByte(_ byte: UInt8) -> String {
        let octal = String(byte, radix: 8)
        return "'\"$(printf '\\" + String(repeating: "0", count: 3 - octal.count) + octal + "')\"'"
    }

    /// Only the next expected acknowledgment releases a chunk. Keep at most
    /// one marker's boundary tail; discard all input on advancement so neither
    /// duplicates nor future indices in the same read can release later writes.
    public mutating func feed(_ output: [UInt8]) -> [UInt8]? {
        guard !isComplete else { return nil }
        let needle = Array(Self.acknowledgment(nonce: nonce, index: nextChunkIndex - 1).utf8)
        let bytes = tail + output
        if bytes.count >= needle.count {
            for offset in 0...(bytes.count - needle.count) {
                if bytes[offset..<(offset + needle.count)].elementsEqual(needle) {
                    tail.removeAll(keepingCapacity: true)
                    let next = chunks[nextChunkIndex]
                    nextChunkIndex += 1
                    return next
                }
            }
        }
        tail = Array(bytes.suffix(needle.count - 1))
        return nil
    }
}

/// The exec child owns the private file until the login shell claims it.
public struct TmuxLaunchUpload: Sendable {
    public let payload: [UInt8]
    private let nonce = TypedLaunchSequencer.randomNonce()
    private var directory: String { ".tessera-launch-\(nonce)" }
    public var readyMarker: Data { Data(("\0ready-" + nonce + "\0").utf8) }

    public static func isNeeded(for text: String) -> Bool { text.utf8.count > TypedLaunchSequencer.maximumChunkBytes }

    public init(text: String) {
        payload = text.utf8.filter { $0 != 0 }
    }

    public var command: String { stagingCommand(claimSeconds: 60) }

    func stagingCommand(claimSeconds: Int) -> String {
        // Keep the receipt out of a wrapper's echo of SSH_ORIGINAL_COMMAND.
        let script = "PATH=/usr/bin:/bin; export PATH; cd -P \"$HOME\" || exit 1; umask 077; mkdir \(directory) || exit 1; "
            + "trap 'rm -f \(directory)/script; rmdir \(directory)' 0; trap 'exit 1' HUP INT TERM; "
            + "printf '\\000ready-%s\\000' \(nonce); head -c \(payload.count) > \(directory)/script && [ \"$(wc -c < \(directory)/script)\" -eq \(payload.count) ] || exit 1; "
            + "printf '\\000%s\\000%s\\000' \(nonce) \"$PWD/\(directory)/script\" || exit 1; "
            // sshd can leave the command running after CHANNEL_CLOSE. Release the
            // session slot on claim, or clean up an unclaimed upload at the deadline.
            + "left=\(claimSeconds); while [ -f \(directory)/script ] && [ \"$left\" -gt 0 ]; do sleep 1; left=$((left-1)); done"
        return "exec /bin/sh -c " + AutoTmuxCommands.singleQuoted(script)
    }

    public func handoff(from output: Data) -> TypedLaunchSequencer? {
        let marker = Data(("\0" + nonce + "\0").utf8)
        guard let start = output.range(of: marker)?.upperBound,
              let end = output[start...].firstIndex(of: 0),
              let path = String(data: output[start..<end], encoding: .utf8),
              path.hasPrefix("/"), path.hasSuffix("/\(directory)/script") else { return nil }
        // The login shell may have changed HOME or PATH. Read and unlink the
        // exact uploaded file before running even a slow or interactive snippet.
        let file = AutoTmuxCommands.singleQuoted(path)
        let claim = "tessera_launch_f=\(file); tessera_launch_s=$(command -p cat \"$tessera_launch_f\")"
            + " && command -p rm -f \"$tessera_launch_f\" && eval \"$tessera_launch_s\"; unset tessera_launch_f\n"
        return TypedLaunchSequencer(text: claim, staged: true)
    }
}
