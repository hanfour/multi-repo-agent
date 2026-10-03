#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PROJECT="$TMP/project"
RULES="$TMP/rules"
mkdir -p "$PROJECT" "$RULES" "$TMP/home"
export HOME="$TMP/home"

source "$SCRIPT_DIR/lib/corpus-targets.sh"
source "$SCRIPT_DIR/lib/rule-schema.sh"
source "$SCRIPT_DIR/lib/rule-inject.sh"
source "$SCRIPT_DIR/lib/stack-versions.sh"
source "$SCRIPT_DIR/lib/review-rules-context.sh"

errors=0; pass=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
fail() { echo "FAIL: $1"; errors=$((errors + 1)); }
has() {
  if [[ "$2" == *"$3"* ]]; then ok "$1"; else fail "$1 — missing [$3]"; fi
}
lacks() {
  if [[ "$2" != *"$3"* ]]; then ok "$1"; else fail "$1 — unexpectedly found [$3]"; fi
}
eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 — expected [$2] got [$3]"; fi
}

write_rule() {
  local layer="$1" id="$2"
  cat > "$RULES/$id.md" <<RULE
---
id: $id
layer: $layer
frameworks: []
severity_default: MEDIUM
---

## 觸發訊號
Change signal for $id.

## 判準
Apply $id when its signal is present.

## 嚴重度
MEDIUM

## 反例
Do not apply $id when its signal is absent.

## 出處
- https://example.invalid/reviews/$id
RULE
}

write_rule common common-base
write_rule rails rails-base
write_rule vue vue-base
write_rule react react-base
write_rule nestjs nestjs-base

BASE_CONTEXT=$'## Existing Review Context\n\nBASE_MARKER'

unset MRA_REVIEW_RULES_DIR
out=$(review_rules_context_append "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb")
eq "unset rules directory preserves context byte-for-byte" "$BASE_CONTEXT" "$out"

out=$(MRA_REVIEW_RULES_DIR="$TMP/missing" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb")
eq "non-directory rules setting is disabled" "$BASE_CONTEXT" "$out"

out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb" 2>"$TMP/rails.log")
has "Rails changes add the rules heading" "$out" "## Team Review Rules"
has "Rails changes include the framing paragraph" "$out" "past review history"
has "Rails changes include the Rails rule" "$out" "[rails-base]"
has "Rails changes include the common rule" "$out" "[common-base]"
lacks "Rails changes omit Vue rules" "$out" "[vue-base]"
eq "Rails layer selection is logged once" "1" "$(wc -l < "$TMP/rails.log" | tr -d '[:space:]')"
has "Rails log records layers and rule count" "$(<"$TMP/rails.log")" "layers=rails,common rules=2"

out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" $'app/page.vue\napp/models/item.rb')
has "mixed Rails and Vue changes include Rails rules" "$out" "[rails-base]"
has "mixed Rails and Vue changes include Vue rules" "$out" "[vue-base]"
has "mixed Rails and Vue changes include common rules" "$out" "[common-base]"
lacks "mixed Rails and Vue changes omit React rules" "$out" "[react-base]"

out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "README.md")
eq "README-only changes add no rules section" "$BASE_CONTEXT" "$out"

out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "src/users.controller.ts")
has "NestJS marker selects NestJS rules" "$out" "[nestjs-base]"
has "NestJS marker also selects common rules" "$out" "[common-base]"
lacks "NestJS marker omits Rails rules" "$out" "[rails-base]"

stack_versions_detect() { printf '%s\n' '- react 18.0.0 (declared)'; }
out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "backend/users.ts")
has "backend TypeScript without NestJS gets common rules" "$out" "[common-base]"
lacks "backend TypeScript without NestJS omits NestJS rules" "$out" "[nestjs-base]"

stack_versions_detect() { printf '%s\n' '- @nestjs/core 10.0.0 (declared)'; }
out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" $'api/users.ts\nclient.ts\nclient.js')
has "NestJS dependency plus an API path selects NestJS rules" "$out" "[nestjs-base]"
has "NestJS path selection includes common rules" "$out" "[common-base]"

stack_versions_detect() { printf '%s\n' '- react 18.0.0 (declared)'; }
out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" $'src/page.tsx\nsrc/client.js')
has "React files select React rules" "$out" "[react-base]"
has "plain JavaScript keeps common rules with React" "$out" "[common-base]"
lacks "React changes omit NestJS rules" "$out" "[nestjs-base]"

for i in {1..8}; do
  printf -v suffix '%02d' "$i"
  write_rule rails "rails-$suffix"
  write_rule common "common-$suffix"
done
budget=400
out=$(MRA_RULE_INJECT_TOKEN_BUDGET="$budget" MRA_REVIEW_RULES_DIR="$RULES" \
  review_rules_context_append "" "$PROJECT" "app/models/item.rb")
ids=$(printf '%s\n' "$out" | sed -n 's/^- \[\([^]]*\)\].*/\1/p')
used=0
while IFS= read -r id; do
  [[ -n "$id" ]] || continue
  tokens=$(( $(_rule_char_count "$(_rule_entry_text "$RULES/$id.md")") / 2 ))
  used=$((used + tokens))
done <<< "$ids"
(( used <= budget )) && ok "selected fixture rules stay within the shared token budget ($used/$budget)" \
  || fail "selected fixture rules exceed the shared token budget ($used/$budget)"
has "budgeted rendering includes framework rules" "$ids" "rails-"
has "budgeted rendering includes common rules" "$ids" "common-"
id_count=$(printf '%s\n' "$ids" | awk 'NF { count++ } END { print count + 0 }')
(( id_count > 1 )) \
  && ok "budgeted rendering selects from many candidate rules" \
  || fail "budgeted rendering did not select multiple candidate rules"

grep -Fq 'review_rules_context_append' "$SCRIPT_DIR/lib/review.sh" \
  && ok "review.sh appends selected rules to its context variable" \
  || fail "review.sh does not append selected rules to review context"

echo "---"
echo "Passed: $pass"
echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
