#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/rules"

errors=0; pass=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
fail() { echo "FAIL: $1"; errors=$((errors + 1)); }
has() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else fail "$1 — missing [$3] in [$2]"; fi
}

for layer in rails common; do
  cat > "$TMP/rules/$layer-base.md" <<RULE
---
id: $layer-base
layer: $layer
frameworks: []
severity_default: MEDIUM
---

## 觸發訊號
Signal.

## 判準
Apply when present.

## 嚴重度
MEDIUM

## 反例
Not when absent.

## 出處
- https://example.invalid/reviews/$layer-base
RULE
done

REPO="$TMP/repo"
mkdir -p "$REPO/app"
git -C "$REPO" init -q -b main
printf 'class Item\nend\n' > "$REPO/app/item.rb"
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t.t -c user.name=t commit -qm a
base=$(git -C "$REPO" rev-parse HEAD)
printf 'class Item\n  def total; 1; end\nend\n' > "$REPO/app/item.rb"
git -C "$REPO" add -A && git -C "$REPO" -c user.email=t@t.t -c user.name=t commit -qm b
head=$(git -C "$REPO" rev-parse HEAD)
missing=0000000000000000000000000000000000000000
printf '%s\t%s\t%s\n' "$REPO" "$base" "$head" "$REPO" "$missing" "$head" "$REPO" "$base" "$missing" \
  > "$TMP/rows.tsv"

replay_with() {
  "$1" "$SCRIPT_DIR/scripts/rules-selection-replay.sh" --before-ref HEAD --rules "$TMP/rules" \
    "$TMP/rows.tsv" >"$TMP/out.tsv" 2>"$TMP/err.log"
}

if replay_with bash; then fail "a replay with an error row exits zero"; else ok "a replay with an error row exits non-zero"; fi
summary=$(<"$TMP/err.log")
has "a readable row reports the layers both sides pick" "$(head -1 "$TMP/out.tsv")" $'rails,common\trails-base common-base\tsame'
has "a row whose diff fails is printed as an error" "$(sed -n 2p "$TMP/out.tsv")" $'ERROR\tbefore: git diff failed'
has "a row whose head cannot be read is printed as an error" "$(sed -n 3p "$TMP/out.tsv")" $'ERROR\tmanifests:'
has "failed rows are counted as errors, not as same" "$summary" "rows=3 same=1 changed=0 errors=2"

head -1 "$TMP/rows.tsv" > "$TMP/clean.tsv"
if bash "$SCRIPT_DIR/scripts/rules-selection-replay.sh" --before-ref HEAD --rules "$TMP/rules" \
  "$TMP/clean.tsv" >"$TMP/clean.out" 2>"$TMP/clean.err"; then
  ok "a replay with no error rows exits zero"
else
  fail "a replay with no error rows exits non-zero: $(<"$TMP/clean.err")"
fi

LOST="$TMP/lost"
mkdir -p "$LOST/a" "$LOST/b"
git -C "$LOST" init -q -b main
printf '{"name":"a"}\n' > "$LOST/a/package.json"
printf '{"name":"b"}\n' > "$LOST/b/package.json"
printf 'class Item\nend\n' > "$LOST/item.rb"
git -C "$LOST" add -A && git -C "$LOST" -c user.email=t@t.t -c user.name=t commit -qm a
lost_base=$(git -C "$LOST" rev-parse HEAD)
printf 'class Item\n  def total; 1; end\nend\n' > "$LOST/item.rb"
git -C "$LOST" add -A && git -C "$LOST" -c user.email=t@t.t -c user.name=t commit -qm b
lost_head=$(git -C "$LOST" rev-parse HEAD)
lost_blob=$(git -C "$LOST" rev-parse "$lost_head:a/package.json")
rm -f "$LOST/.git/objects/${lost_blob:0:2}/${lost_blob:2}"
printf '%s\t%s\t%s\n' "$LOST" "$lost_base" "$lost_head" > "$TMP/rows.tsv"
replay_with bash || true
has "a row whose first manifest cannot be read is an error even when a later one can" \
  "$(<"$TMP/out.tsv")" $'ERROR\tmanifests:'
has "a row with an unreadable first manifest is counted as an error" \
  "$(<"$TMP/err.log")" "rows=1 same=0 changed=0 errors=1"
printf '%s\t%s\t%s\n' "$REPO" "$base" "$head" "$REPO" "$missing" "$head" "$REPO" "$base" "$missing" \
  > "$TMP/rows.tsv"

old_bash=/bin/bash
if [[ -x "$old_bash" ]] && "$old_bash" -c '(( BASH_VERSINFO[0] < 4 ))'; then
  replay_with "$old_bash" || true
  has "bash 3 reports the same summary" "$(<"$TMP/err.log")" "rows=3 same=1 changed=0 errors=2"
else
  echo "SKIP: no bash older than 4 at $old_bash"
fi

echo "---"
echo "Passed: $pass"
echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
