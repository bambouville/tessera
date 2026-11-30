import Foundation

/// Remote setup for SSH+tmux only. One builder supplies both platforms.
/// Existing shell processes keep their environment: panes created before this
/// feature first ran still need a new shell (or one explicit export).
public enum SSHAgentSocket {
    public static let diagnosticPrefix = "__TESSERA_AGENT_SOCKET_"
    /// `destination` also refuses an existing ~/.ssh owned by another user.
    /// Directory modes remain entirely the owner's choice.
    public static let outcomes = ["ready", "rc", "source", "destination", "target", "environment", "failed"]

    public static func diagnostic(in text: String) -> String? {
        outcomes.first { text.contains(diagnosticPrefix + $0 + "__") }
    }

    /// Run in a POSIX subshell even when the login shell has another dialect.
    /// Check the destination immediately before ln -sfn. Both GNU and BSD
    /// ln support -n, so even a symlink to a directory is never followed.
    /// Preserve these physical newlines through shell quoting: iOS can type
    /// the setup before the login shell has left canonical input mode.
    public static let preparation = #"""
    p() { case "$1" in
        /tmp/ssh-*) pb=/tmp ;;
        /private/tmp/ssh-*) pb=/private/tmp ;;
        "${TMPDIR%/}"/ssh-*) [ -n "$TMPDIR" ] || return 1; pb=${TMPDIR%/} ;;
        "$TMPDIR"/ssh-*) [ -n "$TMPDIR" ] || return 1; pb=$TMPDIR ;;
        *) return 1 ;;
    esac;
    pr=${1#"$pb"/}; pd=${pr%/*};
    case "$pd" in */*) return 1 ;; ssh-?*) ;; *) return 1 ;; esac;
    pr=${pr#*/};
    case "$pr" in */*) return 1 ;; agent.?*) return 0 ;; *) return 1 ;; esac;
    };
    fail() { printf '%s' "$1"; exit; }
    valid_id() {
        case "$1" in '$'*) ;; *) return 1 ;; esac
        case "${1#?}" in ''|*[!0-9]*) return 1 ;; esac
    }
    identify() {
        address=$(tmux display-message -p -t "=$name:" '#{session_id}:#{session_name}' 2>/dev/null) || return 1
        [ "${address#*:}" = "$name" ] || return 1
        sid=${address%%:*}
        valid_id "$sid"
    }
    link_socket() {
        case "$1" in ''|*[!0-9a-f]*) fail target ;; esac
        [ "${#1}" = 32 ] || fail target
        link="$d/ta-$1"
        [ "${#link}" -le 103 ] || fail destination
        if [ -L "$link" ]; then
            t=$(readlink "$link") && p "$t" || fail target
        elif [ -e "$link" ]; then fail destination; fi
        ln -sfn "$SSH_AUTH_SOCK" "$link" || fail failed
    }
    LC_ALL=C; export LC_ALL
    name=$1; candidate=$2; modern=$3; d="$HOME/.ssh"
    [ -n "$HOME" ] || fail failed
    if { [ -e "$d" ] || [ -L "$d" ]; } && [ ! -O "$d" ]; then fail destination; fi
    if [ -e "$d/rc" ] || [ -L "$d/rc" ]; then fail rc; fi
    p "$SSH_AUTH_SOCK" && [ -S "$SSH_AUTH_SOCK" ] || fail source
    [ -d "$d" ] || (umask 077; mkdir -m 700 "$d") || [ -d "$d" ] || fail failed
    if ! identify; then
        if [ "$modern" = 0 ] && updates=$(tmux show-options -gv update-environment 2>/dev/null); then
            case " $(printf '%s' "$updates" | tr '\n\t' '  ') " in *' SSH_AUTH_SOCK '*) ;; *) fail environment ;; esac
        fi
        link_socket "$candidate"
        set -- new-session -d -s "$name" -P -F '#{session_id}'
        if [ "$modern" = 1 ]; then
            set -- "$@" -e "SSH_AUTH_SOCK=$link"
        else
            # Pre-3.2 has no new-session -e. Give only the first shell its
            # socket while retaining tmux's configured shell and default command.
            set -- "$@" /bin/sh -c '
                export SSH_AUTH_SOCK="$1"
                cmd=$("$2" display-message -p -t "$TMUX_PANE" "#{default-command}") || exit
                if [ -n "$cmd" ]; then exec "$SHELL" -c "$cmd"; else exec "$SHELL" -l; fi
            ' sh "$link" "$(command -v tmux)"
        fi
        if sid=$(SSH_AUTH_SOCK= tmux "$@" \; set-option -t "=$name:" @tessera_agent_socket "$candidate" \; set-environment -t "=$name" SSH_AUTH_SOCK "$link"); then
            valid_id "$sid" || fail failed
            printf '%s:%s' "$sid" "$candidate"; exit
        fi
        # A concurrent creator owns the first pane's link.
        [ "$(readlink "$link")" != "$SSH_AUTH_SOCK" ] || rm -f "$link"
        identify || fail failed
    fi
    # -o elects one link when two clients first enable an existing session.
    key=$(tmux set-option -oq -t "$sid:" @tessera_agent_socket "$candidate" \; show-options -v -t "$sid:" @tessera_agent_socket) || fail failed
    link_socket "$key"
    tmux set-environment -t "$sid" SSH_AUTH_SOCK "$link" >/dev/null || fail failed
    printf '%s:%s' "$sid" "$key"
    """#

    public static func sessionName(_ name: String) -> String {
        // tmux normalizes dots when creating a named session.
        name.replacingOccurrences(of: ".", with: "_")
    }

    public static func prefix(sessionTarget: String) -> String {
        let candidate = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let args = AutoTmuxCommands.singleQuoted(sessionName(sessionTarget)) + " " + candidate
        return AutoTmuxCommands.ignoreSizeProbe + "\n"
            + "tessera_agent_result=$(sh -c \(AutoTmuxCommands.singleQuoted(preparation)) sh \(args) \"$tessera_tmux_ignore_size\" 2>/dev/null) || tessera_agent_result=failed;\n"
            + #"case "$tessera_agent_result" in '$'*:*) tessera_agent_session=${tessera_agent_result%:*}; export SSH_AUTH_SOCK="$HOME/.ssh/ta-${tessera_agent_result#*:}"; tessera_agent_result=ready ;; esac; "#
            + "\nprintf '\\137\\137TESSERA_AGENT_SOCKET_%s\\137\\137\\n' \"$tessera_agent_result\";\n"
    }

    /// The numeric target still identifies the prepared session after a rename.
    public static func attachPreparedSession(sessionTarget: String, preserveInitialGeometry: Bool) -> String {
        let target = #"-t "$tessera_agent_session" \; set-option -t "${tessera_agent_session}:" mouse on"#
        let observer = preserveInitialGeometry
            ? "if [ \"$tessera_tmux_ignore_size\" = 1 ]; then exec tmux -CC attach -f ignore-size \(target); fi;\n"
            : ""
        return prefix(sessionTarget: sessionTarget)
            + "if [ \"$tessera_agent_result\" = ready ]; then\n"
            + observer + "exec tmux -CC attach \(target); fi;\n"
    }

    public static func enabled(forwarding: Bool, tmux: Bool, mosh: Bool) -> Bool {
        forwarding && tmux && !mosh
    }
}

public struct SSHAgentSocketDiagnosticScanner {
    private static let prefix = Array(SSHAgentSocket.diagnosticPrefix.utf8)
    private static let suffixes = SSHAgentSocket.outcomes.map { ($0, Array(($0 + "__").utf8)) }
    private static let overlap = prefix.count + (suffixes.map { $0.1.count }.max() ?? 0) - 1

    private var tail: [UInt8] = []
    private var reported = false

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> String? {
        guard !reported, !bytes.isEmpty else { return nil }
        let overlap = Self.overlap
        // Only the first marker-sized bytes can complete a match from the last chunk.
        if let outcome = (!tail.isEmpty ? Self.diagnostic(in: (tail + bytes.prefix(overlap))[...]) : nil)
            ?? Self.diagnostic(in: bytes[...]) {
            reported = true
            tail.removeAll()
            return outcome
        }
        if bytes.count >= overlap {
            tail = Array(bytes.suffix(overlap))
        } else {
            tail = Array((tail + bytes).suffix(overlap))
        }
        return nil
    }

    private static func diagnostic(in bytes: ArraySlice<UInt8>) -> String? {
        var remaining = bytes
        while let start = remaining.firstIndex(of: prefix[0]) {
            let candidate = remaining[start...]
            if candidate.starts(with: prefix) {
                let suffix = candidate.dropFirst(prefix.count)
                if let match = suffixes.first(where: { suffix.starts(with: $0.1) }) { return match.0 }
            }
            remaining = candidate.dropFirst()
        }
        return nil
    }
}
