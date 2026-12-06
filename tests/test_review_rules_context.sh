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
line_count() { awk 'END { print NR }' "$1"; }

RULES_HEADING="## Supplementary Review Rules"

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
  "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb" 2>"$TMP/missing.log")
eq "a rules setting that is not a directory leaves the context unchanged" "$BASE_CONTEXT" "$out"
eq "a rules setting that is not a directory warns once" "1" "$(line_count "$TMP/missing.log")"
has "the warning names the setting" "$(<"$TMP/missing.log")" "MRA_REVIEW_RULES_DIR"
has "the warning names the path that is not a directory" "$(<"$TMP/missing.log")" "$TMP/missing"

cwd=$(cd "$TMP" && pwd)
out=$(cd "$TMP" && MRA_REVIEW_RULES_DIR="rules-typo" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "README.md" 2>"$TMP/relative.log")
eq "a relative rules setting that resolves to nothing leaves the context unchanged" "$BASE_CONTEXT" "$out"
eq "a relative rules setting warns once even when no changed file selects rules" \
  "1" "$(line_count "$TMP/relative.log")"
has "the warning names the directory a relative setting resolved from" "$(<"$TMP/relative.log")" "$cwd"

mkdir -p "$TMP/rules-parent/taxonomy"
cp "$RULES"/*.md "$TMP/rules-parent/taxonomy/"
out=$(MRA_REVIEW_RULES_DIR="$TMP/rules-parent" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb" 2>"$TMP/parent.log")
eq "a rules directory with no rule files leaves the context unchanged" "$BASE_CONTEXT" "$out"
eq "a rules directory with no rule files warns once" "1" "$(line_count "$TMP/parent.log")"
has "the warning names the directory with no rules" "$(<"$TMP/parent.log")" "$TMP/rules-parent"
has "the warning names the layers it looked for" "$(<"$TMP/parent.log")" "rails,common"

out=$(MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append \
  "$BASE_CONTEXT" "$PROJECT" "app/models/item.rb" 2>"$TMP/rails.log")
section=${out#"$BASE_CONTEXT"}
has "Rails changes add the rules heading" "$section" "$RULES_HEADING"
has "the rules section says its categories come from defects past reviews missed" \
  "$section" "past reviews missed"
has "the rules section says the rules were written from open-source pull requests" \
  "$section" "open-source projects' pull requests"
has "the rules section says the rules are not team policy" "$section" "not team policy"
lacks "the rules section does not claim the rules come from the team's review history" \
  "$section" "past review history"
lacks "the rules section does not name the persona ruleset as the team's" "$section" "團隊規則集"
lacks "the rules section does not point at a FOCUS block the prompt lacks" "$section" "FOCUS"
lacks "the rules section carries no persona injection marker" "$section" "RULESET"
lacks "the rules section carries no do-not-edit marker" "$section" "do not edit"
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
  "$BASE_CONTEXT" "$PROJECT" "README.md" 2>"$TMP/readme.log")
eq "README-only changes add no rules section" "$BASE_CONTEXT" "$out"
eq "README-only changes with a valid rules directory log nothing" "" "$(<"$TMP/readme.log")"

# Before bash 4.4, expanding an empty array under set -u is an unbound-variable
# error that ends the review. macOS ships such a bash as /bin/bash; CI's is newer.
old_bash=/bin/bash
if [[ -x "$old_bash" ]] && "$old_bash" -c \
  '(( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) ))'; then
  rules_under_old_bash() {
    "$old_bash" -c 'set -u
      source "$1/lib/rule-schema.sh"; source "$1/lib/rule-inject.sh"; source "$1/lib/review-rules-context.sh"
      MRA_REVIEW_RULES_DIR="$2" review_rules_context_append CTX "$3" "$4"' _ \
      "$SCRIPT_DIR" "$RULES" "${2:-$PROJECT}" "$1" 2>&1
  }
  has "an old bash under set -u picks rules for a first .tsx file" "$(rules_under_old_bash src/App.tsx)" "[react-base]"
  eq "an old bash under set -u leaves a README-only change alone" "CTX" "$(rules_under_old_bash README.md)"
else
  echo "SKIP: no bash older than 4.4 at $old_bash"
fi

# A git repository holding <path> <content> pairs in one commit, whose
# directory is printed. Package manifests are read from the commit under review.
project_with() {
  local dir="$TMP/$1"; shift
  local path
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  while [[ $# -gt 1 ]]; do
    path="$dir/$1"
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$2" > "$path"
    shift 2
  done
  git -C "$dir" add -A
  git -C "$dir" -c user.email=t@t.t -c user.name=t commit -qm fixture
  printf '%s' "$dir"
}
nest_dependency='{"dependencies":{"@nestjs/core":"^10.0.0"}}'
picked_for() {
  MRA_REVIEW_RULES_DIR="$RULES" review_rules_context_append "$BASE_CONTEXT" "$@"
}

NEST_APP=$(project_with nest-app package.json "$nest_dependency")
out=$(picked_for "$NEST_APP" "src/users.controller.ts")
has "a NestJS project's controller selects NestJS rules" "$out" "[nestjs-base]"
has "a NestJS project's controller also selects common rules" "$out" "[common-base]"
lacks "a NestJS project's controller omits Rails rules" "$out" "[rails-base]"
has "a camelCase service in a single-package NestJS project selects NestJS rules" \
  "$(picked_for "$NEST_APP" "src/auth/authService.ts")" "[nestjs-base]"
if declare -F rules_under_old_bash >/dev/null; then
  has "an old bash under set -u picks NestJS rules from the package manifest" \
    "$(rules_under_old_bash src/auth/authService.ts "$NEST_APP")" "[nestjs-base]"
fi
out=$(picked_for "$NEST_APP" $'src/page.tsx\nsrc/client.js')
has "React files select React rules" "$out" "[react-base]"
has "plain JavaScript keeps common rules with React" "$out" "[common-base]"
lacks "React changes omit NestJS rules even in a NestJS package" "$out" "[nestjs-base]"

NEST_DEV=$(project_with nest-dev package.json '{"devDependencies":{"@nestjs/common":"^10.0.0"}}')
has "a package that declares @nestjs/common in devDependencies selects NestJS rules" \
  "$(picked_for "$NEST_DEV" "src/app.module.ts")" "[nestjs-base]"

ANGULAR_APP=$(project_with angular-app package.json '{"dependencies":{"@angular/core":"^17.0.0"}}')
out=$(picked_for "$ANGULAR_APP" "src/app/user.service.ts")
lacks "a .service.ts file in a project that does not declare NestJS omits NestJS rules" \
  "$out" "[nestjs-base]"
has "a .service.ts file in a project that does not declare NestJS keeps common rules" \
  "$out" "[common-base]"
out=$(picked_for "$ANGULAR_APP" $'backend/users.ts\napi/client.ts')
lacks "backend and api TypeScript without NestJS omits NestJS rules" "$out" "[nestjs-base]"
has "backend and api TypeScript without NestJS gets common rules" "$out" "[common-base]"

MONOREPO=$(project_with monorepo \
  package.json '{"private":true,"devDependencies":{"typescript":"^5.0.0"}}' \
  pnpm-workspace.yaml $'packages:\n  - apps/*' \
  apps/api/package.json "$nest_dependency" \
  apps/api-gateway/package.json '{"dependencies":{"express":"^4.0.0"}}' \
  apps/frontend/package.json '{"dependencies":{"react":"^18.0.0"}}')
out=$(picked_for "$MONOREPO" "apps/frontend/src/lib/api/http.ts")
lacks "a frontend file under an api directory omits NestJS rules when only another package declares NestJS" \
  "$out" "[nestjs-base]"
has "a frontend file under an api directory keeps common rules" "$out" "[common-base]"
has "a camelCase file in the monorepo package that declares NestJS selects NestJS rules" \
  "$(picked_for "$MONOREPO" "apps/api/src/users/usersService.ts")" "[nestjs-base]"
lacks "a package whose name extends the NestJS package's name does not inherit it" \
  "$(picked_for "$MONOREPO" "apps/api-gateway/src/proxy.ts")" "[nestjs-base]"
lacks "a root file in a monorepo does not inherit a workspace package's NestJS" \
  "$(picked_for "$MONOREPO" "scripts/release.ts")" "[nestjs-base]"

NO_WORKSPACES=$(project_with no-workspaces \
  package.json '{"private":true,"scripts":{"build":"make"}}' \
  backend/package.json "$nest_dependency" \
  frontend/package.json '{"dependencies":{"vue":"^3.0.0"}}')
has "a NestJS package no workspace list covers still selects NestJS rules" \
  "$(picked_for "$NO_WORKSPACES" "backend/src/users/usersService.ts")" "[nestjs-base]"

NEST_ROOT=$(project_with nest-root \
  package.json '{"workspaces":["packages/*"],"dependencies":{"@nestjs/core":"^10.0.0"}}' \
  packages/shared/package.json '{"name":"shared","dependencies":{"tiny-format-helper":"^1.0.0"}}' \
  packages/broken/package.json '{"name": "broken",' \
  node_modules/left-pad/package.json 'not json')
out=$(picked_for "$NEST_ROOT" "packages/shared/src/format.ts" 2>"$TMP/nest-root.log")
lacks "a package with no framework dependencies does not inherit the root's NestJS" \
  "$out" "[nestjs-base]"
has "a package with no framework dependencies keeps common rules" "$out" "[common-base]"
eq "a valid package.json that does not declare NestJS logs nothing extra" \
  "1" "$(line_count "$TMP/nest-root.log")"
out=$(picked_for "$NEST_ROOT" "packages/broken/src/index.ts" 2>"$TMP/broken.log")
lacks "a file whose package.json is not valid JSON does not inherit the root's NestJS" \
  "$out" "[nestjs-base]"
has "an invalid package.json is named in the log" "$(<"$TMP/broken.log")" "packages/broken/package.json"
has "a root file in a package that declares NestJS selects NestJS rules" \
  "$(picked_for "$NEST_ROOT" "src/main.ts" 2>"$TMP/vendored.log")" "[nestjs-base]"
lacks "an installed package's manifest is never read" "$(<"$TMP/vendored.log")" "node_modules"

git -C "$NEST_APP" rm -q package.json
git -C "$NEST_APP" -c user.email=t@t.t -c user.name=t commit -qm "drop nest"
reviewed=$(git -C "$NEST_APP" rev-parse HEAD~1)
has "the package.json of the commit under review decides, not the checkout's" \
  "$(picked_for "$NEST_APP" "src/users.controller.ts" "$reviewed")" "[nestjs-base]"
lacks "a commit with no package.json selects no NestJS rules" \
  "$(picked_for "$NEST_APP" "src/users.controller.ts" HEAD)" "[nestjs-base]"

WT_ADD=$(project_with wt-add package.json '{"dependencies":{"express":"^4.0.0"}}' src/app.ts 'export {}')
printf '%s\n' "$nest_dependency" > "$WT_ADD/package.json"
has "a working-tree review sees NestJS added to package.json and not yet committed" \
  "$(picked_for "$WT_ADD" "src/app.ts" "")" "[nestjs-base]"
lacks "a review of HEAD ignores the uncommitted package.json" \
  "$(picked_for "$WT_ADD" "src/app.ts" HEAD)" "[nestjs-base]"

WT_DROP=$(project_with wt-drop package.json "$nest_dependency" src/app.ts 'export {}')
printf '%s\n' '{"dependencies":{"express":"^4.0.0"}}' > "$WT_DROP/package.json"
lacks "a working-tree review sees NestJS removed from package.json" \
  "$(picked_for "$WT_DROP" "src/app.ts" "")" "[nestjs-base]"
rm "$WT_DROP/package.json"
out=$(picked_for "$WT_DROP" "src/app.ts" "" 2>"$TMP/wt-drop.log")
lacks "a working-tree review sees package.json deleted and not yet staged" "$out" "[nestjs-base]"
lacks "a deleted package.json is not reported as unreadable" "$(<"$TMP/wt-drop.log")" "not a readable"

WT_NEW=$(project_with wt-new package.json "$nest_dependency" web/src/page.ts 'export {}')
printf '%s\n' '{"name":"web"}' > "$WT_NEW/web/package.json"
printf 'node_modules/\n' > "$WT_NEW/.gitignore"
mkdir -p "$WT_NEW/node_modules/x" "$WT_NEW/src/sub"
printf 'not json\n' > "$WT_NEW/node_modules/x/package.json"
lacks "a working-tree review sees an untracked nested package.json" \
  "$(picked_for "$WT_NEW" "web/src/page.ts" "")" "[nestjs-base]"
out=$(cd "$WT_NEW/src/sub" && picked_for "$WT_NEW/src/sub" "src/main.ts" "" 2>"$TMP/wt-new.log")
has "a working-tree review from a subdirectory reads manifests from the repository root" \
  "$out" "[nestjs-base]"
lacks "a working-tree review never reads an ignored node_modules manifest" \
  "$(<"$TMP/wt-new.log")" "node_modules"

out=$(picked_for "$NEST_ROOT" $'app/models/user.rb\nsrc/main.ts' "$REVIEW_RULES_REVISION_UNKNOWN" \
  2>"$TMP/unknown-end.log")
has "a diff whose end is unknown still selects rules from file names" "$out" "[rails-base]"
has "a diff whose end is unknown keeps common rules" "$out" "[common-base]"
lacks "a diff whose end is unknown selects no NestJS rules" "$out" "[nestjs-base]"
has "a diff whose end is unknown says why NestJS was not decided" \
  "$(<"$TMP/unknown-end.log")" "cannot tell which revision"

VENDORED=$(project_with vendored \
  package.json '{"dependencies":{"express":"^4.0.0"}}' \
  vendor/acme/package.json "$nest_dependency" \
  web/node_modules/kit/package.json "$nest_dependency")
lacks "a file inside vendor/ never follows a vendored package.json" \
  "$(picked_for "$VENDORED" "vendor/acme/src/client.ts")" "[nestjs-base]"
lacks "a file inside node_modules never follows an installed package.json" \
  "$(picked_for "$VENDORED" "web/node_modules/kit/src/index.ts")" "[nestjs-base]"

out=$(picked_for "$PROJECT" "src/client.ts" 2>"$TMP/not-git.log")
lacks "a project git cannot list selects no NestJS rules" "$out" "[nestjs-base]"
has "a project git cannot list says so" "$(<"$TMP/not-git.log")" "could not list"

MIXED="$TMP/rules-mixed"
mkdir -p "$MIXED"
write_cited_rule() {
  local layer="$1" id="$2" sources="$3" n
  write_rule "$layer" "$id"
  for ((n = 2; n <= sources; n++)); do
    printf -- '- https://example.invalid/reviews/%s/%s\n' "$id" "$n" >> "$RULES/$id.md"
  done
  mv "$RULES/$id.md" "$MIXED/$id.md"
}
for i in 1 2 3 4; do write_cited_rule rails "rails-cited-$i" 9; done
write_cited_rule vue vue-rare 1
write_cited_rule common common-cited 5
one_rule_tokens=$(( $(_rule_char_count "$(_rule_entry_text "$MIXED/rails-cited-1.md")") / 2 ))
mixed_budget=$((one_rule_tokens * 3 + 3))
out=$(MRA_RULE_INJECT_TOKEN_BUDGET="$mixed_budget" MRA_REVIEW_RULES_DIR="$MIXED" \
  review_rules_context_append "" "$PROJECT" $'app/models/item.rb\napp/views/page.vue' 2>"$TMP/mixed.log")
has "a layer with fewer citations keeps a rule beside one with more" "$out" "[vue-rare]"
has "the layer with more citations keeps its top rule" "$out" "[rails-cited-1]"
has "a budget that fits few rules logs the layers that contributed" \
  "$(<"$TMP/mixed.log")" "layers=rails,vue,common rules="

out=$(MRA_REVIEW_RULES_DIR="$MIXED" review_rules_context_append \
  "" "$PROJECT" $'app/models/item.rb\nsrc/App.tsx' 2>"$TMP/no-react.log")
has "a picked layer with no rules in the directory is left out of the log" \
  "$(<"$TMP/no-react.log")" "layers=rails,common rules="

mkdir -p "$TMP/rules-no-common"
cp "$MIXED"/rails-cited-*.md "$TMP/rules-no-common/"
MRA_REVIEW_RULES_DIR="$TMP/rules-no-common" review_rules_context_append \
  "" "$PROJECT" "app/models/item.rb" >/dev/null 2>"$TMP/no-common.log"
has "a rules directory without common rules does not log common" \
  "$(<"$TMP/no-common.log")" "layers=rails rules=4"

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

WS="$TMP/ws"; BIN="$TMP/bin"
mkdir -p "$WS/.collab" "$WS/app/app/models" "$BIN" "$HOME/.codex"
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$HOME/.codex/auth.json"
echo '{"review":{"providerMode":"codex","allowUserOverride":false}}' > "$TMP/config.json"
echo '{"gitOrg":"x","projects":{"app":{"type":"rails","deps":{},"consumedBy":[]}}}' > "$WS/.collab/dep-graph.json"
git -C "$WS/app" init -q -b main
git -C "$WS/app" config user.email t@t.t
git -C "$WS/app" config user.name t
printf 'class Item\nend\n' > "$WS/app/app/models/item.rb"
git -C "$WS/app" add -A && git -C "$WS/app" commit -qm init
printf 'class Item\n  def total; 1; end\nend\n' > "$WS/app/app/models/item.rb"
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
cat > "$PROMPT_OUT"
echo '{"status":"APPROVED","summary":"ok","comments":[]}'
echo "===MRA-REVIEW-COMPLETE: APPROVED==="
STUB
chmod +x "$BIN/codex"

prompt_sent_to_codex() {
  rm -f "$TMP/prompt"
  env "$@" PROMPT_OUT="$TMP/prompt" MRA_REVIEW_SENTINEL_TOKEN=MRA-REVIEW-COMPLETE \
    MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 MRA_WORKSPACE="$WS" MRA_CONFIG="$TMP/config.json" \
    MRA_CODEX_BIN="$BIN/codex" bash "$SCRIPT_DIR/bin/mra.sh" review app --working --no-debate \
    >"$TMP/review.log" 2>&1 || true
  cat "$TMP/prompt" 2>/dev/null || echo "codex-not-called"
}

unset MRA_REVIEW_RULES_DIR
prompt=$(prompt_sent_to_codex)
has "a review without a rules directory still reaches codex" "$prompt" "item.rb"
lacks "a review without a rules directory sends no rules section" "$prompt" "$RULES_HEADING"

prompt=$(prompt_sent_to_codex MRA_REVIEW_RULES_DIR="$RULES")
has "a review with a rules directory sends the rules section to codex" "$prompt" "$RULES_HEADING"
lacks "rules alone are not logged as untrusted repository guidance" \
  "$(<"$TMP/review.log")" "untrusted repository review guidance loaded"
has "rules alone are logged as rules" "$(<"$TMP/review.log")" "review rules injected"
has "the rules codex receives match the changed Ruby file" "$prompt" "[rails-base]"
has "the rules codex receives include common rules" "$prompt" "[common-base]"
lacks "the rules codex receives omit layers no changed file selects" "$prompt" "[vue-base]"

git -C "$WS/app" checkout -q -- .
printf 'class User\nend\n' > "$WS/app/app/models/使用者.rb"
git -C "$WS/app" add -A && git -C "$WS/app" commit -qm user
printf 'class User\n  def name; 1; end\nend\n' > "$WS/app/app/models/使用者.rb"
prompt=$(prompt_sent_to_codex MRA_REVIEW_RULES_DIR="$RULES")
has "a change touching only a non-ASCII Ruby file sends the Rails rules" "$prompt" "[rails-base]"

git -C "$WS/app" checkout -q -- .
before_nest=$(git -C "$WS/app" rev-parse HEAD)
mkdir -p "$WS/app/src"
printf '%s\n' "$nest_dependency" > "$WS/app/package.json"
printf 'export class UsersService {}\n' > "$WS/app/src/usersService.ts"
git -C "$WS/app" add -A && git -C "$WS/app" commit -qm nest
with_nest=$(git -C "$WS/app" rev-parse HEAD)
git -C "$WS/app" checkout -q "$before_nest"
prompt=$(env MRA_REVIEW_RULES_DIR="$RULES" PROMPT_OUT="$TMP/prompt" \
  MRA_REVIEW_SENTINEL_TOKEN=MRA-REVIEW-COMPLETE MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 \
  MRA_WORKSPACE="$WS" MRA_CONFIG="$TMP/config.json" MRA_CODEX_BIN="$BIN/codex" \
  bash "$SCRIPT_DIR/bin/mra.sh" review app --range "$before_nest...$with_nest" --no-debate \
  >"$TMP/review.log" 2>&1; cat "$TMP/prompt" 2>/dev/null || echo "codex-not-called")
has "a range review reads package.json at the range's head, not the checkout" "$prompt" "[nestjs-base]"

review_range() {
  rm -f "$TMP/prompt"
  env MRA_REVIEW_RULES_DIR="$RULES" PROMPT_OUT="$TMP/prompt" \
    MRA_REVIEW_SENTINEL_TOKEN=MRA-REVIEW-COMPLETE MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 \
    MRA_WORKSPACE="$WS" MRA_CONFIG="$TMP/config.json" MRA_CODEX_BIN="$BIN/codex" \
    bash "$SCRIPT_DIR/bin/mra.sh" review app "$@" --no-debate >"$TMP/review.log" 2>&1 || true
  cat "$TMP/prompt" 2>/dev/null || echo "codex-not-called"
}
has "a --range C^! review reads package.json at C, not the checkout" \
  "$(review_range --range "$with_nest^!")" "[nestjs-base]"
has "a --range C^- review reads package.json at C, not the checkout" \
  "$(review_range --range "$with_nest^-")" "[nestjs-base]"
# git diff accepts a tree as the end of a range; its manifests are read too.
has "a range ending in a tree object reads package.json in that tree" \
  "$(review_range --range "$with_nest~1..$with_nest^{tree}")" "[nestjs-base]"
printf 'class Item\nend\n# edited\n' >> "$WS/app/app/models/item.rb"
prompt=$(review_range --range "$with_nest^@")
git -C "$WS/app" checkout -q -- .
has "a --range C^@ review of a one-parent commit, which ends at the working tree, adds rules" \
  "$prompt" "[rails-base]"

git -C "$WS/app" checkout -q "$with_nest"
printf '%s\n' '{"dependencies":{"express":"^4.0.0"}}' > "$WS/app/package.json"
git -C "$WS/app" commit -qam "drop nest"
printf '%s\n' "$nest_dependency" > "$WS/app/package.json"
printf 'export class UsersService { n = 1 }\n' > "$WS/app/src/usersService.ts"
has "a --working review reads the package.json being changed" \
  "$(review_range --working)" "[nestjs-base]"
has "a --range C review, which ends at the working tree, reads the package.json being changed" \
  "$(review_range --range "$with_nest")" "[nestjs-base]"
git -C "$WS/app" checkout -q -- .

echo "---"
echo "Passed: $pass"
echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
