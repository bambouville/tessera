import Foundation

public struct ReviewCommandRequest: Codable, Equatable, Sendable {
    /// locate, worktrees, status, numstat, diff, untrackedDiff, content, comparisonContent,
    /// branches, defaultBranch, mergeBase, commitCount, fingerprint,
    /// fingerprints, pollStamp, untrackedNumstats, diffs.
    public var operation: String
    public var directory: ReviewBytes
    public var path: ReviewBytes?
    public var originalPath: ReviewBytes?
    /// Batches are nonempty and bounded by ChangesetCommands.maximumPaths.
    public var paths: [ReviewBytes]?
    /// Aligned with paths; nil entries mean no rename source for that path.
    public var originalPaths: [ReviewBytes?]?
    /// Use resolved object IDs for comparisons/content to pin a refresh snapshot.
    public var revision: String?
    public var base: String?
    public var context: Int?
    public var maximumBytes: Int?
    public var checked: Bool?
    /// Byte offset in the deterministic patch, not in its framed wire output.
    public var offset: Int?
    /// Supply the prior page metadata checksum when resuming.
    public var prefixChecksum: UInt32?
    public var side: ReviewSide?
    public init(operation: String, directory: ReviewBytes) {
        self.operation = operation; self.directory = directory
    }
}
public struct ReviewHostCommand: Codable, Equatable, Sendable {
    public var shell: String
    public var maximumBytes: Int
    public var maximumWireBytes: Int
    public var readOnly: Bool
}
/// Raw single-fingerprint output, before ReviewRefreshPolicy makes a signature.
public struct ReviewPathFingerprint: Codable, Equatable, Sendable {
    public var path: ReviewBytes
    public var bytes: Data
    public init(path: ReviewBytes, bytes: Data) { self.path = path; self.bytes = bytes }
}
public struct ReviewCommandOutput: Codable, Equatable, Sendable {
    public var bytes: Data
    public var capped: Bool
    public var exitCode: Int?
    public var complete: Bool { !capped && exitCode == 0 }
}

/// Decoded page and optimistic snapshot evidence. Oversized evidence is framed
/// with a reserved marker and validates as unverifiable for full-probe fallback.
public struct ReviewCheckedDiff: Codable, Equatable, Sendable {
    public var mode: String
    public var offset: Int
    public var head: String?
    public var headAfter: String?
    public var before: Data
    public var after: Data
    public var originalBefore: Data?
    public var originalAfter: Data?
    public var statusBefore: Data
    public var statusAfter: Data
    public var patch: Data
    public var patchCapped: Bool
    /// First hunk boundary at/after the end of the requested byte window.
    public var nextHunkOffset: Int?
    /// Adler-32 of patch bytes [0, offset), captured while draining the producer.
    public var prefixChecksum: UInt32? = nil
}
/// One record-list page (status --porcelain=v2 -z or numstat -z) and evidence
/// for the whole output it came from.
public struct ReviewListPage: Codable, Equatable, Sendable {
    public var operation: String
    public var offset: Int
    public var totalBytes: Int
    /// Entries in the whole output, counted on the host while draining it
    /// for the first page (offset 0) only.
    public var totalEntries: Int?
    /// Adler-32 of output bytes [0, offset); 1 for the first page.
    public var prefixChecksum: UInt32
    public var bytes: Data
    public var final: Bool { offset + bytes.count >= totalBytes }
    public init(operation: String, offset: Int, totalBytes: Int, totalEntries: Int?, prefixChecksum: UInt32, bytes: Data) {
        self.operation = operation; self.offset = offset; self.totalBytes = totalBytes
        self.totalEntries = totalEntries; self.prefixChecksum = prefixChecksum; self.bytes = bytes
    }
}

/// Joins list pages on whole-record boundaries, up to a hard entry cap.
/// Request each page at `nextOffset`. When an earlier page changed on the host
/// (prefix checksum mismatch), the assembly starts over from offset 0.
public struct ReviewListAssembly: Codable, Equatable, Sendable {
    public let operation: String
    public let maximumEntries: Int
    /// Whole records consumed so far, ready for the status/numstat parsers.
    public private(set) var bytes = Data()
    public private(set) var nextOffset = 0
    public private(set) var checksum: UInt32 = 1
    public private(set) var entries = 0
    public private(set) var totalEntries = 0
    public private(set) var complete = false
    public private(set) var restarts = 0
    /// Entries past the cap, honest only once complete.
    public var omittedEntries: Int { complete ? max(0, totalEntries - entries) : 0 }
    public enum Step: String, Codable, Equatable, Sendable { case next, restarted, done }
    public init(operation: String, maximumEntries: Int) throws {
        guard ["status", "numstat", "worktrees"].contains(operation), maximumEntries > 0 else { throw ChangesetError.invalidArgument }
        self.operation = operation; self.maximumEntries = maximumEntries
    }
    public mutating func append(_ page: ReviewListPage) throws -> Step {
        guard !complete, page.operation == operation, page.offset == nextOffset else { throw ChangesetError.invalidArgument }
        guard page.prefixChecksum == checksum, page.totalBytes >= nextOffset else {
            let count = restarts + 1
            self = try Self(operation: operation, maximumEntries: maximumEntries); restarts = count
            return .restarted
        }
        let scan = ChangesetParsers.listRecords(page.bytes, operation: operation, maximumEntries: maximumEntries - entries)
        let capped = entries + scan.entries >= maximumEntries
        // A final page ends on a record boundary; any other page must make progress.
        guard capped || (page.final ? scan.consumed == page.bytes.count : scan.consumed > 0) else { throw ChangesetError.malformedOutput }
        let consumed = Data(page.bytes.prefix(scan.consumed))
        bytes.append(consumed)
        checksum = ChangesetParsers.prefixChecksumValue(consumed, startingAt: checksum)
        nextOffset += scan.consumed; entries += scan.entries; totalEntries = max(page.totalEntries ?? totalEntries, entries)
        if capped || (page.final && nextOffset == page.totalBytes) { complete = true; return .done }
        return .next
    }
}
public enum ReviewCheckedValidation: String, Codable, Sendable {
    case accepted, changed, unverifiable
}

/// POSIX shell commands for the apps' existing SSH exec channel, on every
/// transport. No Agent Host dependency and no index refresh/writes. stdout is
/// binary; collect stderr separately. Never use FileBridge's lossy String path.
public enum ChangesetCommands {
    public static let defaultMaximumBytes = 65_536
    public static let maximumBytes = 98_304 // one JSON/base64 operation fits ABI v1
    public static let maximumPaths = 32
    /// Fingerprint and untracked-numstat batches may carry more paths when a
    /// caller opts in (`build(_:batchPaths:)`); the command-size bound still
    /// splits them. `build(_:)` (the ABI v1 contract) and diff batches keep
    /// maximumPaths.
    public static let maximumBatchPaths = 256
    /// Hard cap on listed change-set entries (status records). Larger trees
    /// list the first entries and say how many more were not shown.
    public static let maximumListedEntries = 10_000
    /// An untracked file larger than this lists and diffs as binary (Git's own
    /// core.bigFileThreshold rule), so it is never prefetched or paged. Its
    /// patch is the whole file, and every checked page drains the whole patch
    /// through od/awk on the host: a 27 MB page with embedded base64 video
    /// took 7 s per page on an M-series Mac and was read more than once, so the
    /// change set seemed to load forever (device report 2026-11-29).
    public static let untrackedDiffBytes = 4 * 1024 * 1024
    public static func batchLimit(_ operation: String) -> Int { operation == "diffs" ? maximumPaths : maximumBatchPaths }
    // SSH passes this as one shell -c argument. Stay below Linux MAX_ARG_STRLEN
    // (128 KiB including NUL) and OpenSSH's channel packet limit.
    public static let maximumCommandBytes = 120 * 1024
    private static let evidenceOverflow = Data("TESSERA_EVIDENCE_OVERFLOW\n".utf8)
    /// A list page: drain the producer through od/awk, print the hex window
    /// [skip, skip+limit), and report total bytes, producer status, the number
    /// of entries in the WHOLE output (first page only; later pages skip whole
    /// od rows outside their window and report -1), and Adler-32 of bytes
    /// [0, skip). Entry
    /// counting follows the -z record grammar: status v2 "#" headers are not
    /// entries and a "2" (rename) record owns the next record; numstat's empty
    /// third field (a rename) owns the next two. A blank record ends a
    /// worktree. The four trailer bytes carry
    /// producer status through POSIX pipelines without pipefail.
    private static let listCapture = #"review_list_capture() { review_skip=$1; review_limit=$2; review_kind=$3; shift 3; { "$@"; review_code=$?; printf '\000%03d' "$review_code"; } | od -An -v -tu1 | awk -v skip="$review_skip" -v limit="$review_limit" -v kind="$review_kind" 'function byte(b) { if (n < skip) { s1+=b; s2+=s1 } else if (n < skip+limit) printf "%02x", b; if (count && kind=="w") { if (b==0 && prev==0) e++; prev=b } else if (count) { if (fresh) { fresh=0; tabs=0; plain=0; if (pend>0) { first=-1; pend-- } else first=b } if (b==0) { if (kind=="s") { if (first==50) pend=1 } else if (first>0 && tabs==2 && !plain) pend=2; if (first>0 && (kind!="s" || first!=35)) e++; fresh=1 } else if (kind=="n" && first>0) { if (tabs<2) { if (b==9) tabs++ } else plain=1 } } n++ } BEGIN { count=(skip==0); fresh=1; s1=1; s2=0; n=0; e=0; k=0 } { if(!count && n+NF<=skip) { for(i=1;i<=NF;i++) { if(k>=4) { b=q[k%4]; s1+=b; s2+=s1; n++ } q[k%4]=$i; k++ } } else if(!count && n>=skip+limit && NF>=4) { n+=NF; k+=NF; q[k%4]=$(NF-3); q[(k+1)%4]=$(NF-2); q[(k+2)%4]=$(NF-1); q[(k+3)%4]=$NF } else { for(i=1;i<=NF;i++) { if(k>=4) byte(q[k%4]); q[k%4]=$i; k++ } } s1%=65521; s2%=65521 } END { if(k<4 || q[k%4]!=0) exit 2; code=q[(k+1)%4]*100+q[(k+2)%4]*10+q[(k+3)%4]-5328; printf "\n%d %d %d %.0f\n", n, code, (count ? e : -1), s2*65536+s1 }'; }; "#
    private static let footer = Data("\nTESSERA_CHANGESET_EXIT:".utf8)
    public static func quote(_ value: String) throws -> String {
        guard !value.utf8.contains(0) else { throw ChangesetError.invalidArgument }
        return "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
    /// A shell variable preserves invalid UTF-8 and trailing LF in a filename.
    private static func assign(_ name: String, _ value: ReviewBytes) throws -> String {
        guard !value.bytes.contains(0) else { throw ChangesetError.invalidArgument }
        let octal = value.bytes.map { String(format: "\\%03o", Int($0)) }.joined()
        return "\(name)=$(printf '\(octal)'; printf .); \(name)=${\(name)%.}; "
    }
    /// Batches carry at most maximumPaths (the ABI v1 contract).
    public static func build(_ request: ReviewCommandRequest) throws -> ReviewHostCommand {
        try build(request, batchPaths: maximumPaths)
    }
    /// `batchPaths` raises the batch bound up to batchLimit(operation) for a
    /// caller that chunks large trees (fingerprints, untrackedNumstats).
    public static func build(_ request: ReviewCommandRequest, batchPaths: Int) throws -> ReviewHostCommand {
        let cap = request.maximumBytes ?? defaultMaximumBytes
        guard (1...maximumBytes).contains(cap), request.directory.bytes.first == 47, request.directory.bytes.count <= 4096 else { throw ChangesetError.invalidArgument }
        // status/numstat/worktrees accept an explicit offset: record lists page within
        // the per-operation byte cap (see decodeListPage/ReviewListAssembly).
        let listPaged = request.offset != nil && ["status", "numstat", "worktrees"].contains(request.operation)
        guard !listPaged || (request.checked != true && request.path == nil && request.originalPath == nil &&
                             (request.operation == "numstat" || (request.base == nil && request.revision == nil))) else { throw ChangesetError.invalidArgument }
        let paged = !listPaged && (request.checked == true || request.offset != nil)
        guard request.offset.map({ (0...1_000_000_000).contains($0) }) ?? true,
              !paged || ["diff", "untrackedDiff"].contains(request.operation),
              !paged || request.path != nil,
              !paged || request.operation != "untrackedDiff" || (request.base == nil && request.revision == nil && request.originalPath == nil) else { throw ChangesetError.invalidArgument }
        var prefix = try assign("review_dir", request.directory)
        // Prevent repository environment inherited by a login shell from changing
        // which tree is reviewed. Disable pagers, external helpers, fsmonitor,
        // replace refs and lazy object fetching (partial clones must fail offline).
        prefix += "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_EXTERNAL_DIFF GIT_DIFF_OPTS GIT_CONFIG GIT_EXEC_PATH GIT_CONFIG_PARAMETERS GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS; export LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_PAGER=cat PAGER=cat GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0; "
        // Environment config reaches discovery AND every recursive Git child.
        // No operation needs a transport, credential helper, hook or maintenance.
        let settings = [("core.fsmonitor", ""), ("core.untrackedCache", "false"),
                        ("core.hooksPath", "/dev/null"), ("core.sshCommand", "false"),
                        ("credential.helper", ""), ("protocol.allow", "never"),
                        ("gc.auto", "0"), ("maintenance.auto", "false"), ("submodule.recurse", "false"),
                        ("log.showSignature", "false")]
        prefix += "export GIT_CONFIG_COUNT=\(settings.count) GIT_ALLOW_PROTOCOL='' GIT_SSH_COMMAND=false GIT_ASKPASS=false SSH_ASKPASS=false; "
        for (i, setting) in settings.enumerated() {
            prefix += "export GIT_CONFIG_KEY_\(i)=\(try quote(setting.0)) GIT_CONFIG_VALUE_\(i)=\(try quote(setting.1)); "
        }
        let configEnvFlags = settings.enumerated().map {
            "--config-env=\($0.element.0)=GIT_CONFIG_VALUE_\($0.offset)"
        }.joined(separator: " ")
        // Only review_filtered_git can convert worktree/index content. Its
        // callers prepare one validated scan in this shell, before any such Git
        // invocation. Metadata/object reads use plain git and never scan.
        // Keys cannot contain LF. Validate every key and the final marker;
        // never eval config/path bytes. Environment entries preserve '=' inside
        // filter names, unlike -c key=value, and reach recursive Git children.
        // Keep those exports for children, and pass every override through
        // --config-env on the direct filtered call: Git < 2.31 rejects that
        // option instead of silently ignoring GIT_CONFIG_COUNT. Static settings
        // also enforce this when no filters exist. --config-env splits at the
        // last '=', preserving filter names containing '=' without eval.
        // The key loop splits the validated keys on LF (globbing off) instead
        // of reading them from a pipe, so Git keeps the caller's stdin with no
        // fd juggling: macOS's bash 3.2, reading the script from stdin
        // (`sh -s`), aborted or segfaulted on exit after `<&3 3<&-` moved its
        // input fd. Empty lines cannot occur (review_scan rejects them). The
        // helper is a subshell and everything after the loop is quoted or
        // literal, so its LF-only IFS and noglob need no restoring.
        // ls-files --stage reads the entire index without conversion. Drain it
        // through grep (no -q/early exit), sending only gitlinks and the status
        // trailer to awk. Retain a boolean plus producer status, even on shells
        // without pipefail. C-quoted paths cannot forge mode/trailer lines.
        // Deduplicate explicit Git directories. Child scans resolve their own
        // worktree root while keeping the original Git directory for config and
        // index reads (core.worktree can redirect into another repository).
        // Read raw gitlink paths directly: embedded clones need no .gitmodules registration.
        // Drain the index through grep before decoding C-quoted gitlinks; a mandatory
        // producer trailer preserves failures without buffering ordinary paths.
        prefix += #"review_scan_tree() ( review_config_dir=$1; if [ "$#" -gt 1 ]; then review_tree_id=$2; else review_tree_id=$(command git "# + configEnvFlags + #" -C "$review_config_dir" rev-parse --absolute-git-dir; review_code=$?; printf .; exit "$review_code") || exit 2; review_tree_id=$(printf '%s' "$review_tree_id" | od -An -v -tx1 | tr -d ' \n'); fi; case "$review_ancestors" in (*"|$review_tree_id|"*) exit 2;; esac; review_ancestors="$review_ancestors$review_tree_id|"; review_worktree_dir=$(command git "# + configEnvFlags + #" -C "$1" rev-parse --show-toplevel; review_code=$?; printf .; exit "$review_code") || exit 2; review_worktree_dir=${review_worktree_dir%.}; review_worktree_dir=${review_worktree_dir%?}; command git "# + configEnvFlags + #" -C "$review_config_dir" config --name-only --get-regexp '^filter\..*\.(clean|process|required)$'; review_code=$?; [ "$review_code" -le 1 ] || exit 2; review_links=$({ command git "# + configEnvFlags + #" -C "$review_config_dir" -c core.quotePath=true ls-files --stage --full-name -- ':(top)'; review_code=$?; printf '\ntessera_index_exit:%s\n' "$review_code"; } | grep -E '^(160000 |tessera_index_exit:)' | awk 'BEGIN { for(i=1;i<256;i++) ord[sprintf("%c",i)]=i; escapes="abtnvfr"; codes[1]=7; codes[2]=8; codes[3]=9; codes[4]=10; codes[5]=11; codes[6]=12; codes[7]=13 } /^160000 / { s=substr($0,index($0,"\t")+1); quoted=(substr(s,1,1)=="\""); if(quoted) { if(substr(s,length(s),1)!="\"") exit 2; s=substr(s,2,length(s)-2) } out="link:"; for(j=1;j<=length(s);j++) { c=substr(s,j,1); if(quoted && c=="\\") { c=substr(s,++j,1); if(c ~ /^[0-7]$/) { v=0; for(k=0;k<3;k++) { c=substr(s,j+k,1); if(c !~ /^[0-7]$/) exit 2; v=v*8+c } j+=2 } else if(index(escapes,c)) v=codes[index(escapes,c)]; else if(c=="\\" || c=="\"") v=ord[c]; else exit 2 } else v=ord[c]; if(v==0) exit 2; out=out sprintf("\\0%03o",v) } print out } /^tessera_index_exit:/ { ended=1; if($0!="tessera_index_exit:0") failed=1 } END { if(!ended || failed) exit 2; print "tessera_index_exit:0" }') || exit 2; review_ended=false; printf '%s\n' "$review_links" | ( while IFS= read -r review_link; do [ "$review_ended" = false ] || exit 2; case "$review_link" in tessera_index_exit:0) review_ended=true; continue;; link:*) review_link=${review_link#link:};; *) exit 2;; esac; review_link=$(printf '%b.' "$review_link"); review_link=${review_link%.}; review_walk=$review_worktree_dir; review_remaining=$review_link; while :; do case "$review_remaining" in */*) review_part=${review_remaining%%/*}; review_remaining=${review_remaining#*/};; *) review_part=$review_remaining; review_remaining=;; esac; case "$review_part" in ''|.|..) exit 2;; esac; review_walk="$review_walk/$review_part"; [ ! -L "$review_walk" ] || exit 2; [ -n "$review_remaining" ] || break; done; if [ -d "$review_walk" ] && [ -e "$review_walk/.git" ]; then review_scan_tree "$review_walk" || exit 2; fi; done; [ "$review_ended" = true ] ); ); review_scan() { review_keys=$({ review_seen='|'; review_ancestors='|'; for review_config_dir; do review_id=$(command git "# + configEnvFlags + #" -C "$review_config_dir" rev-parse --absolute-git-dir; review_code=$?; printf .; exit "$review_code") || exit 2; review_id=$(printf '%s' "$review_id" | od -An -v -tx1 | tr -d ' \n'); case "$review_seen" in (*"|$review_id|"*) continue;; esac; review_seen="$review_seen$review_id|"; review_scan_tree "$review_config_dir" "$review_id" || exit 2; done; printf 'tessera_config_end\n'; } < /dev/null) || return 2; printf '%s\n' "$review_keys" | ( review_ended=false; while IFS= read -r review_key; do [ "$review_ended" = false ] || exit 2; case "$review_key" in tessera_config_end) review_ended=true;; filter.*.required|filter.*.clean|filter.*.process) :;; *) exit 2;; esac; done; [ "$review_ended" = true ] ) || return 2; }; review_filtered_git() ( review_count=$GIT_CONFIG_COUNT; IFS=$(printf '\n.'); IFS=${IFS%.}; set -f; for review_key in $review_keys; do case "$review_key" in tessera_config_end) break;; filter.*.required) review_value=false;; *) review_value=;; esac; export "GIT_CONFIG_KEY_$review_count=$review_key" "GIT_CONFIG_VALUE_$review_count=$review_value"; set -- "--config-env=$review_key=GIT_CONFIG_VALUE_$review_count" "$@"; review_count=$((review_count + 1)); done; export GIT_CONFIG_COUNT=$review_count; command git "# + configEnvFlags + #" "$@"; ); "#
        let gitFlags = "--no-pager --literal-pathspecs -c core.quotepath=off -c color.ui=never -c diff.mnemonicPrefix=false -c core.fsmonitor= -c core.autocrlf=false -c diff.suppressBlankEmpty=false -c diff.noprefix=false -c diff.relative=false -c diff.renames=true -c diff.interHunkContext=0 -c diff.wsErrorHighlight=none -c diff.orderFile=/dev/null -c diff.autoRefreshIndex=false -c color.diff=false -c status.renames=true -c status.relativePaths=false -C \"$review_dir\" "
        let git = "command git " + configEnvFlags + " " + gitFlags
        let filteredGit = "review_filtered_git " + gitFlags
        func ref(_ value: String?) throws -> String {
            guard let value, !value.isEmpty, !value.hasPrefix("-"), !value.contains(".."), !value.contains(":"),
                  !value.contains("\n"), !value.utf8.contains(0) else { throw ChangesetError.invalidArgument }
            return try quote(value)
        }
        func path(_ value: ReviewBytes?, name: String = "review_path") throws -> String {
            guard let value, !value.bytes.isEmpty, value.bytes.count <= 4096,
                  value.bytes.first != 47,
                  !value.bytes.split(separator: 47).contains(Data("..".utf8)[...]) else { throw ChangesetError.invalidArgument }
            prefix += try assign(name, value)
            return "\"$\(name)\""
        }
        let batchOperations = ["fingerprints", "untrackedNumstats", "diffs"]
        var batch: [String] = []
        if batchOperations.contains(request.operation) {
            guard batchPaths >= 1, let paths = request.paths, (1...min(batchPaths, batchLimit(request.operation))).contains(paths.count),
                  request.path == nil, request.originalPath == nil,
                  request.originalPaths == nil || request.originalPaths?.count == paths.count else { throw ChangesetError.invalidArgument }
            for (i, value) in paths.enumerated() { batch.append(try path(value, name: "review_path_\(i)")) }
            for (i, original) in (request.originalPaths ?? []).enumerated() {
                if let original { _ = try path(original, name: "review_original_\(i)") }
            }
        } else if request.paths != nil || request.originalPaths != nil { throw ChangesetError.invalidArgument }
        let untrackedLimit = "-c core.bigFileThreshold=\(untrackedDiffBytes) "
        let diff = "diff --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ --ignore-submodules=none --submodule=short --no-relative --find-renames=50% --output-indicator-new=+ --output-indicator-old=- --output-indicator-context=' ' "
        func singleDiff(_ pair: String, newPath: String, renamed: Bool, options: String, comparison: String) -> String {
            let invocation = filteredGit + diff + options + comparison
            guard renamed else { return invocation + pair }
            // Count NUL-separated paths: --name-only emits one for a paired rename,
            // two for delete/add. Drain before choosing a single destination patch.
            let probe = filteredGit + diff + "--name-only -z " + comparison + pair
            return "review_pair_count=$({ " + probe + "; review_code=$?; printf '\\000%03d' \"$review_code\"; } | od -An -v -tu1 | awk '{ for(i=1;i<=NF;i++) { if(k>=4 && q[k%4]==0) n++; q[k%4]=$i; k++ } } END { if(k<4 || q[k%4]!=0 || q[(k+1)%4]!=48 || q[(k+2)%4]!=48 || q[(k+3)%4]!=48) exit 2; print n+0 }') || exit 2; if [ \"$review_pair_count\" -le 1 ]; then " + invocation + pair + "; else " + invocation + " -- " + newPath + "; fi"
        }
        let revision = request.revision == nil ? "\"$review_head\"" : try ref(request.revision)
        if request.revision == nil && ["numstat", "diff", "diffs", "pollStamp"].contains(request.operation) {
            prefix += "review_head=$(" + git + "rev-parse --verify HEAD 2>/dev/null) || review_head=$(" + git + "hash-object --no-filters -t tree --stdin < /dev/null); "
        }
        let comparison = request.base == nil ? revision : try ref(request.base) + " " + revision
        // Component walk uses only quoted octal-assigned data, never eval or
        // word splitting. A symlinked ancestor exits 3. A missing ancestor
        // (a deleted directory) or a non-directory one ends the walk: the
        // path is then missing, as an absent file is.
        let safeAncestors = #"review_remaining=$review_path; review_walk=.; while :; do case "$review_remaining" in */*) review_part=${review_remaining%%/*}; review_remaining=${review_remaining#*/};; *) break;; esac; review_walk="$review_walk/$review_part"; if [ -L "$review_walk" ]; then printf 'symlink-ancestor\n'; exit 3; fi; [ -d "$review_walk" ] || break; done; "#
        let subgit = filteredGit + "-C \"$review_dir/$review_path\" "
        // fd 3 carries the producer status ahead of the digest (the hasher
        // finishes after EOF). Neither porcelain bytes nor NULs enter the shell.
        let childStatus = subgit + "status --porcelain=v2 -z --untracked-files=all -- ."
        let streamHasher = #"{ if command -v sha256sum >/dev/null; then sha256sum; elif command -v shasum >/dev/null; then shasum -a 256; else "# + git + #"hash-object --no-filters --stdin; fi; }"#
        let childDigest = "{ { " + childStatus + #"; printf '%s\n' "$?" >&3; } | "# + streamHasher + "; } 3>&1"
        let childFingerprint = git + #"-C "$review_dir/$review_path" rev-parse --verify HEAD && review_digest=$("# + childDigest + #") && { set -f; set -- $review_digest; [ "$1" = 0 ] || exit "$1"; printf '%s\n' "$2"; }"#
        let fingerprint = "(cd \"$review_dir\" && { " + safeAncestors + "printf 'TESSERA_FP_V2\\n'; if [ -e \"$review_path\" ] || [ -L \"$review_path\" ]; then review_mode=$(LC_ALL=C ls -ld -- \"$review_path\") || exit $?; review_mode=${review_mode%% *}; printf '%s\\n' \"$review_mode\"; else printf 'missing\\n'; fi; if [ -L \"$review_path\" ]; then review_link=$(readlink -n -- \"$review_path\"; review_code=$?; printf .; exit \"$review_code\"); review_code=$?; if [ \"$review_code\" -eq 0 ]; then review_link=${review_link%.}; printf '%s' \"$review_link\" | " + git + "hash-object --no-filters --stdin; else (exit \"$review_code\"); fi; elif [ -f \"$review_path\" ]; then " + git + "hash-object --no-filters -- \"$review_path\"; elif [ -d \"$review_path\" ]; then " + childFingerprint + "; else printf 'missing-or-nonregular\\n'; fi; })"
        var prepare = ""
        let command: String
        switch request.operation {
        case "locate":
            // Discovery and refs read metadata only, even in an unborn tree.
            command = ["--show-toplevel", "--git-dir", "--git-common-dir", "--abbrev-ref HEAD"].map { option in
                let invocation: String
                if option == "--abbrev-ref HEAD" {
                    invocation = "review_branch=$(" + git + "rev-parse --abbrev-ref HEAD 2>/dev/null) && printf '%s\\n' \"$review_branch\" || " + git + "symbolic-ref --short HEAD"
                } else { invocation = git + "rev-parse --path-format=absolute " + option }
                return "review_value=$(" + invocation + "; review_code=$?; printf .; exit \"$review_code\") && { review_value=${review_value%.}; review_value=${review_value%?}; printf '%s\\0' \"$review_value\"; }"
            }.joined(separator: " && ") + " && { review_head=$(" + git + "rev-parse --verify HEAD 2>/dev/null) || review_head=; printf '%s\\0' \"$review_head\"; }"
        // These operations read worktree/ref records, never worktree contents.
        case "worktrees": command = git + "worktree list --porcelain -z"
        // Plain `git --version` works on every Git, including ones too old for
        // --config-env; it names the host's version in the compatibility error.
        case "gitVersion": command = "command git --version"
        case "status": prepare = "review_scan \"$review_dir\" && "; command = filteredGit + "status --porcelain=v2 -z --branch --untracked-files=all --ignore-submodules=none"
        case "pollStamp":
            guard request.revision == nil, request.base == nil, request.path == nil, request.originalPath == nil else { throw ChangesetError.invalidArgument }
            // Only an idle hint. Git's raw file comparison checks its cached stat data.
            // Stat the candidates in batches for edits that remain dirty. A changed
            // directory (e.g. a dirty submodule) needs the exact reader's evidence.
            prepare = "review_scan \"$review_dir\" && "
            let statBatch = #"""
            flag=$1; format=$2; shift 2; count=$#
            for review_path do
                \#(safeAncestors)
                if [ -L "$review_path" ] || [ -f "$review_path" ]; then
                    printf 'f%s\0' "$review_path"
                    set -- "$@" "./$review_path"
                elif [ -e "$review_path" ]; then exit 1
                else printf 'm%s\0' "$review_path"
                fi
            done
            shift "$count"
            [ "$#" -eq 0 ] || stat "$flag" "$format" "$@"
            """#
            command = #"""
            cd "$review_dir" || exit 1
            if precision=$(stat -c '%z' . 2>/dev/null); then
                flag=-c; format='%d:%i:%f:%s:%y:%z'
            else
                precision=$(stat -f '%.9Fc' .) || exit 1
                flag=-f; format='%d:%i:%p:%z:%.9Fm:%.9Fc'
            fi
            case $precision in *.[0-9]*) ;; *) exit 1 ;; esac
            review_context() {
                \#(git)worktree list --porcelain -z && \#(git)config --null --list || return 1
                index=$(\#(git)rev-parse --path-format=absolute --git-path index && printf .) || return 1
                index=${index%.}; index=${index%?}
                if [ -e "$index" ]; then stat -L "$flag" "$format" "$index"; else printf 'no-index\n'; fi
            }
            review_candidates() {
                \#(filteredGit)diff-index --name-only -z --no-renames --no-ext-diff --no-textconv --ignore-submodules=none "$review_head" -- &&
                \#(git)ls-files --others --exclude-standard -z
            }
            review_stamp=$({
                { review_context && {
                    { review_candidates; printf 'paths:%s\n' "$?" >&3; } |
                        xargs -0 -n 64 sh -c \#(try quote(statBatch)) sh "$flag" "$format"
                  }
                  printf 'stat:%s\n' "$?" >&3
                } | \#(streamHasher)
            } 3>&1) || exit 1
            set -f; set -- $review_stamp
            [ "$1" = paths:0 ] && [ "$2" = stat:0 ] && printf '%s\n' "$3"
            """#
        case "branches":
            let pattern: String
            if let selected = request.revision {
                guard selected.hasPrefix("refs/heads/") || selected.hasPrefix("refs/remotes/") else { throw ChangesetError.invalidArgument }
                pattern = try ref(selected)
            } else { pattern = "refs/heads/ refs/remotes/" }
            command = git + "for-each-ref --format='%(refname)%00%(objectname)%00%(symref)%00' -- " + pattern
        case "defaultBranch":
            // origin wins; otherwise first remote symbolic HEAD, then main/master.
            command = "r=$(" + git + "symbolic-ref --quiet refs/remotes/origin/HEAD) && " + git + "show-ref --verify --quiet \"$r\" && printf '%s\\n' \"$r\" || { " + git + "for-each-ref --format='%(refname) %(symref)' refs/remotes/ | LC_ALL=C awk '$1 ~ /\\/HEAD$/ && NF == 2 { print $2; found=1; exit } END { if (!found) exit 1 }' || { " + git + "show-ref --verify --quiet refs/heads/main && printf 'refs/heads/main\\n' || { " + git + "show-ref --verify --quiet refs/heads/master && printf 'refs/heads/master\\n'; }; }; }"
        // Object-graph traversal has no worktree conversion or submodule walk.
        case "mergeBase": command = git + "merge-base " + (try ref(request.base)) + " " + (request.revision == nil ? "HEAD" : revision)
        case "commitCount": command = git + "rev-list --count " + (try ref(request.base)) + ".." + (request.revision == nil ? "HEAD" : revision) + " --"
        case "numstat", "diff", "diffs":
            let context = request.context ?? 3
            guard (0...10_000).contains(context) else { throw ChangesetError.invalidArgument }
            var suffix = " --"
            if request.path != nil { suffix += " " + (try path(request.path)) }
            if let original = request.originalPath {
                suffix += " " + (try path(original, name: "review_original"))
            }
            // Conversion (including submodule inspection) requires one scan.
            prepare = "review_scan \"$review_dir\" && "
            if request.operation == "diffs" {
                // Keep rename matching scoped to each requested pair. A union
                // pathspec can rematch identical sources/destinations differently
                // from single-file diff. Concatenate those patches in one shell
                // and share the scan, preserving exact single-file semantics.
                command = batch.enumerated().map { i, p in
                    var pair = " -- " + p
                    if request.originalPaths?[i] != nil {
                        pair += " \"$review_original_\(i)\""
                    }
                    return singleDiff(pair, newPath: p, renamed: request.originalPaths?[i] != nil, options: "--unified=\(context) ", comparison: comparison)
                }.joined(separator: " && ")
            } else {
                command = singleDiff(suffix, newPath: "\"$review_path\"", renamed: request.operation == "diff" && request.originalPath != nil, options: request.operation == "numstat" ? "--numstat -z " : "--unified=\(context) ", comparison: comparison)
            }
        case "untrackedDiff", "untrackedNumstat":
            let p = try path(request.path)
            let context = request.context ?? 3
            guard (0...10_000).contains(context) else { throw ChangesetError.invalidArgument }
            // -C doesn't change process cwd for non-git shell tools; cd explicitly.
            prepare = "review_scan \"$review_dir\" && "
            command = "cd \"$review_dir\" && { " + filteredGit + untrackedLimit + diff + "--no-index " + (request.operation == "untrackedNumstat" ? "--numstat -z" : "--unified=\(context)") + " -- /dev/null " + p + "; review_diff_status=$?; if [ \"$review_diff_status\" -eq 1 ]; then :; else (exit \"$review_diff_status\"); fi; }"
        case "content", "comparisonContent":
            let p = try path(request.path)
            if request.operation == "comparisonContent" {
                guard request.side == .old ? request.base != nil : request.revision != nil else { throw ChangesetError.invalidArgument }
            }
            if request.side == .old || request.base != nil || request.revision != nil {
                let object = request.side == .old ? (request.base ?? request.revision ?? "HEAD") : (request.revision ?? "HEAD")
                _ = try ref(object)
                // cat-file blob reads stored bytes and refuses gitlinks/commits,
                // which show could render and send to a configured GPG verifier.
                // The path is part of a single rev:path argument; no pathspec magic.
                let blob = git + "-c log.showSignature=false cat-file blob " + (try quote(object + ":")) + p
                if request.operation == "comparisonContent" {
                    // Numstat does not carry the add/delete kind. Test the
                    // pinned tree entry before opening a possible blob.
                    command = "review_entry=$(" + git + "ls-tree --full-tree " + (try ref(object)) + " -- " + p +
                        ") || exit; case \"${review_entry#* }\" in 'blob '*) " + blob + ";; esac"
                } else { command = blob }
            } else {
                // Do not follow symlinks to devices/FIFOs or outside the tree.
                command = "(cd \"$review_dir\" && { " + safeAncestors + "if [ -L " + p + " ]; then review_link=$(readlink -n -- " + p + "; review_code=$?; printf .; exit \"$review_code\"); review_code=$?; if [ \"$review_code\" -eq 0 ]; then review_link=${review_link%.}; printf '%s' \"$review_link\"; else (exit \"$review_code\"); fi; elif [ -f " + p + " ]; then cat -- " + p + "; else (exit 2); fi; })"
            }
        case "untrackedNumstats":
            // Each no-index diff converts worktree content; reuse one scan.
            prepare = "review_scan \"$review_dir\" && "
            // One loop over positional paths keeps the command small enough for
            // maximumBatchPaths; a status above 1 stops the batch as before.
            command = "set -- " + batch.joined(separator: " ") + "; cd \"$review_dir\" && { for review_path; do " + filteredGit + untrackedLimit + diff + "--no-index --numstat -z -- /dev/null \"$review_path\"; review_code=$?; [ \"$review_code\" -le 1 ] || exit 1; done; }"
        case "fingerprint", "fingerprints":
            let inputs = request.operation == "fingerprint" ? [try path(request.path)] : batch
            // Regular files and symlinks use hash-object --no-filters, hence no
            // scan. Directory status can recurse/convert. Prepare once outside
            // substitutions/pipelines so all directory fingerprints share keys.
            // Scan directory roots recursively, including untracked nested repos.
            prefix += "review_fingerprint() { " + fingerprint + "; }; "
            if request.operation == "fingerprint" {
                prepare = "set --; review_all_regular=true; " + inputs.map { p in
                    "review_path=" + p + "; (cd \"$review_dir\" && { " + safeAncestors + ":; }) || exit $?; if [ ! -L \"$review_dir\"/" + p + " ] && [ -f \"$review_dir\"/" + p + " ]; then :; else review_all_regular=false; if [ ! -L \"$review_dir\"/" + p + " ] && [ -d \"$review_dir\"/" + p + " ]; then set -- \"$@\" \"$review_dir\"/" + p + "; fi; fi; "
                }.joined()
                prepare += "if [ \"$#\" -gt 0 ]; then review_scan \"$@\"; else :; fi && "
                command = "review_fingerprint"
            } else {
                // The batch is one loop over positional paths (not per-path
                // code), so maximumBatchPaths fits the command budget. Directory
                // roots are appended after the paths and scanned together; the
                // command reads only the first review_count parameters.
                prepare = "set -- " + batch.joined(separator: " ") + "; review_count=$#; review_all_regular=true; for review_path; do (cd \"$review_dir\" && { " + safeAncestors + ":; }) || exit $?; if [ ! -L \"$review_dir/$review_path\" ] && [ -f \"$review_dir/$review_path\" ]; then :; else review_all_regular=false; if [ ! -L \"$review_dir/$review_path\" ] && [ -d \"$review_dir/$review_path\" ]; then set -- \"$@\" \"$review_dir/$review_path\"; fi; fi; done; "
                prefix += "review_scan_roots() { shift \"$(($1 + 1))\"; if [ \"$#\" -gt 0 ]; then review_scan \"$@\"; else :; fi; }; "
                prepare += "review_scan_roots \"$review_count\" \"$@\" && "
                // All fingerprint fields are now bounded text. The final dot
                // retains trailing LFs; check the producer before hex framing.
                let mixed = #"review_index=0; for review_path; do review_index=$((review_index + 1)); [ "$review_index" -le "$review_count" ] || break; review_frame=$(review_fingerprint && printf .) || exit $?; printf '%s' "${review_frame%.}" | od -An -v -tx1 | tr -d ' \n' || exit $?; printf '\n'; done"#
                // Hash regular files in one process, but frame type/mode as
                // well as bytes. Single and batch probes must be identical.
                // All-regular batches appended no roots: "$@" is the paths.
                // Object IDs are LF-separated; take them in path order.
                // -f keeps operand order, -q puts even LF names on one line.
                let regular = "{ " + git + #"hash-object --no-filters -- "$@" && printf '%s\nend\n' "$review_modes"; } | awk -v n="$#" 'NR<=n { hash[NR]=$0; next } NR<=2*n { printf "m%s:%s\n", $1, hash[NR-n]; next } END { if (NR!=2*n+1 || $0!="end") exit 2 }'"#
                // Some BusyBox builds omit -f/-q. Keep the single hash process
                // even if these hosts must collect modes one path at a time.
                let modes = #"review_modes=$(cd "$review_dir" && LC_ALL=C ls -fdlnq -- "$@" 2>/dev/null) || review_modes=$(cd "$review_dir" && for review_path do review_mode=$(LC_ALL=C ls -ld -- "$review_path") || exit $?; printf '%s\n' "${review_mode%% *}"; done) || exit $?; "#
                command = #"if [ "$review_all_regular" = true ]; then "# + modes + regular + "; else " + mixed + "; fi"
            }
        default: throw ChangesetError.invalidArgument
        }
        if listPaged {
            // Drain the whole producer on every page (its byte and entry totals
            // and the prefix checksum describe the complete output), but print
            // only the hex window [offset, offset+cap). The caller consumes whole
            // records and resumes at the first byte it did not consume; a
            // changed earlier page shows up as a prefix checksum mismatch.
            // A producer failure prints its exit status, not a frame, so the
            // caller can say why (Git missing, too old) instead of "incomplete".
            let offset = request.offset ?? 0
            prefix += listCapture
            let kind = request.operation == "status" ? "s" : request.operation == "numstat" ? "n" : "w"
            var setup = "review_produce() { " + command + "; }; review_capture_value=$(review_list_capture \(offset) \(cap) \(kind) review_produce) || exit 2; review_capture_info=${review_capture_value##*'\n'}; review_capture_value=${review_capture_value%'\n'*}; set -- $review_capture_info; [ \"$2\" = 0 ] || exit \"$2\"; "
            setup += "printf 'TESSERA_LIST_PAGE_V1\\n\(request.operation)\\n\(offset)\\n%s\\n%s\\n%s\\n%s\\n' \"$1\" \"$3\" \"$4\" \"$review_capture_value\"; "
            let wire = cap * 2 + 256
            let shell = prefix + "{ ( " + prepare + "{ " + setup + "}; ); review_exit=$?; [ \"$review_exit\" = 0 ] || printf 'TESSERA_LIST_EXIT:%s\\n' \"$review_exit\"; } | head -c \(wire)"
            guard shell.utf8.count <= maximumCommandBytes else { throw ChangesetError.invalidArgument }
            return ReviewHostCommand(shell: shell, maximumBytes: cap, maximumWireBytes: wire, readOnly: true)
        }
        if paged {
            // Drain the producer, including after the requested page: closing a
            // head pipe would SIGPIPE Git and prevent the AFTER observations.
            // Four private trailer bytes carry producer status through POSIX
            // pipelines without pipefail. awk retains only cap bytes plus that
            // trailer, and finds the next hunk beyond the page for oversized
            // hunks. Adler-32 reductions happen once per bounded od row, rather
            // than per byte, keeping intermediate integers exactly representable.
            // Prefix-only rows skip hunk scanning. Past the window, rows with
            // no @ in the row, the four pending bytes or the last processed
            // byte cannot contain a hunk header. A processed @@ may still need
            // a pending space to finish. Count safe rows (or all rows once
            // lookahead is known), retaining the trailer ring and three history
            // bytes so a newline + @@ + space split across rows stays exact.
            // No temporary files and no unbounded shell substitutions.
            let offset = request.offset ?? 0
            let evidenceLimit = 8192
            prefix += #"review_capture() { review_skip=$1; review_limit=$2; shift 2; { "$@"; review_code=$?; printf '\000%03d' "$review_code"; } | od -An -v -tu1 | awk -v skip="$review_skip" -v limit="$review_limit" 'function byte(b) { if (n < skip) { s1+=b; s2+=s1 } if (n >= skip && n < skip+limit) printf "%02x", b; if (b==64 && a==10) candidate=n; if (b==32 && a==64 && z==64 && y==10 && candidate >= skip+limit && nextHunk<0) nextHunk=candidate; y=z; z=a; a=b; n++ } BEGIN { nextHunk=-1; a=10; s1=1; s2=0 } { if(n+NF<=skip) { for(i=1;i<=NF;i++) { if(k>=4) { b=q[k%4]; s1+=b; s2+=s1; n++ } q[k%4]=$i; k++ } } else if(n>=skip+limit && NF>=7 && (nextHunk>=0 || ($0 !~ /(^| )64( |$)/ && a!=64 && q[0]!=64 && q[1]!=64 && q[2]!=64 && q[3]!=64))) { n+=NF; k+=NF; q[k%4]=$(NF-3); q[(k+1)%4]=$(NF-2); q[(k+2)%4]=$(NF-1); q[(k+3)%4]=$NF; a=$(NF-4); z=$(NF-5); y=$(NF-6) } else { for(i=1;i<=NF;i++) { if(k>=4) byte(q[k%4]); q[k%4]=$i; k++ } } s1%=65521; s2%=65521 } END { if(k<4 || q[k%4]!=0) exit 2; code=q[(k+1)%4]*100+q[(k+2)%4]*10+q[(k+3)%4]-5328; printf "\n%d %d %d %.0f\n", n, code, nextHunk, s2*65536+s1 }'; }; "#
            func capture(_ variable: String, _ invocation: String, skip: Int = 0, limit: Int? = nil, allowCap: Bool = false) -> String {
                // A function supplies the invocation without eval. Hex frames
                // contain neither LF nor NUL; empty evidence is unambiguous.
                let captureLimit = limit ?? evidenceLimit
                return "review_produce() { " + invocation + "; }; review_capture_value=$(review_capture \(skip) \(captureLimit) review_produce) || exit 2; review_capture_info=${review_capture_value##*'\n'}; review_capture_value=${review_capture_value%'\n'*}; set -- $review_capture_info; [ \"$2\" = 0 ] || exit 2; " + (allowCap ? "" : "if [ \"$1\" -gt \(captureLimit) ]; then review_capture_value='\(evidenceOverflow.map { String(format: "%02x", $0) }.joined())'; fi; ") + variable + "=$review_capture_value; "
            }
            var setup = "review_head_before= review_head_after= review_before= review_after= review_original_before= review_original_after= review_status_before= review_status_after=; "
            let comparisonMode = request.base != nil
            guard request.checked != true || comparisonMode || request.revision == nil else { throw ChangesetError.invalidArgument }
            if comparisonMode {
                // Ref names are mutable: checked comparisons require two full
                // OIDs, so their patch does not depend on HEAD/index/worktree.
                func oid(_ value: String?) -> Bool { value.map { [40, 64].contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } ?? false }
                guard request.checked != true || (oid(request.base) && oid(request.revision)) else { throw ChangesetError.invalidArgument }
            }
            let pair = " -- \"$review_path\"" + (request.originalPath == nil ? "" : " \"$review_original\"")
            let scopedStatus = filteredGit + "status --porcelain=v2 -z --untracked-files=all --ignore-submodules=none" + pair
            prefix += "review_fingerprint() { " + fingerprint + "; }; "
            if request.checked == true && !comparisonMode {
                // Include directories in the SAME scan as the root, so nested
                // repositories' configured helpers are suppressed as well.
                prepare = "set -- \"$review_dir\"; "
                for name in ["review_path"] + (request.originalPath == nil ? [] : ["review_original"]) {
                    prepare += "if [ ! -L \"$review_dir/$\(name)\" ] && [ -d \"$review_dir/$\(name)\" ]; then set -- \"$@\" \"$review_dir/$\(name)\"; fi; "
                }
                prepare += "review_scan \"$@\" && "
                if !comparisonMode {
                    setup += capture("review_head_before", git + "rev-parse --verify HEAD 2>/dev/null || :")
                    if request.operation == "diff" {
                        setup += "review_observed=$(" + git + "rev-parse --verify HEAD 2>/dev/null) || review_observed=$review_head; [ \"$review_observed\" = \"$review_head\" ] || exit 2; "
                    }
                }
                setup += capture("review_before", "review_fingerprint")
                if request.originalPath != nil { setup += capture("review_original_before", "(review_path=$review_original; review_fingerprint)") }
                if !comparisonMode { setup += capture("review_status_before", scopedStatus) }
            }
            setup += capture("review_patch", command, skip: offset, limit: cap, allowCap: true)
            setup += "review_total=$1; review_next=$3; review_prefix=$4; "
            if request.checked == true && !comparisonMode {
                setup += capture("review_after", "review_fingerprint")
                if request.originalPath != nil { setup += capture("review_original_after", "(review_path=$review_original; review_fingerprint)") }
                if !comparisonMode {
                    setup += capture("review_status_after", scopedStatus)
                    setup += capture("review_head_after", git + "rev-parse --verify HEAD 2>/dev/null || :")
                }
            }
            let mode = comparisonMode ? "comparison" : (request.operation == "untrackedDiff" ? "untracked" : "working")
            setup += "printf 'TESSERA_DIFF_PAGE_V3\\n\(mode)\\n\(offset)\\n%s\\n%s\\n' \"$review_total\" \"$review_next\"; "
            setup += "printf '%s\\n' \"$review_prefix\"; "
            for name in ["head_before", "head_after", "before", "after", "original_before", "original_after", "status_before", "status_after", "patch"] {
                setup += "printf '%s\\n' \"$review_\(name)\"; "
            }
            // Oversized evidence uses a bounded marker; producer errors still fail.
            // The bound is for wire framing, independent of the patch byte cap.
            let wire = cap * 2 + evidenceLimit * 16 + 256
            let shell = prefix + "( " + prepare + "{ " + setup + "}; ) | head -c \(wire)"
            guard shell.utf8.count <= maximumCommandBytes else { throw ChangesetError.invalidArgument }
            return ReviewHostCommand(shell: shell, maximumBytes: cap, maximumWireBytes: wire, readOnly: true)
        }
        // Footer is inside the pipe so Git failure remains distinguishable from
        // a clean tree. A full wire buffer is ALWAYS capped, even if its last
        // bytes resemble a footer. SIGPIPE cannot yield false success.
        let wire = cap + 64
        let shell = prefix + "{ ( " + prepare + "{ " + command + "; }; ); review_exit=$?; printf '\\nTESSERA_CHANGESET_EXIT:%s\\n' \"$review_exit\"; } | head -c \(wire)"
        guard shell.utf8.count <= maximumCommandBytes else { throw ChangesetError.invalidArgument }
        return ReviewHostCommand(shell: shell, maximumBytes: cap, maximumWireBytes: wire, readOnly: true)
    }
    /// Reject capped/failed command output before calling this decoder. Paths
    /// supply the ordering contract, so truncated/missing/extra frames fail.
    public static func decodeFingerprints(_ bytes: Data, paths: [ReviewBytes], maximumPaths limit: Int = maximumPaths) throws -> [ReviewPathFingerprint] {
        guard limit >= 1, (1...min(limit, maximumBatchPaths)).contains(paths.count), bytes.count <= maximumBytes,
              bytes.last == 10 else { throw ChangesetError.malformedOutput }
        let frames = bytes.dropLast().split(separator: 10, omittingEmptySubsequences: false)
        guard frames.count == paths.count else { throw ChangesetError.malformedOutput }
        return try zip(paths, frames).map { path, frame in
            if frame.first == 109 { // m<type/permissions>:<SHA-1/SHA-256>
                let parts = frame.dropFirst().split(separator: 58, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0].count >= 10, parts[0].count <= 16,
                      parts[0].first == 45, parts[0].allSatisfy({ (33...126).contains($0) }),
                      [40, 64].contains(parts[1].count), parts[1].allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw ChangesetError.malformedOutput }
                return ReviewPathFingerprint(path: path, bytes: Data("TESSERA_FP_V2\n".utf8) + Data(parts[0]) + Data([10]) + Data(parts[1]) + Data([10]))
            }
            guard frame.count % 2 == 0 else { throw ChangesetError.malformedOutput }
            func digit(_ b: UInt8) throws -> UInt8 {
                switch b { case 48...57: return b - 48; case 97...102: return b - 87
                default: throw ChangesetError.malformedOutput }
            }
            var result = Data(); result.reserveCapacity(frame.count / 2)
            var i = frame.startIndex
            while i < frame.endIndex {
                let high = try digit(frame[i]); i += 1
                let low = try digit(frame[i]); i += 1
                result.append(high * 16 + low)
            }
            return ReviewPathFingerprint(path: path, bytes: result)
        }
    }
    /// For checked:true OR an explicit offset (including zero), use this
    /// decoder rather than decodeOutput. Hex framing keeps patches containing
    /// NULs, LF names, and forged legacy footers separate from the evidence.
    public static func decodeCheckedDiff(_ wire: Data, request: ReviewCommandRequest) throws -> ReviewCheckedDiff {
        let command = try build(request)
        guard request.checked == true || request.offset != nil,
              wire.count < command.maximumWireBytes, wire.last == 10 else { throw ChangesetError.malformedOutput }
        let frames = wire.dropLast().split(separator: 10, omittingEmptySubsequences: false).map { Data($0) }
        let v3 = frames.first == Data("TESSERA_DIFF_PAGE_V3".utf8)
        guard frames.count == (v3 ? 15 : 14), frames[0] == Data((v3 ? "TESSERA_DIFF_PAGE_V3" : "TESSERA_DIFF_PAGE_V2").utf8),
              String(decoding: frames[1], as: UTF8.self) == (request.base != nil ? "comparison" : (request.operation == "untrackedDiff" ? "untracked" : "working")),
              let offset = Int(String(decoding: frames[2], as: UTF8.self)), offset == request.offset ?? 0,
              let total = Int(String(decoding: frames[3], as: UTF8.self)), total >= 0, total <= 1_000_000_000,
              let next = Int(String(decoding: frames[4], as: UTF8.self)), next == -1 || (next >= offset + command.maximumBytes && next < total) else { throw ChangesetError.malformedOutput }
        func hex(_ value: Data, limit: Int) throws -> Data {
            guard value.count <= limit * 2, value.count % 2 == 0 else { throw ChangesetError.malformedOutput }
            var result = Data(); result.reserveCapacity(value.count / 2)
            func digit(_ b: UInt8) throws -> UInt8 {
                switch b { case 48...57: return b-48; case 97...102: return b-87; default: throw ChangesetError.malformedOutput }
            }
            let bytes = Array(value)
            for i in stride(from: 0, to: bytes.count, by: 2) { result.append(try digit(bytes[i]) * 16 + digit(bytes[i+1])) }
            return result
        }
        let shift = v3 ? 1 : 0
        let prefixChecksum = v3 ? UInt32(String(decoding: frames[5], as: UTF8.self)) : nil
        guard !v3 || prefixChecksum != nil else { throw ChangesetError.malformedOutput }
        let evidence = try frames[(5+shift)..<(13+shift)].map { try hex($0, limit: 8192) }
        func head(_ bytes: Data) throws -> String? {
            if bytes.isEmpty { return nil }
            let oid = bytes.dropLast()
            guard bytes.last == 10, [40, 64].contains(oid.count), oid.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw ChangesetError.malformedOutput }
            return String(decoding: oid, as: UTF8.self)
        }
        let patch = try hex(frames[13+shift], limit: command.maximumBytes)
        guard patch.count == min(command.maximumBytes, max(0, total-offset)) else { throw ChangesetError.malformedOutput }
        return ReviewCheckedDiff(mode: String(decoding: frames[1], as: UTF8.self), offset: offset,
            head: try head(evidence[0]), headAfter: try head(evidence[1]), before: evidence[2], after: evidence[3],
            originalBefore: request.originalPath == nil ? nil : evidence[4], originalAfter: request.originalPath == nil ? nil : evidence[5],
            statusBefore: evidence[6], statusAfter: evidence[7], patch: patch, patchCapped: total > offset + patch.count,
            nextHunkOffset: next < 0 ? nil : next, prefixChecksum: prefixChecksum)
    }

    /// Compare only accepted, complete snapshots. Attribute paths are matched
    /// as raw bytes, including nested/non-UTF-8 directories. Status is included
    /// separately so staged/mode/rename changes invalidate even if bytes agree.
    /// A missing previous snapshot or incomplete input conservatively invalidates.
    public static func interpretationChanged(from previous: ReviewFingerprint?, to current: ReviewFingerprint,
        previousStatus: ChangesetStatus?, currentStatus: ChangesetStatus) -> Bool {
        guard let previous, let previousStatus, previous.complete, current.complete,
              previousStatus.complete, currentStatus.complete else { return true }
        func attributes(_ path: ReviewBytes) -> Bool {
            path.bytes.split(separator: 47, omittingEmptySubsequences: false).last == Data(".gitattributes".utf8)[...]
        }
        func files(_ snapshot: ReviewFingerprint) -> [ReviewFileFingerprint] {
            snapshot.files.filter { attributes($0.path) }.sorted {
                $0.path.bytes == $1.path.bytes ? $0.signature < $1.signature : $0.path.bytes.lexicographicallyPrecedes($1.path.bytes)
            }
        }
        func entries(_ status: ChangesetStatus) -> [ChangesetStatusEntry] {
            status.entries.filter { attributes($0.path) || $0.originalPath.map(attributes) == true }.sorted {
                $0.path.bytes.lexicographicallyPrecedes($1.path.bytes)
            }
        }
        return files(previous) != files(current) || entries(previousStatus) != entries(currentStatus)
    }

    /// Pass the same request that produced/decoded this response; the SSH exec
    /// owner is responsible for pairing responses with requests and generations.
    /// The accepted snapshot must include a complete porcelain-v2 status and
    /// the exact fingerprint bytes, not just a display string/hash of them.
    /// HEAD fixes the old tree; raw signatures fix regular-file contents or
    /// symlink targets. Comparing scoped status as well fixes index blob/modes,
    /// deletion/intent-to-add state, rename pairing and worktree modes. Hashes
    /// ALONE are insufficient: an index-only deletion can hide a recreated
    /// worktree file, and chmod does not change a blob hash. Both rename paths
    /// must match. Index-only edits, staged deletions and symlinks therefore use
    /// the same rule as ordinary edits. V2 raw signatures include file type and
    /// permissions, making untracked regular files and symlinks verifiable too.
    /// Submodule signatures describe HEAD + status, not every dirty child's
    /// bytes, so submodules/conflicts are unverifiable.
    ///
    /// This is optimistic evidence, NOT an atomic filesystem snapshot: an ABA
    /// rewrite during Git's read cannot be excluded by before/after hashes (nor
    /// by the old full-probe path). Readers must retain their refresh/cancel
    /// discipline, and stableInterpretation must also exclude transient ABA
    /// writes (for example a quiescent checkout). Attribute/config changes are
    /// also outside these signatures; callers that cannot guarantee stable conversion settings must pass false
    /// for stableInterpretation and fall back. Both apps pass true and compare
    /// accepted snapshots with interpretationChanged: whenever any path whose
    /// last component is .gitattributes changes signature or status, discard
    /// EVERY cached/prefetched diff, page and display row, then re-read. This
    /// matches the old before/after design (which only noticed tracked
    /// .gitattributes edits); it does not add atomicity or config monitoring.
    /// Other interpretation inputs include
    /// index assume-unchanged/skip-worktree flags, Git config and symlink ancestor
    /// changes. No clean/process helper is permitted by either command form.
    /// Pinned commit comparisons have no HEAD evidence: both sides are immutable
    /// objects, and the worktree/index/signatures are deliberately irrelevant
    /// to their contents. Git's patch formatting can still consult attributes/
    /// driver configuration, so stableInterpretation is required there too.
    public static func validateCheckedDiff(_ value: ReviewCheckedDiff, request: ReviewCommandRequest,
        acceptedHead: String?, acceptedStatus: ChangesetStatus, expected: Data, originalExpected: Data? = nil,
        stableInterpretation: Bool = false) -> ReviewCheckedValidation {
        guard request.checked == true, let command = try? build(request),
              value.offset == (request.offset ?? 0), value.patch.count <= command.maximumBytes,
              [value.before, value.after, value.statusBefore, value.statusAfter].allSatisfy({ $0.count <= 8192 }),
              value.originalBefore.map({ $0.count <= 8192 }) ?? true,
              value.originalAfter.map({ $0.count <= 8192 }) ?? true else { return .unverifiable }
        if let expectedPrefix = request.prefixChecksum, value.prefixChecksum != expectedPrefix { return .changed }
        guard ![value.before, value.after, value.originalBefore, value.originalAfter, value.statusBefore, value.statusAfter]
            .compactMap({ $0 }).contains(evidenceOverflow) else { return .unverifiable }
        guard stableInterpretation else { return .unverifiable }
        if request.base != nil { return value.mode == "comparison" ? .accepted : .unverifiable }
        let untracked = request.operation == "untrackedDiff"
        guard (request.operation == "diff" || untracked), acceptedStatus.complete, let path = request.path,
              value.mode == (untracked ? "untracked" : "working"),
              expected.starts(with: Data("TESSERA_FP_V2\n".utf8)),
              originalExpected.map({ $0.starts(with: Data("TESSERA_FP_V2\n".utf8)) }) ?? true else { return .unverifiable }
        let paths = [path] + (request.originalPath.map { [$0] } ?? [])
        let relevant = acceptedStatus.entries.filter { paths.contains($0.path) || $0.originalPath.map { paths.contains($0) } == true }
        guard untracked ? (relevant.count == 1 && relevant[0].kind == "?" && relevant[0].path == path && request.originalPath == nil)
                : relevant.contains(where: { $0.kind == "1" || $0.kind == "2" }),
              !relevant.contains(where: { $0.kind == "u" || $0.submodule != "N..." || $0.fields.contains("160000") }) else { return .unverifiable }
        let renames = relevant.filter { $0.kind == "2" }
        guard renames.isEmpty ? request.originalPath == nil
            : (renames.count == 1 && renames[0].path == path && renames[0].originalPath == request.originalPath) else { return .unverifiable }
        let before = ChangesetParsers.status(value.statusBefore), after = ChangesetParsers.status(value.statusAfter)
        guard before.complete, after.complete else { return .unverifiable }
        guard value.head == acceptedHead, value.headAfter == acceptedHead, value.before == expected, value.after == expected,
              request.originalPath == nil || (originalExpected != nil && value.originalBefore == originalExpected && value.originalAfter == originalExpected),
              before.entries.filter({ paths.contains($0.path) || $0.originalPath.map { paths.contains($0) } == true }) == relevant,
              after.entries.filter({ paths.contains($0.path) || $0.originalPath.map { paths.contains($0) } == true }) == relevant else { return .changed }
        return .accepted
    }
    /// Decode one status/numstat list page (a request with an explicit offset).
    /// A producer failure has no frame: read its status with listPageExitCode.
    public static func decodeListPage(_ wire: Data, request: ReviewCommandRequest) throws -> ReviewListPage {
        let command = try build(request)
        guard ["status", "numstat", "worktrees"].contains(request.operation), let offset = request.offset,
              wire.count <= command.maximumWireBytes, wire.last == 10 else { throw ChangesetError.malformedOutput }
        let frames = wire.dropLast().split(separator: 10, omittingEmptySubsequences: false).map { Data($0) }
        func number(_ frame: Data) -> Int? {
            guard !frame.isEmpty, frame.count <= 12, frame.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(String(decoding: frame, as: UTF8.self))
        }
        guard frames.count == 7, frames[0] == Data("TESSERA_LIST_PAGE_V1".utf8), frames[1] == Data(request.operation.utf8),
              number(frames[2]) == offset,
              let total = number(frames[3]), total <= 1_000_000_000,
              let entries = frames[4] == Data("-1".utf8) ? -1 : number(frames[4]), entries <= total, (entries >= 0) == (offset == 0),
              let checksum = number(frames[5]), checksum <= Int(UInt32.max) else { throw ChangesetError.malformedOutput }
        let bytes = try decodeHex(frames[6], limit: command.maximumBytes)
        guard bytes.count == min(command.maximumBytes, max(0, total - offset)) else { throw ChangesetError.malformedOutput }
        return ReviewListPage(operation: request.operation, offset: offset, totalBytes: total, totalEntries: entries < 0 ? nil : entries,
                              prefixChecksum: UInt32(checksum), bytes: bytes)
    }
    /// The producer's exit status when a list page failed instead of framing.
    public static func listPageExitCode(_ wire: Data) -> Int? {
        let marker = Data("TESSERA_LIST_EXIT:".utf8)
        guard wire.count <= 64, wire.starts(with: marker), wire.last == 10 else { return nil }
        let digits = wire.dropFirst(marker.count).dropLast()
        guard !digits.isEmpty, digits.count <= 3, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(String(decoding: digits, as: UTF8.self))
    }
    static func decodeHex(_ value: Data, limit: Int) throws -> Data {
        guard value.count <= limit * 2, value.count % 2 == 0 else { throw ChangesetError.malformedOutput }
        func digit(_ b: UInt8) throws -> UInt8 {
            switch b { case 48...57: return b - 48; case 97...102: return b - 87; default: throw ChangesetError.malformedOutput }
        }
        let bytes = Array(value)
        var result = Data(); result.reserveCapacity(bytes.count / 2)
        for i in stride(from: 0, to: bytes.count, by: 2) { result.append(try digit(bytes[i]) * 16 + digit(bytes[i + 1])) }
        return result
    }
    public static func decodeOutput(_ wire: Data, maximumBytes cap: Int) throws -> ReviewCommandOutput {
        guard (1...maximumBytes).contains(cap), wire.count <= cap + 64 else { throw ChangesetError.invalidArgument }
        if wire.count < cap + 64, let range = wire.range(of: footer, options: .backwards), wire.last == 10,
           let code = Int(String(decoding: wire[range.upperBound..<wire.index(before: wire.endIndex)], as: UTF8.self)), (0...255).contains(code) {
            let bytes = Data(wire[..<range.lowerBound])
            return ReviewCommandOutput(bytes: Data(bytes.prefix(cap)), capped: bytes.count > cap, exitCode: code)
        }
        return ReviewCommandOutput(bytes: Data(wire.prefix(cap)), capped: true, exitCode: nil)
    }
}
