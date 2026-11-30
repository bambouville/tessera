#!/usr/bin/env bash
# Opt-in, app-user-only Linux proof for the shared document-review host scripts.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"
require_command swift
require_command python3
require_command ssh
load_fixture_config
[[ "$TESSERA_FIXTURE_APP_PORT" == 2222 ]] || die 'document review lane requires the app SSH port 2222'
[[ "$TESSERA_FIXTURE_USER" != root && "$TESSERA_FIXTURE_USER" != "$TESSERA_FIXTURE_CONTROL_USER" ]] \
  || die 'document review lane requires the unprivileged app user'
app_key="$FIXTURE_STATE/client_ed25519"
[[ -r "$app_key" && -s "$TESSERA_FIXTURE_APP_KNOWN_HOSTS" ]] \
  || die 'existing app key and app_known_hosts are required; this lane never provisions credentials'
# Refuse an accidentally substituted control identity, including symlinks/hardlinks.
[[ ! "$app_key" -ef "$TESSERA_FIXTURE_CONTROL_KEY" ]] || die 'app key must differ from the control key'
ssh_argv=("$(command -v ssh)" -F /dev/null -i "$app_key" -p 2222
  -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15
  -o ServerAliveInterval=5 -o ServerAliveCountMax=3
  -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$TESSERA_FIXTURE_APP_KNOWN_HOSTS"
  "$TESSERA_FIXTURE_USER@$TESSERA_FIXTURE_STABLE_HOST")
# JSON argv is passed directly to Foundation.Process by XCTest. No eval, sh -c,
# or word splitting on the local side. Only ONE command argument is appended.
export TESSERA_DOCUMENT_REVIEW_LIVE_SSH
TESSERA_DOCUMENT_REVIEW_LIVE_SSH="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${ssh_argv[@]}")"
remote=''
log_dir="$(mktemp -d "$FIXTURE_OUT/document-review-host.XXXXXXXX")"
log="$log_dir/swift-test.log"
cleanup() {
  local status=$?
  fail_closed_status "$status" || status=1
  if [[ -n "$remote" ]]; then
    if ! "${ssh_argv[@]}" "/bin/sh -c 'test ! -L \"$remote\" && rm -rf -- \"$remote\"'"; then
      printf 'error: remote cleanup failed; retained root: %s\n' "$remote" >&2
      status=1
    fi
  fi
  printf '[integration] document review evidence: %s\n' "$log_dir"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# GNU mktemp creates an exclusive, mode-700 run root; no shared review root is
# read or written. Install cleanup before connecting, including failure paths.
remote="$("${ssh_argv[@]}" "/bin/sh -c 'umask 077; mktemp -d /tmp/tessera-document-review-host.XXXXXXXX'")"
[[ "$remote" =~ ^/tmp/tessera-document-review-host\.[A-Za-z0-9]{8}$ ]] || {
  remote=''
  die 'fixture returned an invalid remote scratch root'
}
export TESSERA_DOCUMENT_REVIEW_LIVE_ROOT="$remote"
note "document review: stable Linux fixture, app user, root $remote; expected 10 tests, zero skips"
cd "$REPO_ROOT"
swift test --package-path Packages/TesseraCore --filter DocumentReviewLiveHostTests 2>&1 | tee "$log"
python3 - "$log" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
# Count individual XCTest results, not the duplicated suite summaries or the
# separate Swift Testing runner's '0 tests'. Missing/duplicate cases fail closed.
results = re.findall(r"Test Case '-\[TesseraArtifactsCoreTests\.DocumentReviewLiveHostTests (test\w+)\]' (passed|failed|skipped)", text)
# Linux XCTest uses 'Module.Class.testMethod' instead of ObjC method notation.
results += re.findall(r"Test Case '(?:TesseraArtifactsCoreTests\.)?DocumentReviewLiveHostTests\.(test\w+)' (passed|failed|skipped)", text)
expected = {
    "testBinaryCRLFAndNoFinalNewlineRoundTrips",
    "testMaximumSourceAndUnicodeIdentity",
    "testEmptyLoadWithTMPDIRSetAndUnset",
    "testCumulativeSaveAndStaleBase",
    "testConcurrentSavesExposeOnlyCompleteWinner",
    "testKilledWriterLockRecoveryOnLinux",
    "testMissingHolderOldLockRecovers",
    "testMissingHolderFreshLockBlocks",
    "testSymlinkedLockAndBundleRefused",
    "testAvailableLoginShells",
}
if (len(results) != 10 or {name for name, _ in results} != expected
        or any(status != "passed" for _, status in results)
        or not re.search(r"Executed 10 tests, with 0 failures", text)
        or re.search(r"\b[1-9]\d* tests? skipped\b", text)
        or "DOCUMENT_REVIEW_LOGIN_SHELLS ran=" not in text):
    sys.exit("document review lane requires exactly 10 expected passing XCTest cases, zero skips, and shell inventory; inspect " + sys.argv[1])
print("document review host lane: 10 tests passed, zero skips")
PY
script_completed=1
