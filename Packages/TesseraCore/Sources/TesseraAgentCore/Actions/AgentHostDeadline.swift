import Foundation

/// A deadline a command sent to a host enforces there, for commands that run
/// `ps` on a timer.
///
/// A `ps` that hangs on a loaded host outlives the app's timeout, and sshd
/// keeps counting the session until the command's shell exits, even after
/// the app has closed the channel. A connection then fills sshd's limit of
/// sessions per connection (MaxSessions, 10 by default), and the host refuses
/// every new channel on it (2026-11-24, iPad to a loaded Mac: process probes
/// timed out for minutes, then the integration check's channels were refused
/// until the app reconnected).
///
/// sshd starts each channel's command in a session of its own, so the
/// command's shell leads a process group holding only this command: at the
/// deadline the watchdog kills that group (a hung `ps` and the rest of its
/// pipeline, so nothing piles up), then the shell itself, which is all it can
/// do when a login shell such as tcsh forks the command instead of becoming
/// it. `-$s` names only a group our own shell leads. The watchdog has none of
/// the channel's input or output. Run `stop` before the shell exits: it ends
/// the watchdog and its `sleep`, also when the command finishes before the
/// watchdog has started its sleep. The names `s`, `d`, `t` and `w` are the
/// watchdog's.
public enum AgentHostDeadline {
    /// Shell text to run first; it leaves the watchdog's PID in `d`. It
    /// holds under `set -eu`: the shell alone is killed only when the group
    /// kill fails, as an `||` rather than a second command `-e` could skip.
    public static func watchdog(seconds: Int) -> String {
        let deadline = max(1, seconds)
        // A TERM that arrives before `w` holds the sleep's PID is noted and
        // acted on once it does, so a fast command cannot strand the sleep.
        return "s=$$; ( t=''; trap 't=1' TERM; sleep \(deadline) & w=$!; "
            + "trap 'kill \"$w\" 2>/dev/null; exit 0' TERM; [ -z \"$t\" ] || { kill \"$w\" 2>/dev/null; exit 0; }; "
            + "wait \"$w\" && { kill -9 -\"$s\" 2>/dev/null || kill -9 \"$s\" 2>/dev/null; } ) "
            + "</dev/null >/dev/null 2>&1 & d=$!; "
    }

    /// Ends the watchdog on the normal path.
    public static let stop = "kill \"$d\" 2>/dev/null"
}
