#!/usr/bin/env bash
# The sanitized snapshot codex reads is now built while the prompt is
# assembled. Every codex call must still get its own snapshot of HEAD with the
# agent files and symlinks gone, and none may outlive the review.
set -euo pipefail

export MRA_REVIEW_SENTINEL_TOKEN="MRA-REVIEW-COMPLETE"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
errors=0
pass(){ echo "PASS: $1"; }
fail(){ echo "FAIL: $1"; errors=$((errors+1)); }

P="$TMP/work/project"
mkdir -p "$P/.codex" "$P/src" "$TMP/bin" "$TMP/tmp"
git -C "$P" init -q
git -C "$P" config user.email test@example.com
git -C "$P" config user.name Test
printf 'base\n' > "$P/src/app.txt"
printf 'agent rules\n' > "$P/AGENTS.md"
printf 'x\n' > "$P/.codex/config.toml"
ln -s /etc/hosts "$P/src/escape"
git -C "$P" add -A && git -C "$P" commit -qm base
base=$(git -C "$P" rev-parse HEAD)
printf 'head\n' >> "$P/src/app.txt"
git -C "$P" commit -qam head
head=$(git -C "$P" rev-parse HEAD)
printf 'uncommitted\n' >> "$P/src/app.txt"

REC="$TMP/tmp/calls"
cat > "$TMP/bin/codex" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
snap=""; prev=""
for a in "$@"; do [[ "$prev" == --add-dir ]] && snap="$a"; prev="$a"; done
listing=$(cd "$snap" && find . | LC_ALL=C sort | tr '\n' ' ')
writable=no; [[ -w "$snap/src/app.txt" ]] && writable=yes
printf '%s|%s|%s|%s\n' "$snap" "$listing" "$(tr '\n' ',' < "$snap/src/app.txt")" "$writable" >> "$CALLS"
printf '%s\n' "$CODEX_REPLY"
echo "===MRA-REVIEW-COMPLETE: $CODEX_STATUS==="
STUB
chmod +x "$TMP/bin/codex"
mkdir -p "$TMP/home/.codex"
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$TMP/home/.codex/auth.json"
echo '{"review":{"providerMode":"codex","allowUserOverride":true}}' > "$TMP/config.json"
cat > "$TMP/request.json" <<JSON
{"schema":"io.mra.integration.review-request/v1","protocolVersion":"1.0","requestId":"req-1","subject":{"checkout":"$P","project":"project","pullRequest":1,"baseSha":"$base","headSha":"$head"},"review":{"provider":"codex","strategy":"standard"}}
JSON

review() {
  rm -f "$REC"
  env TMPDIR="$TMP/tmp" HOME="$TMP/home" CALLS="$REC" CODEX_REPLY="$1" CODEX_STATUS="$(jq -r .status <<<"$1")" MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 \
    MRA_CONFIG="$TMP/config.json" MRA_CODEX_BIN="$TMP/bin/codex" \
    "$ROOT/bin/mra.sh" integration review --request "$TMP/request.json" --result "$TMP/result.json" >/dev/null 2>&1 || true
}

want_listing=". ./src ./src/app.txt "
check_calls() {
  local label="$1" min_calls="$2" n=0 snap listing content writable
  local -A seen=()
  while IFS='|' read -r snap listing content writable; do
    n=$((n + 1))
    [[ "$listing" == "$want_listing" ]] && pass "$label call $n: snapshot holds HEAD minus agent files and symlinks" \
      || fail "$label call $n: snapshot listing [$listing], want [$want_listing]"
    [[ "$content" == "base,head," ]] && pass "$label call $n: snapshot is the commit, not the working tree" \
      || fail "$label call $n: app.txt in snapshot was [$content]"
    [[ "$writable" == no ]] && pass "$label call $n: snapshot is read-only" || fail "$label call $n: snapshot file writable"
    [[ -z "${seen[$snap]+x}" ]] && pass "$label call $n: snapshot not shared with an earlier call" \
      || fail "$label call $n: reused snapshot $snap"
    seen[$snap]=1
    [[ -e "$snap" ]] && fail "$label call $n: snapshot $snap still exists after the review" \
      || pass "$label call $n: snapshot removed"
  done < "$REC"
  [[ "$n" -ge "$min_calls" ]] && pass "$label: codex called $n time(s)" || fail "$label: codex called $n time(s), want >= $min_calls"
  local left
  left=$(find "$TMP/tmp" -maxdepth 1 -name 'mra-review-*' ! -name 'mra-review-model-home*' | tr '\n' ' ')
  [[ -z "$left" ]] && pass "$label: nothing left in TMPDIR" || fail "$label: left behind: $left"
}

review '{"status":"APPROVED","summary":"ok","comments":[]}'
check_calls "clean review" 1

review '{"status":"CHANGES_REQUESTED","summary":"bug","comments":[{"path":"src/app.txt","line":1,"body":"wrong value","severity":"HIGH"}]}'
check_calls "review with a finding" 2

[[ "$errors" -eq 0 ]] && echo "PASS: snapshot prefetch tests passed" || { echo "FAIL: $errors snapshot prefetch test(s) failed"; exit 1; }
