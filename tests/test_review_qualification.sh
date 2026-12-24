#!/usr/bin/env bash
# The qualification record: which ways of reviewing an approve may rest on.
#
# An approve depended on the provider's name: codex yes, claude behind a switch.
# Measured on 35 reviews that carried an accepted finding, one reviewer passed
# 21 and 23 of them; the other had never been measured at all. The record ties
# an approve to a measurement, and stops counting when the reviewer it measured
# is no longer the one running.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MRA_DIR="$ROOT"
source "$ROOT/lib/review-eval.sh"
source "$ROOT/lib/review-qualification.sh"
EVAL="$ROOT/scripts/review-eval.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
export MRA_REVIEW_QUALIFICATIONS="$TMP/qualifications.json"

# ---------- the fingerprint follows the files that decide what a review says ----------
T="$TMP/tree"; mkdir -p "$T/lib" "$T/agents/personas" "$T/agents/review-rules/taxonomy"
echo prompt > "$T/lib/review-prompt.sh"; echo eval > "$T/lib/review-eval.sh"; echo q > "$T/lib/review-qualification.sh"
echo other > "$T/lib/doctor.sh"; echo persona > "$T/agents/personas/a.md"; echo rule > "$T/agents/review-rules/taxonomy/r.md"
f0=$(review_reviewer_fingerprint "$T")
[[ "$f0" =~ ^[0-9a-f]{64}$ ]] && ok "a fingerprint is a sha256" || fail "fingerprint: '$f0'"
eq "the same tree gives the same fingerprint" "$(review_reviewer_fingerprint "$T")" "$f0"
echo changed > "$T/lib/doctor.sh"; echo changed > "$T/lib/review-eval.sh"; echo changed > "$T/lib/review-qualification.sh"
eq "unrelated code and the measuring code leave it alone" "$(review_reviewer_fingerprint "$T")" "$f0"
echo changed > "$T/lib/review-prompt.sh"; f1=$(review_reviewer_fingerprint "$T")
[[ "$f1" != "$f0" ]] && ok "a change to review code changes it" || fail "review code change kept the fingerprint"
echo changed > "$T/agents/personas/a.md"; f2=$(review_reviewer_fingerprint "$T")
[[ "$f2" != "$f1" ]] && ok "a change to a persona changes it" || fail "persona change kept the fingerprint"
echo changed > "$T/agents/review-rules/taxonomy/r.md"; f3=$(review_reviewer_fingerprint "$T")
[[ "$f3" != "$f2" ]] && ok "a change to a review rule changes it" || fail "rule change kept the fingerprint"
mv "$T/lib/review-prompt.sh" "$T/lib/review-renamed.sh"
[[ "$(review_reviewer_fingerprint "$T")" != "$f3" ]] && ok "a renamed file changes it" || fail "rename kept the fingerprint"

echo x > "$T/lib/review-prompt.sh"; fe=$(review_reviewer_fingerprint "$T")
[[ "$(MRA_REVIEW_REFUTE=1 review_reviewer_fingerprint "$T")" != "$fe" ]] && ok "a review setting in the environment changes it" || fail "MRA_REVIEW_REFUTE kept the fingerprint"
eq "the evaluation's own settings leave it alone" "$(MRA_REVIEW_EVAL_TIMEOUT=9 MRA_REVIEW_QUALIFICATIONS=/x MRA_REVIEW_WHY=1 review_reviewer_fingerprint "$T")" "$fe"
echo '{"review":{"models":{"codex":"a"},"codexReasoningEffort":"max","personas":false}}' > "$TMP/fc.json"
fc=$(MRA_CONFIG="$TMP/fc.json" review_reviewer_fingerprint "$T")
echo '{"review":{"models":{"codex":"b"},"codexReasoningEffort":"low","personas":false}}' > "$TMP/fc.json"
eq "the model and effort are not part of it: a record compares them itself" "$(MRA_CONFIG="$TMP/fc.json" review_reviewer_fingerprint "$T")" "$fc"
echo '{"review":{"models":{"codex":"b"},"codexReasoningEffort":"low","personas":true}}' > "$TMP/fc.json"
[[ "$(MRA_CONFIG="$TMP/fc.json" review_reviewer_fingerprint "$T")" != "$fc" ]] && ok "another review setting in the configuration changes it" || fail "config change kept the fingerprint"
review_reviewer_fingerprint "$TMP/no-such-dir" >/dev/null; eq "a tree that cannot be read has no fingerprint" "$?" 1

# ---------- qualify ----------
C1=1111111111111111111111111111111111111111
entry() { jq -cn --arg pr "$1" --arg split "$2" --arg label "$3" --arg c "$C1" \
  '{repo:"acme/app", pr:($pr|tonumber), commit:$c, split:$split, items:[{path:"a.rb", line:1, sev:"HIGH", label:$label, comment_id:1}]}'; }
{ entry 1 tune accepted; entry 2 tune accepted; entry 3 tune rejected
  entry 4 holdout accepted; entry 5 holdout accepted; entry 6 holdout rejected; } | jq -s . > "$TMP/sample.json"
# batch <dir> <provider> <model> <fingerprint> <v1..v6>
batch() {
  local dir="$1" provider="$2" model="$3" fp="$4" n=1 v; shift 4; mkdir -p "$dir"
  [[ "$provider" == "-" ]] || jq -cn --arg p "$provider" --arg m "$model" --arg fp "$fp" \
    '{schema:"io.mra.review-eval.method/v1", fingerprint:$fp, setting:{provider:$p, model:$m, effort:null}}' > "$dir/method.json"
  for v in "$@"; do
    mkdir -p "$dir/acme__app-$n-${C1:0:12}"
    jq -cn --arg v "$v" '{analysis:{status:"complete",verdict:$v},findings:[]}' > "$dir/acme__app-$n-${C1:0:12}/result.json"
    n=$((n+1))
  done
}
FP=aaaa; R="$TMP/runs"
batch "$R/good1" codex m1 $FP  block block pass  block block pass
batch "$R/good2" codex m1 $FP  block block block block block pass
rec=$(review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/good2"); rc=$?
eq "no wrong pass in either pass on either split qualifies" "$rc" 0
eq "the record says so" "$(jq -c '[.qualified, .method.primary.provider, .method.primary.model, .method.confirm, .fingerprint, .maxWrongPassRate]' <<<"$rec")" '[true,"codex","m1",null,"aaaa",0]'
eq "it keeps both passes of both splits" "$(jq -c '[.metrics.tune[].wrongPass, .metrics.holdout[].wrongPass, .metrics.tune[0].withBlocker]' <<<"$rec")" '[0,0,0,0,2]'
eq "it is written to the file" "$(jq -c '[.schema, (.records | length), .records[0].qualified]' "$MRA_REVIEW_QUALIFICATIONS")" '["io.mra.review-qualification/v1",1,true]'
[[ "$(jq -r '.records[0].sample' "$MRA_REVIEW_QUALIFICATIONS")" =~ ^[0-9a-f]{64}$ ]] && ok "it names the sample it was measured on" || fail "no sample hash"

batch "$R/bad2" codex m1 $FP  block block pass  pass block pass
rec=$(review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/bad2"); rc=$?
eq "one wrong pass in one pass on one split does not qualify" "$rc" 1
eq "the same method's record is replaced, not added" "$(jq -c '[(.records | length), .records[0].qualified]' "$MRA_REVIEW_QUALIFICATIONS")" '[1,false]'
review_qualify "$TMP/sample.json" 0.5 "$R/good1" "$R/bad2" >/dev/null; eq "a limit it stays within qualifies" "$?" 0

batch "$R/claude1" claude sonnet $FP  pass block pass  block pass pass
batch "$R/claude2" claude sonnet $FP  block pass pass  pass block pass
review_qualify "$TMP/sample.json" 0 "$R/claude1" "$R/claude2" >/dev/null; eq "a reviewer that passes blockers does not qualify alone" "$?" 1
rec=$(review_qualify "$TMP/sample.json" 0 "$R/claude1" "$R/claude2" "$R/good1" "$R/good2"); rc=$?
eq "confirmed by a second reviewer that blocked them, it does" "$rc" 0
eq "the record names the confirming reviewer" "$(jq -c '[.method.primary.provider, .method.confirm.provider, .method.confirm.model, (.confirmRuns | length)]' <<<"$rec")" '["claude","codex","m1",2]'
eq "each method keeps its own record" "$(jq -c '[.records[] | [.method.primary.provider, (.method.confirm.provider? // null), .qualified]]' "$MRA_REVIEW_QUALIFICATIONS")" '[["codex",null,true],["claude",null,false],["claude","codex",true]]'

before=$(cat "$MRA_REVIEW_QUALIFICATIONS")
batch "$R/nostamp" - - -  block block pass block block pass
out=$(review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/nostamp" 2>&1); eq "a batch that does not say what it measured is refused" "$?" 2
[[ "$out" == *method.json* ]] && ok "it says what is missing" || fail "no reason given ($out)"
batch "$R/othermodel" codex m2 $FP  block block pass block block pass
review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/othermodel" >/dev/null 2>&1; eq "two passes on different models are refused" "$?" 2
batch "$R/othercode" codex m1 bbbb  block block pass block block pass
review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/othercode" >/dev/null 2>&1; eq "two passes on different review code are refused" "$?" 2
batch "$R/c-othercode1" codex m1 bbbb  block block pass block block pass
batch "$R/c-othercode2" codex m1 bbbb  block block pass block block pass
review_qualify "$TMP/sample.json" 0 "$R/claude1" "$R/claude2" "$R/c-othercode1" "$R/c-othercode2" >/dev/null 2>&1; eq "confirming runs on different review code are refused" "$?" 2
review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/good1" >/dev/null 2>&1; eq "one batch given as both passes is refused" "$?" 2
review_qualify "$TMP/sample.json" 0 "$R/claude1" "$R/claude2" "$R/good1" "$R/good1" >/dev/null 2>&1; eq "one batch given as both confirming passes is refused" "$?" 2
batch "$R/good3" codex m1 $FP  block block pass block block pass
review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/good2" "$R/good3" "$R/bad2" >/dev/null 2>&1; eq "a reviewer confirming itself is refused" "$?" 2
batch "$R/unnamed1" codex "" $FP  block block pass block block pass
batch "$R/unnamed2" codex "" $FP  block block pass block block pass
for d in "$R/unnamed1" "$R/unnamed2"; do jq -c '.setting.model = null' "$d/method.json" > "$d/m" && mv "$d/m" "$d/method.json"; done
out=$(review_qualify "$TMP/sample.json" 0 "$R/unnamed1" "$R/unnamed2" 2>&1); eq "a batch on a model that is not named is refused" "$?" 2
[[ "$out" == *review.models* ]] && ok "it says how to name the model" || fail "no way forward ($out)"
batch "$R/hole" codex m1 $FP  block block pass block block
review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/hole" >/dev/null 2>&1; eq "a batch that is not data is refused" "$?" 3
eq "a refused qualification leaves the file as it was" "$(cat "$MRA_REVIEW_QUALIFICATIONS")" "$before"

{ entry 1 tune rejected; entry 2 tune rejected; entry 3 tune rejected
  entry 4 holdout accepted; entry 5 holdout accepted; entry 6 holdout rejected; } | jq -s . > "$TMP/sample-thin.json"
MRA_REVIEW_QUALIFICATIONS="$TMP/thin.json" review_qualify "$TMP/sample-thin.json" 1 "$R/good1" "$R/good2" >/dev/null
eq "a split with nothing to block was not measured, so it does not qualify" "$?" 1

echo 'not json' > "$TMP/broken.json"
MRA_REVIEW_QUALIFICATIONS="$TMP/broken.json" review_qualify "$TMP/sample.json" 0 "$R/good1" "$R/good2" >/dev/null 2>&1
eq "a file that is not a qualification file is refused" "$?" 2
eq "and left as it is" "$(cat "$TMP/broken.json")" "not json"

# ---------- command line ----------
MRA_REVIEW_QUALIFICATIONS="$TMP/cli.json" "$EVAL" qualify --sample "$TMP/sample.json" --runs "$R/claude1" "$R/claude2" --confirm-runs "$R/good1" "$R/good2" --max-wrong-pass-rate 0 >/dev/null
eq "qualify exits 0 when qualified" "$?" 0
MRA_REVIEW_QUALIFICATIONS="$TMP/cli.json" "$EVAL" qualify --sample "$TMP/sample.json" --runs "$R/claude1" "$R/claude2" --max-wrong-pass-rate 0 >/dev/null
eq "qualify exits 1 when not" "$?" 1
"$EVAL" qualify --sample "$TMP/sample.json" --runs "$R/good1" "$R/good2" >/dev/null 2>&1; eq "qualify without a limit is a usage error" "$?" 2
"$EVAL" qualify --sample "$TMP/sample.json" --runs "$R/good1" "$R/good2" --max-wrong-pass-rate 2 >/dev/null 2>&1; eq "a limit above 1 is a usage error" "$?" 2

# ---------- describe: what the running mra reports ----------
cat > "$TMP/config.json" <<'JSON'
{"configVersion":2,"review":{"providerMode":"codex","models":{"codex":"m1","claude":"sonnet"},"codexReasoningEffort":"max"}}
JSON
describe() { MRA_CONFIG="$TMP/config.json" MRA_REVIEW_QUALIFICATIONS="$1" "$ROOT/bin/mra.sh" integration describe --json 2>/dev/null; }
d=$(describe "$TMP/absent.json")
REAL=$(MRA_CONFIG="$TMP/config.json" review_reviewer_fingerprint "$ROOT")
eq "describe reports the reviewer's fingerprint" "$(jq -r '.reviewer.fingerprint' <<<"$d")" "$REAL"
eq "and each provider's setting" "$(jq -c '.reviewer.settings | [.codex.model, .codex.effort, .claude.model, .claude.effort]' <<<"$d")" '["m1","max","sonnet",null]'
eq "without a qualification file it says nothing about approve" "$(jq -r 'has("approvalMethods")' <<<"$d")" false
eq "the rest of the document is unchanged" "$(jq -c '[.schema, .protocolVersion, .providers]' <<<"$d")" '["io.mra.integration.capabilities/v1","1.0",["codex","claude"]]'

# records <file> <json-array-of-[primary-provider, primary-model, primary-effort, confirm-or-null, fingerprint, qualified]>
records() { jq -n --argjson rows "$2" '{schema:"io.mra.review-qualification/v1", records: [ $rows[] |
  { method: {primary: {provider: .[0], model: .[1], effort: .[2]}, confirm: .[3]}, fingerprint: .[4], qualified: .[5] } ]}' > "$1"; }
CODEX='{"provider":"codex","model":"m1","effort":"max"}'
records "$TMP/q1.json" "[[\"codex\",\"m1\",\"max\",null,\"$REAL\",true]]"
eq "a qualified record of this reviewer is reported" "$(describe "$TMP/q1.json" | jq -c '.approvalMethods')" '[{"primary":"codex","confirm":null}]'
records "$TMP/q2.json" "[[\"claude\",\"sonnet\",null,$CODEX,\"$REAL\",true]]"
eq "so is one that needs a confirming reviewer" "$(describe "$TMP/q2.json" | jq -c '.approvalMethods')" '[{"primary":"claude","confirm":"codex"}]'
records "$TMP/q3.json" "[[\"codex\",\"m1\",\"max\",null,\"$REAL\",false]]"
eq "a record that did not qualify is not" "$(describe "$TMP/q3.json" | jq -c '.approvalMethods')" '[]'
records "$TMP/q4.json" "[[\"codex\",\"m1\",\"max\",null,\"0000\",true]]"
eq "a record of other review code is not" "$(describe "$TMP/q4.json" | jq -c '.approvalMethods')" '[]'
records "$TMP/q5.json" "[[\"codex\",\"m0\",\"max\",null,\"$REAL\",true]]"
eq "a record of another model is not" "$(describe "$TMP/q5.json" | jq -c '.approvalMethods')" '[]'
records "$TMP/q6.json" "[[\"codex\",\"m1\",\"high\",null,\"$REAL\",true]]"
eq "a record of another reasoning effort is not" "$(describe "$TMP/q6.json" | jq -c '.approvalMethods')" '[]'
records "$TMP/q7.json" "[[\"claude\",\"sonnet\",null,{\"provider\":\"codex\",\"model\":\"m0\",\"effort\":\"max\"},\"$REAL\",true]]"
eq "a record whose confirming reviewer ran another model is not" "$(describe "$TMP/q7.json" | jq -c '.approvalMethods')" '[]'
jq -n --arg fp "$REAL" '{schema:"io.mra.review-qualification/v1", records:["text", {qualified:true, fingerprint:$fp}, {qualified:true, fingerprint:$fp, method:{primary:{provider:null,model:"m1",effort:"max"},confirm:null}}, {qualified:true, fingerprint:$fp, method:{primary:{provider:"codex",model:"m1",effort:"max"},confirm:{model:"m1"}}}, {qualified:"true", fingerprint:$fp, method:{primary:{provider:"codex",model:"m1",effort:"max"},confirm:null}}]}' > "$TMP/q8.json"
eq "records that cannot be read in full are not listed, and describe still answers" "$(describe "$TMP/q8.json" | jq -c '[.approvalMethods, .protocolVersion]')" '[[],"1.0"]'
echo '{"configVersion":2,"review":{"providerMode":"codex","models":{"claude":"sonnet"}}}' > "$TMP/config-unnamed.json"
records "$TMP/q9.json" "[[\"codex\",null,null,null,\"$(MRA_CONFIG="$TMP/config-unnamed.json" review_reviewer_fingerprint "$ROOT")\",true]]"
eq "a record on a model that is not named is never listed" "$(MRA_CONFIG="$TMP/config-unnamed.json" MRA_REVIEW_QUALIFICATIONS="$TMP/q9.json" "$ROOT/bin/mra.sh" integration describe --json 2>/dev/null | jq -c '[.reviewer.settings.codex.model, .approvalMethods]')" '[null,[]]'
eq "a file that cannot be read qualifies nothing" "$(describe "$TMP/broken.json" | jq -c '.approvalMethods')" '[]'

echo; echo "passed: $pass, failed: $errors"
[[ $errors -eq 0 ]]
