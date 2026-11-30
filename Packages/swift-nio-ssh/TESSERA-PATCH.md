# Tessera's SwiftNIO SSH patch

Base: the supplied, unmodified Apple `swift-nio-ssh` 0.15.0 archive
(revision `3ec281496f28a3b6581afd946b759e2642f5cd8d`). Apache-2.0;
`LICENSE.txt`, upstream copyright headers and the full upstream tests remain.
The supplied archive contains no NOTICE file.

Modified files carry a Tessera change notice in their headers.

Changed upstream files:

- `Sources/NIOSSH/SSHMessages.swift`: encode/decode the payload-free
  `auth-agent@openssh.com` channel type and `auth-agent-req@openssh.com` request.
- `Sources/NIOSSH/Child Channels/SSHChannelType.swift`: expose `.authAgent` and
  map it to/from channel-open messages.
- `Sources/NIOSSH/Child Channels/ChildChannelUserEvents.swift`: expose typed
  `AgentForwardingRequest`, map both directions. Replies use upstream's ordered
  `ChannelSuccessEvent` / `ChannelFailureEvent`; applications must correlate
  them with their request rather than treating a write promise as acceptance.
- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: translate the new
  outbound event using the existing child state machine and multiplexer.
- `Sources/NIOSSHServer/main.swift`: keep the sample server's switch exhaustive;
  reject agent channels (this example does not implement an agent).
- `Tests/NIOSSHTests/SSHMessagesTests.swift`: round trips and all partial reads
  for the type/request, including want-reply variants and typed event mapping.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: cover the new type for
  local/remote child options and send a request through the embedded child,
  verifying success/failure events reach its handler.

Added file: this patch inventory. No dependency, cryptographic, authentication or generic-request changes are made
upstream. Receive-window limits below apply only to opted-in agent channels. The revocable write addition below aborts a transport
when buffered data loses authority. Forwarding
permission, request correlation, channel limits and application policy belong
in Citadel and the apps. Rebase by applying these explicit cases to a fresh
upstream source archive, retaining its tests/licences, then running the complete
package suite and Citadel's regression suite.

Validation in this worktree: the complete embedded package suite passed
**360 tests, 0 failures**, using local cached dependencies and `swift test
--disable-sandbox --skip-update --disable-automatic-resolution`. Live sshd and
application/device acceptance remain coordinator work.

Third-pass transmission hardening:
- `Sources/NIOSSH/Child Channels/SSHChannelData.swift`: optional revocable write
  authorization, identity equality and propagation through fragment splitting.
- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: recheck authorization on
  every window-controlled fragment; revoke by aborting parent before child CLOSE.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: revoked zero/partial
  window writes never resume when the server adds credit.

Fourth-pass hostile flow-control hardening:
- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: reject zero peer packet
  sizes for every channel before inbound acceptance/outbound activation. Accept
  every positive size, including agent channels. Fail a write if fragmentation cannot make
  progress. Drop empty ordinary/extended data after state validation, before
  receive-queue retention or credit accounting. Ordinary nonempty entries each
  consume receive-window credit; the agent-specific queue is bounded below.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: invalid packet sizes in
  both directions, maximum replies at positive packet sizes, trickle credit (one nonempty byte per packet), and 20000 empty packets
  with reads paused followed by real frames in order.


Fifth-pass compatibility, buffering and scheduling:
- `Sources/NIOSSH/Child Channels/ChildChannelOptions.swift`: initializer-only
  `agentForwardingBuffering` option, valid only for agent channels and before
  publishing OPEN/CONFIRMATION's receive window.
- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: option advertises 262148
  bytes of receive credit and coalesces agent input into one owned buffer with
  that byte cap (allocator backing <=524288 bytes). Extended data fails; empty
  data remains dropped. Teardown discards agent input instead of delivering it
  late. Ordinary channel buffering/window sizing is unchanged. Agent writes
  yield every 256 fragments, stop for parent backpressure and resume even when
  composite child writability stays false; continuation scheduling is coalesced.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: real OpenSSH 16384 and
  Dropbear 32759 packet sizes, size 1, full ordered maximum replies; separate
  zero-open rejection and independently invoked production progress guard;
  four paused channels receiving 1000000 one-byte packets each; honest maximum
  frame assembled from one-byte packets; burst cancellation, parent backpressure
  and marked/unflushed-write ordering.

There is no packet-size floor. A 262148-byte reply at size 1 needs 262148 data
messages. Fragmentation is linear: ByteBuffer slices and circular-buffer
operations do not copy a shrinking remainder. Agent bursts are 256 messages so
expired drain deadlines/cancellation can run between them; local parent credit
also stops the pump. Citadel enables the option before acceptance and caps agent
channels device-wide at 4, across connections. It retains slots until teardown.

Sixth-pass incomplete assembly ownership:
- `Sources/NIOSSH/Child Channels/ChildChannelUserEvents.swift`: local-only
  `SSHAgentFrameBoundary` acknowledgement. It is never a remote request.
- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: one absolute 30-second
  assembly timer starts on the first nonempty agent byte, before a paused read.
  It survives delivery into Core and is cancelled only at a fully consumed frame
  boundary (empty NIO queue and Core reader), or teardown. It is not renewed by
  fragments or by moving bytes between layers. A pipelined partial tail inherits
  the earlier assembly interval conservatively; serialized requests get a fresh
  interval. Ordinary channels have no such timer.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: zero-credit and drained
  partial inputs expire once at 30 seconds despite a later fragment; no late
  delivery; an honest split completes and its boundary ACK cancels the timer.

## Live verification follow-up

- `Sources/NIOSSH/Child Channels/SSHChildChannel.swift`: at the 30-second incomplete-agent-frame deadline, discard pending input and initiate child CLOSE through the pipeline. A cooperative server retains its shell. The child remains counted until peer CLOSE; an unanswered CLOSE still errors after 15 seconds, allowing Tessera's handler to abort the owning transport. Ignore further agent data after sending CLOSE.
- `Tests/NIOSSHTests/ChildChannelMultiplexerTests.swift`: require a CLOSE at assembly expiry, no late input, permit lifetime through acknowledgement, and the 15-second unanswered-CLOSE fallback.
- Offline seventh-pass validation: 361 tests, zero failures (the initial run before adding the extra fallback case was 360, zero failures).
