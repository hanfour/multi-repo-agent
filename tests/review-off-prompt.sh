#!/usr/bin/env bash
# review-off-prompt.sh [mra-dir]: the single-pass review prompt that the mra in
# <mra-dir> (default: this checkout) builds with MRA_REVIEW_WHY unset, for a
# fixed repository whose every commit has a fixed author, date and message.
# Temporary paths are printed as <TMP> and the blob ids on the diff's index
# line as <OID>. Git and Perl settings in the caller's environment are not
# used. The model call is stubbed; nothing is read from the network.
# tests/test_review_why.sh compares this with
# tests/fixtures/review-off-prompt.golden.
set -uo pipefail

MRA_DIR="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
TMP=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/mra-off-prompt.XXXXXX")" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

WS="$TMP/ws"; P="$WS/widget"; SEED="$TMP/seed"; ORIGIN="$TMP/origin.git"
mkdir -p "$WS/.collab" "$TMP/home" "$TMP/bin"
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^GIT_')
export HOME="$TMP/home" GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
export PATH="$TMP/bin:$PATH" NO_COLOR=1 TZ=UTC LC_ALL=C
export MRA_CONFIG="$TMP/config.json" MRA_REVIEW_SENTINEL_TOKEN="MRA-REVIEW-COMPLETE"
export GIT_AUTHOR_NAME="Alice Author" GIT_AUTHOR_EMAIL="alice@example.invalid"
export GIT_COMMITTER_NAME="Alice Author" GIT_COMMITTER_EMAIL="alice@example.invalid"
unset GH_TOKEN GITHUB_TOKEN MRA_REVIEW_WHY MRA_WHY_OFFLINE MRA_REVIEW_PERSONAS
printf '#!/bin/sh\necho "gh is not available in this fixture" >&2\nexit 1\n' > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
printf '%s' '{"configVersion":2,"review":{"providerMode":"claude","primaryProvider":"claude"}}' > "$MRA_CONFIG"
printf '%s' '{"projects":{"widget":{"type":"node","deps":{},"consumedBy":[],"confidence":{}}},"gitOrg":"acme","workspace":"'"$WS"'","version":1,"lastScan":"now"}' \
  > "$WS/.collab/dep-graph.json"

commit() { GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1" git -C "$SEED" commit -q -m "$2"; }
git init -q --bare --object-format=sha1 --initial-branch=main "$ORIGIN"
git init -q --object-format=sha1 --initial-branch=main "$SEED"
mkdir -p "$SEED/src"
printf 'export function cents(x) {\n  return Math.round(x * 100);\n}\n' > "$SEED/src/money.js"
git -C "$SEED" add -A; commit 2026-01-01T10:00:00Z "Round amounts to cents (#1)"
git -C "$SEED" remote add origin "$ORIGIN"; git -C "$SEED" push -q -u origin main
git -C "$SEED" checkout -q -b modify
printf 'export function cents(x) {\n  return Math.floor(x * 100);\n}\n' > "$SEED/src/money.js"
git -C "$SEED" add -A; commit 2026-01-02T10:00:00Z "floor instead of round"
git -C "$SEED" push -q origin modify
git clone -q "$ORIGIN" "$P"
git -C "$P" remote set-url origin git@github.com:acme/widget.git

eval "$(sed -n '/^MRA_LIBS=(/,/^)/p' "$MRA_DIR/bin/mra.sh")"
for lib in "${MRA_LIBS[@]}"; do
  # shellcheck source=/dev/null
  source "$MRA_DIR/lib/${lib}.sh"
done
export MRA_REVIEW_POST_MODE=none MRA_REVIEW_PR_CONTEXT=0 MRA_REVIEW_PREMISE_CHECK=0 MRA_REVIEW_REFUTE=0 MRA_REVIEW_EMIT_JSON=1
STUB_JSON='{"status":"APPROVED","summary":"ok","comments":[]}'
review_call_model() { printf '%s' "$3" > "$TMP/prompt.txt"; printf '%s' "$STUB_JSON"; }
_review_singlepass_body() { printf '%s' "$STUB_JSON"; }
_review_pkb_auto_update() { :; }

review_project "$WS" widget --range origin/main...origin/modify --strategy standard >/dev/null 2>"$TMP/review.err"
wait 2>/dev/null || true
[[ -s "$TMP/prompt.txt" ]] || { echo "no prompt was built:" >&2; cat "$TMP/review.err" >&2; exit 1; }
TMPDIR_REAL=$TMP env -u PERL5OPT -u PERL_UNICODE -u PERLIO perl -e '
  binmode STDIN; binmode STDOUT;
  while (<STDIN>) {
    s/\Q$ENV{TMPDIR_REAL}\E/<TMP>/g;
    s/^index [0-9a-f]+\.\.[0-9a-f]+/index <OID>..<OID>/;
    print;
  }' < "$TMP/prompt.txt"
