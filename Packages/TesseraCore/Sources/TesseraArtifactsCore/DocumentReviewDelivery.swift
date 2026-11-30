import Foundation

public struct DocumentReviewReadPlan: Codable, Equatable, Sendable {
    public var shell: String
    public var maximumOutputBytes: Int
}
public struct DocumentReviewLoadResult: Codable, Equatable, Sendable {
    /// found or none. Command/format failures throw; they never mean none.
    public var status: String
    public var saved: DocumentReviewSavedReview?
}

public enum DocumentReviewDelivery {
    public static let loadOutputBytes = DocumentReviewLimits.jsonBytes + 4096 + 32
    public static let snapshotOutputBytes = DocumentReviewLimits.sourceBytes + 5
    public static let snapshotName = "reviewed-source.bin"

    /// One physical login-shell line; stdin and status belong to the POSIX script.
    /// The sentinel preserves trailing newlines through command substitution.
    public static func portableCommand(_ script: String) throws -> String {
        guard !script.utf8.contains(0), script.utf8.count <= 49_152 else { throw ChangesetError.invalidArgument }
        let encoded = Data(script.utf8).base64EncodedString()
        let command = "/bin/sh -c 'tessera_review_script=$(printf %s \(encoded.isEmpty ? "\"\"" : encoded) | base64 -d && printf .) || exit; eval \"${tessera_review_script%.}\"'"
        guard command.utf8.count <= 65_536 else { throw ChangesetError.invalidArgument }
        return command
    }

    static func token(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 40 && s.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
    /// Fixed-width UTC milliseconds, sorted identically on both host platforms.
    /// Submillisecond instants are refused so a name never loses time precision.
    static func timestamp(_ value: String) throws -> String {
        try DocumentReviewCodec.validateTime(value)
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let date = f.date(from: value) ?? plain.date(from: value) else { throw ChangesetError.invalidArgument }
        if let dot = value.firstIndex(of: ".") {
            let digits = value[value.index(after: dot)...].prefix(while: { $0.isASCII && $0.isNumber })
            guard digits.dropFirst(3).allSatisfy({ $0 == "0" }) else { throw ChangesetError.invalidArgument }
        }
        let out = DateFormatter(); out.locale = Locale(identifier: "en_US_POSIX"); out.timeZone = TimeZone(secondsFromGMT: 0)
        out.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        let stamp = out.string(from: date)
        guard stamp.utf8.count == 19 else { throw ChangesetError.invalidArgument }; return stamp
    }
    /// The bundle directory a write creates, which also names its history JSON.
    public static func bundleName(_ document: DocumentReviewDocument, nonce: String) throws -> String {
        guard token(nonce) else { throw ChangesetError.invalidArgument }
        return "document-\(try DocumentReviewCodec.documentKey(document.document))-\(try timestamp(document.savedAt))-\(nonce)"
    }
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The agent's file in each bundle: this save's comments only. The
    /// pointer and receipt name it; the bundle's own JSON keeps the history.
    public static let outgoingName = "comments.json"

    /// One command and exact stdin; snapshot first, then the agent's file, the
    /// history JSON renamed last. An exclusively-created bundle owns every
    /// write/cleanup pathname.
    public static func write(_ document: DocumentReviewDocument, contents: Data, nonce: String,
                             saved: DocumentReviewSavedReview? = nil) throws -> ReviewWritePlan {
        try writePlan(document, contents: contents, nonce: nonce, saved: saved, fallbackDirectory: "/tmp")
    }

    /// Internal parameter confines shell simulations to an isolated scratch root.
    static func writePlan(_ document: DocumentReviewDocument, contents: Data, nonce: String,
                          saved: DocumentReviewSavedReview? = nil, fallbackDirectory: String) throws -> ReviewWritePlan {
        guard token(nonce) else { throw ChangesetError.invalidArgument }
        try DocumentReviewCodec.verifyContents(contents, document: document.document)
        let json = try document.json()
        let key = try DocumentReviewCodec.documentKey(document.document)
        if let saved {
            try validateSaved(saved)
            guard try DocumentReviewCodec.documentKey(saved.review.document) == key,
                  try DocumentReviewCodec.date(document.savedAt) > DocumentReviewCodec.date(saved.review.savedAt) else { throw ChangesetError.invalidArgument }
            let byID = Dictionary(uniqueKeysWithValues: document.comments.map { ($0.id, $0) })
            for old in saved.review.comments {
                guard let c = byID[old.id] else { throw ChangesetError.invalidArgument }
                // Kept as saved, or an unconfirmed earlier write's draft sent again now.
                let kept = c.firstSavedAt == old.firstSavedAt && c.recipient == old.recipient
                let resent = DocumentReviewCodec.isNew(c, in: document) && c.recipient == document.recipient
                guard kept || resent else { throw ChangesetError.invalidArgument }
            }
        }
        let sent = try DocumentReviewCodec.outgoing(document).json()
        let stem = try bundleName(document, nonce: nonce), filename = stem + ".json"
        let files = [(snapshotName, contents), (outgoingName, sent), (filename + ".part", json)]
        var shell = """
        (umask 077; LC_ALL=C; export LC_ALL
        \(ReviewDelivery.privateDirectoryShell)
        \(ReviewDelivery.userShell)
        review_fallback=\(quote(fallbackDirectory))
        review_tmp=${TMPDIR:-$review_fallback}; case "$review_tmp" in /*) ;; *) review_tmp=$review_fallback;; esac
        if [ ! -d "$review_tmp" ] || [ ! -w "$review_tmp" ]; then review_tmp=$review_fallback; fi
        review_dir="${review_tmp%/}/tessera-review-$review_uid"; review_root_ready "$review_dir" || exit
        review_lock_root="${review_fallback%/}/tessera-review-$review_uid"; review_root_ready "$review_lock_root" || exit
        \(lockShell)
        review_lock="$review_lock_root/.document-\(key).lock"
        review_parent=$(exec /bin/sh -c 'printf "%s\\n" "$PPID"') || exit 2
        review_parent_start=$(TZ=UTC0 ps -p "$review_parent" -o lstart= 2>/dev/null) || review_parent_start=
        review_ticket=$(mktemp "$review_lock.writer-XXXXXXXX") || exit 2
        review_bundle="$review_dir/\(stem)"
        (
        trap 'exit 2' 1 2 3 15
        review_pid=$(exec /bin/sh -c 'printf "%s\\n" "$PPID"') || exit 2
        review_started=$(TZ=UTC0 ps -p "$review_pid" -o lstart= 2>/dev/null) || review_started=
        # Publish immutable identities before scanning. The child eventually execs
        # the publishing rename; the parent owns cleanup. Either keeps this ticket live.
        printf '%s\\n' "$review_pid" "$review_started" "$review_parent" "$review_parent_start" > "$review_ticket" || exit 2
        ln "$review_ticket" "$review_ticket.active" || exit 2
        for review_peer in "$review_lock".writer-*.active; do
          [ "$review_peer" != "$review_ticket.active" ] && [ -e "$review_peer" ] || continue
          [ ! -L "$review_peer" ] && [ -f "$review_peer" ] && [ -O "$review_peer" ] || exit 2
          { IFS= read -r pid1 && IFS= read -r start1 && IFS= read -r pid2 && IFS= read -r start2; } < "$review_peer" || exit 2
          if review_other_live "$pid1" "$start1" || review_other_live "$pid2" "$start2"; then
            printf '%s\\n' 'document review save is locked' >&2; exit 2
          fi
        done
        if ! mkdir -m 700 -- "$review_lock"; then
          review_recover_lock || { printf '%s\\n' 'document review save is locked' >&2; exit 2; }
          mkdir -m 700 -- "$review_lock" || exit 2
        fi
        [ ! -L "$review_lock" ] && [ -d "$review_lock" ] && [ -O "$review_lock" ] || exit 2
        review_held_id=$(review_lock_stat %d:%i "$review_lock" %d:%i) || exit 2
        printf '%s\\n' "$review_held_id" >> "$review_ticket" || exit 2
        set -C
        review_created=$(date +%s) || exit 2
        printf '%s\\n%s\\n%s\\n' "$review_pid" "$review_started" "$review_created" > "$review_lock/holder" || exit 2
        """
        shell += "\n" + scanShell(key: key)
        shell += "\n[ \"$review_best\" = \(quote(saved?.bundlePath ?? "")) ] || exit 3;\n"
        shell += "mkdir -m 700 -- \"$review_bundle\" || exit 2; printf 'owned\\n' >> \"$review_ticket\" || exit 2;\n"
        var stdin = Data()
        for (name, bytes) in files {
            stdin.append(Data(bytes.base64EncodedString().utf8)); stdin.append(10)
            shell += "IFS= read -r review_data || exit; printf '%s' \"$review_data\" | base64 -d > \"$review_bundle/\(name)\" || exit; [ \"$(wc -c < \"$review_bundle/\(name)\")\" -eq \(bytes.count) ] || exit 2; "
        }
        let cleanup = (files.map { "\"$review_bundle/\($0.0)\"" } + ["\"$review_bundle/\(filename)\""]).joined(separator: " ")
        shell += """

        exec mv -- "$review_bundle/\(filename).part" "$review_bundle/\(filename)"
        )
        review_status=$?; review_held_id=; review_owned=
        { IFS= read -r review_field && IFS= read -r review_field && IFS= read -r review_field && IFS= read -r review_field &&
          IFS= read -r review_held_id && IFS= read -r review_owned; } < "$review_ticket"
        if [ "$review_status" != 0 ] && [ "$review_owned" = owned ]; then
          rm -f -- \(cleanup); rmdir -- "$review_bundle"
        fi
        if [ -n "$review_held_id" ] && [ "$(review_lock_stat %d:%i "$review_lock" %d:%i)" = "$review_held_id" ]; then
          review_remove_lock "$review_lock"
        fi
        rm -f -- "$review_ticket.active" "$review_ticket"
        [ "$review_status" = 0 ] || exit "$review_status"
        printf '%s\\0' "$review_bundle/\(outgoingName)")
        """
        _ = try portableCommand(shell)
        return .init(shell: shell, filename: outgoingName, pointerPrefix: "Review comments: ", stdin: stdin)
    }

    private static let lockShell = """
    review_lock_stat() {
      stat -c "$1" -- "$2" 2>/dev/null || stat -f "$3" "$2" 2>/dev/null
    }
    review_remove_lock() {
      [ ! -L "$1" ] && [ -d "$1" ] && [ -O "$1" ] || return 2
      if [ -e "$1/holder" ] || [ -L "$1/holder" ]; then
        [ ! -L "$1/holder" ] && [ -f "$1/holder" ] && [ -O "$1/holder" ] || return 2
        rm -f -- "$1/holder" || return
      fi
      rmdir -- "$1"
    }
    review_process_stale() {
      kill -0 "$1" 2>/dev/null || return 0
      [ -n "$2" ] || return 1
      review_current_start=$(TZ=UTC0 ps -p "$1" -o lstart= 2>/dev/null) || return 1
      [ -n "$review_current_start" ] && [ "$review_current_start" != "$2" ]
    }
    review_other_live() {
      case "$1" in ''|0|*[!0-9]*) return 0;; esac
      [ "$1" != "$review_pid" ] && [ "$1" != "$review_parent" ] && ! review_process_stale "$1" "$2"
    }
    review_lock_stale() {
      [ ! -L "$1" ] && [ -d "$1" ] && [ -O "$1" ] || return 2
      review_holder="$1/holder"; review_holder_valid=0; review_holder_pid=; review_holder_start=
      if [ ! -L "$review_holder" ] && [ -f "$review_holder" ] && [ -O "$review_holder" ] && [ -r "$review_holder" ]; then
        { IFS= read -r review_holder_pid && IFS= read -r review_holder_start && IFS= read -r review_holder_created; } < "$review_holder" && review_holder_valid=1
      elif [ -e "$review_holder" ] || [ -L "$review_holder" ]; then
        [ ! -L "$review_holder" ] && [ -f "$review_holder" ] && [ -O "$review_holder" ] || return 2
      fi
      case "$review_holder_pid" in ''|0|*[!0-9]*) review_holder_valid=0;; esac
      if [ "$review_holder_valid" = 1 ]; then
        review_process_stale "$review_holder_pid" "$review_holder_start"; return
      fi
      review_mtime=$(review_lock_stat %Y "$1" %m) || return 1
      review_now=$(date +%s) || return 1
      case "$review_mtime:$review_now" in *[!0-9:]*|:*|*:) return 1;; esac
      [ "$review_now" -ge "$review_mtime" ] && [ "$((review_now - review_mtime))" -ge 120 ]
    }
    review_recover_lock() {
      [ ! -L "$review_lock" ] && [ -d "$review_lock" ] && [ -O "$review_lock" ] || return 2
      review_lock_id=$(review_lock_stat %d:%i "$review_lock" %d:%i) || return 2
      review_lock_stale "$review_lock" || return 2
      review_quarantine=$(mktemp -d "$review_lock_root/.reap-XXXXXXXX") || return 2
      [ ! -L "$review_quarantine" ] && [ -d "$review_quarantine" ] && [ -O "$review_quarantine" ] || return 2
      if [ ! -L "$review_lock" ] && [ -d "$review_lock" ] && [ -O "$review_lock" ] &&
         [ "$(review_lock_stat %d:%i "$review_lock" %d:%i)" = "$review_lock_id" ] &&
         mv -- "$review_lock" "$review_quarantine/lock"; then
        [ "$(review_lock_stat %d:%i "$review_quarantine/lock" %d:%i)" = "$review_lock_id" ] &&
          review_lock_stale "$review_quarantine/lock" || return 2
        review_remove_lock "$review_quarantine/lock" || return 2
      else
        rmdir -- "$review_quarantine"; return 2
      fi
      rmdir -- "$review_quarantine"
    }
    """

    /// Enumeration never opens another document's files. JSON/snapshot reads
    /// are delayed until a single newest structurally complete bundle is chosen.
    private static func scanShell(key: String) -> String {
        let prefix = "document-\(key)-"
        return """
        review_best=; review_name=
        for review_root in "${review_tmp%/}/tessera-review-$review_uid" "${review_fallback%/}/tessera-review-$review_uid" "${review_tmp%/}/tessera-review" "${review_fallback%/}/tessera-review"; do
          [ ! -L "$review_root" ] && [ -d "$review_root" ] && [ -O "$review_root" ] || continue
          (cd "$review_root" && ls -f -- . > /dev/null) || exit 2
          for review_candidate in "$review_root"/\(prefix)*; do
            [ ! -L "$review_candidate" ] && [ -d "$review_candidate" ] && [ -O "$review_candidate" ] || continue
            review_stem=${review_candidate##*/}; review_tail=${review_stem#\(prefix)}
            review_stamp=${review_tail%%-*}; review_nonce=${review_tail#*-}
            case "$review_stamp" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]Z) ;; *) continue;; esac
            case "$review_nonce" in ''|*[!A-Za-z0-9_-]*) continue;; esac
            [ "${#review_nonce}" -le 40 ] || continue
            review_json="$review_candidate/$review_stem.json"; review_source="$review_candidate/\(snapshotName)"
            [ ! -L "$review_json" ] && [ -f "$review_json" ] && [ -O "$review_json" ] && [ ! -L "$review_source" ] && [ -f "$review_source" ] && [ -O "$review_source" ] || continue
            if [ -z "$review_best" ] || [ "$review_stem" \\> "$review_name" ]; then review_best=$review_candidate; review_name=$review_stem; fi
          done
        done
        """
    }
    /// Read only this document's glob. Mode bits are not an eligibility filter;
    /// an actual access/IO failure is distinct from a successful empty lookup.
    public static func load(document: ReviewDocumentIdentity) throws -> DocumentReviewReadPlan {
        let key = try DocumentReviewCodec.documentKey(document)
        let shell = """
        (LC_ALL=C; export LC_ALL; review_fallback='/tmp'; review_tmp=${TMPDIR:-$review_fallback}; case "$review_tmp" in /*) ;; *) review_tmp=$review_fallback;; esac
        \(ReviewDelivery.userShell)
        \(scanShell(key: key))
        if [ -z "$review_best" ]; then printf 'TDR1\\0none\\0'; else
          [ "${#review_best}" -le 4096 ] || exit 2
          review_json="$review_best/$review_name.json"; review_source="$review_best/\(snapshotName)"
          review_size=$(wc -c < "$review_json") || exit
          review_source_size=$(wc -c < "$review_source") || exit
          [ "$review_size" -le \(DocumentReviewLimits.jsonBytes) ] && [ "$review_source_size" -le \(DocumentReviewLimits.sourceBytes) ] || exit 2
          printf 'TDR1\\0found\\0%s\\0' "$review_best" || exit
          head -c \(DocumentReviewLimits.jsonBytes + 1) "$review_json" || exit
        fi)
        """
        return .init(shell: shell, maximumOutputBytes: loadOutputBytes)
    }

    static func validateSaved(_ saved: DocumentReviewSavedReview) throws {
        _ = try saved.review.json()
        let path = saved.bundlePath
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw ChangesetError.invalidArgument }
        guard let slash = path.lastIndex(of: "/") else { throw ChangesetError.invalidArgument }
        let root = path[..<slash], stem = String(path[path.index(after: slash)...])
        let prefix = "document-\(try DocumentReviewCodec.documentKey(saved.review.document))-\(try timestamp(saved.review.savedAt))-"
        let directory = root.split(separator: "/").last ?? ""
        let uid = directory.dropFirst("tessera-review-".count)
        let validRoot = directory == "tessera-review" ||
            (directory.hasPrefix("tessera-review-") && !uid.isEmpty && uid.utf8.allSatisfy { (48...57).contains($0) })
        guard validRoot, stem.hasPrefix(prefix), token(String(stem.dropFirst(prefix.count))) else { throw ChangesetError.invalidArgument }
    }
    public static func decodeLoad(stdout: Data, exitCode: Int, document: ReviewDocumentIdentity) throws -> DocumentReviewLoadResult {
        try DocumentReviewCodec.validateIdentity(document)
        guard exitCode == 0, stdout.count <= loadOutputBytes else { throw ChangesetError.invalidArgument }
        if stdout == Data("TDR1\0none\0".utf8) { return .init(status: "none", saved: nil) }
        let prefix = Data("TDR1\0found\0".utf8)
        guard stdout.starts(with: prefix), let end = stdout.dropFirst(prefix.count).firstIndex(of: 0),
              let path = String(data: stdout[prefix.count..<end], encoding: .utf8) else { throw ChangesetError.invalidArgument }
        let review = try DocumentReviewCodec.decodeDocument(Data(stdout[stdout.index(after: end)...]))
        guard review.document.path?.bytes == document.path?.bytes, review.document.address == document.address else { throw ChangesetError.invalidArgument }
        let saved = DocumentReviewSavedReview(review: review, bundlePath: path)
        try validateSaved(saved)
        return .init(status: "found", saved: saved)
    }
    /// Called only when the user opens changes-since-review. No source bytes
    /// are read by the app during ordinary load/reopen.
    public static func snapshot(_ saved: DocumentReviewSavedReview) throws -> DocumentReviewReadPlan {
        try validateSaved(saved)
        let path = saved.bundlePath, root = String(path[..<path.lastIndex(of: "/")!])
        let file = path + "/" + snapshotName
        let shell = """
        (review_root=\(quote(root)); review_bundle=\(quote(path)); review_source=\(quote(file))
        [ ! -L "$review_root" ] && [ -d "$review_root" ] && [ -O "$review_root" ] && [ ! -L "$review_bundle" ] && [ -d "$review_bundle" ] && [ -O "$review_bundle" ] && [ ! -L "$review_source" ] && [ -f "$review_source" ] && [ -O "$review_source" ] || exit 2
        review_size=$(wc -c < "$review_source") || exit
        [ "$review_size" -le \(DocumentReviewLimits.sourceBytes) ] || exit 2
        printf 'TDS1\\0' || exit
        head -c \(DocumentReviewLimits.sourceBytes) "$review_source")
        """
        return .init(shell: shell, maximumOutputBytes: snapshotOutputBytes)
    }
    public static func decodeSnapshot(stdout: Data, exitCode: Int, saved: DocumentReviewSavedReview) throws -> Data {
        try validateSaved(saved)
        let prefix = Data("TDS1\0".utf8)
        guard exitCode == 0, stdout.count <= snapshotOutputBytes, stdout.starts(with: prefix) else { throw ChangesetError.invalidArgument }
        let bytes = Data(stdout.dropFirst(prefix.count))
        try DocumentReviewCodec.verifyContents(bytes, document: saved.review.document)
        return bytes
    }
    public static func receipt(stdout: Data, exitCode: Int, filename: String) throws -> String {
        guard exitCode == 0, stdout.count <= 4096, stdout.last == 0,
              !stdout.dropLast().contains(0), let path = String(data: stdout.dropLast(), encoding: .utf8),
              path.hasPrefix("/"), !filename.isEmpty, filename.utf8.count <= 192, filename.first != ".", filename.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,95,46].contains($0) }), path.hasSuffix("/" + filename) else { throw ChangesetError.invalidArgument }
        return path
    }
    public static func pointer(path: String) throws -> String {
        guard path.utf8.count <= 4096 else { throw ChangesetError.invalidArgument }
        return try ReviewDelivery.pointer(path: path, kind: "tessera.document-review")
    }
}
