#!/usr/bin/env bash
# The review evaluation: labelled sample, scoring, stability, and the gate.
#
# Why this exists. Four prompt variants were measured against 30 labelled pull
# requests, two passes each. One of them (D2) reached the target on the tuning
# set in one pass (10 of 25 accepted blockers at the same location, baseline 6)
# and looked like a win. On 15 pull requests it had never been tuned against it
# scored 3 and 3, the baseline's 3 and 3. It had also raised repeats of findings
# a human had rejected from 2 to 5. Nothing in the repository would have stopped
# that change from shipping; the comparison was done by hand.
#
# Two whole batches in the same exercise were not data at all: the provider's
# quota ran out, every review came back "inconclusive" with zero findings, and
# no log line said so. Scored naively, such a batch reads as "the model found
# nothing".
#
# The numbers in the gate fixtures below are the measured ones.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/review-eval.sh"
EVAL="$MRA_DIR/scripts/review-eval.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# ---------- sample: built from the feedback store ----------
FB="$TMP/feedback/acme__app"; mkdir -p "$FB"
# The store holds pretty-printed objects one after another, not one per line.
cat > "$FB/comments.jsonl" <<'J'
{
  "repo": "acme/app", "pr": 7, "comment_id": 101, "path": "a.rb", "line": 10,
  "bot_body": "**[HIGH]** broken", "label": "accepted"
}
{
  "repo": "acme/app", "pr": 7, "comment_id": 102, "path": "b.rb", "line": 20,
  "bot_body": "**[CRITICAL]** wrong", "label": "rejected"
}
{
  "repo": "acme/app", "pr": 7, "comment_id": 103, "path": "c.rb", "line": 30,
  "bot_body": "**[MEDIUM]** nit", "label": "accepted"
}
{
  "repo": "acme/app", "pr": 8, "comment_id": 104, "path": "d.rb", "line": 40,
  "bot_body": "**[HIGH]** nobody answered", "label": "unanswered"
}
{
  "repo": "acme/app", "pr": 9, "comment_id": 105, "path": "e.rb", "line": 50,
  "bot_body": "[HIGH] plain prefix", "label": "disputed-scope"
}
J
sample=$(review_eval_sample "$TMP/feedback")
eq "sample: one entry per pull request that has a labelled blocker" "$(jq 'length' <<<"$sample")" "2"
eq "sample: a MEDIUM comment is not a blocker and is left out" \
  "$(jq -c '[.[] | select(.pr==7) | .items[].path]' <<<"$sample")" '["a.rb","b.rb"]'
eq "sample: an unanswered comment is not a label; its pull request is left out" \
  "$(jq '[.[] | select(.pr==8)] | length' <<<"$sample")" "0"
eq "sample: severity comes from the body prefix, bold or plain" \
  "$(jq -c '[.[] | .items[].sev]' <<<"$sample")" '["HIGH","CRITICAL","HIGH"]'
eq "sample: keeps the comment id (it pins the commit that was reviewed)" \
  "$(jq '.[0].items[0].comment_id' <<<"$sample")" "101"
eq "sample: every entry is assigned to tune or holdout" \
  "$(jq -c '[.[].split] | map(. == "tune" or . == "holdout") | all' <<<"$sample")" "true"
eq "sample: the split depends only on the pull request, so it never moves" \
  "$(jq -c '[.[].split]' <<<"$(review_eval_sample "$TMP/feedback")")" "$(jq -c '[.[].split]' <<<"$sample")"
eq "sample: split is a pure function of repo and number" \
  "$(review_eval_split acme/app 7)" "$(review_eval_split acme/app 7)"
# The same comment is classified again on every monthly run and lands in several
# stores. Measured: 358 labelled rows for 127 distinct comments, 5 of them with
# different labels in different stores.
FB2="$TMP/feedback-later/acme__app"; mkdir -p "$FB2"
cat > "$FB2/comments.jsonl" <<'J'
{"repo":"acme/app","pr":7,"comment_id":101,"path":"a.rb","line":10,"bot_body":"**[HIGH]** broken","label":"accepted"}
{"repo":"acme/app","pr":7,"comment_id":102,"path":"b.rb","line":20,"bot_body":"**[CRITICAL]** wrong","label":"accepted"}
{"repo":"acme/app","pr":11,"comment_id":106,"path":"f.rb","line":60,"bot_body":"**[HIGH]** new","label":"rejected"}
J
both=$(review_eval_sample "$TMP/feedback" "$TMP/feedback-later")
eq "sample: reads several stores" "$(jq '[.[] | select(.pr==11)] | length' <<<"$both")" "1"
eq "sample: a comment seen in two stores is one label"   "$(jq '[.[] | select(.pr==7) | .items[] | select(.comment_id==101)] | length' <<<"$both")" "1"
eq "sample: a comment labelled both accepted and rejected is no ground truth; it is dropped"   "$(jq '[.[] | .items[] | select(.comment_id==102)] | length' <<<"$both")" "0"
"$EVAL" sample --feedback-dir "$TMP/feedback" --feedback-dir "$TMP/feedback-later" --out "$TMP/cli-both.json" > "$TMP/cli-both.out" 2>&1
eq "cli: --feedback-dir can be repeated" "$(jq '[.[] | select(.pr==11)] | length' "$TMP/cli-both.json" 2>/dev/null)" "1"
if grep -q "1 comment.* conflicting" "$TMP/cli-both.out"; then ok "cli: says how many comments were dropped for conflicting labels"; else fail "cli: silent about conflicting labels ($(cat "$TMP/cli-both.out"))"; fi
n_hold=0; for i in $(seq 1 300); do [[ "$(review_eval_split acme/app "$i")" == "holdout" ]] && n_hold=$((n_hold+1)); done
if (( n_hold > 70 && n_hold < 130 )); then ok "sample: about a third goes to holdout ($n_hold of 300)"; else fail "sample: holdout share off ($n_hold of 300)"; fi

# ---------- pin: one review per commit ----------
# A pull request is reviewed again on every push, so its labelled comments were
# written against different commits. Measured: 7 of 46 pull requests, and 9 of
# 41 accepted labels belonged to a commit other than the one replayed. The
# reviewer was being marked down for code it was never shown.
PBIN="$TMP/pinbin"; mkdir -p "$PBIN"; PIN_LOG="$TMP/pin-gh.log"; : > "$PIN_LOG"
C1=1111111111111111111111111111111111111111; C2=2222222222222222222222222222222222222222
cat > "$PBIN/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$PIN_LOG"
case "\$*" in
  "api repos/acme/app/pulls/comments/1"|"api repos/acme/app/pulls/comments/3") printf '{"original_commit_id":"$C1"}' ;;
  "api repos/acme/app/pulls/comments/2") printf '{"original_commit_id":"$C2"}' ;;
  "api repos/acme/app/pulls/comments/4") printf '{"original_commit_id":"$C1"}' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$PBIN/gh"
cat > "$TMP/unpinned.json" <<'J'
[{"repo":"acme/app","pr":1,"split":"holdout","items":[
   {"path":"a.rb","line":10,"sev":"HIGH","label":"accepted","comment_id":1},
   {"path":"b.rb","line":50,"sev":"HIGH","label":"accepted","comment_id":2},
   {"path":"c.rb","line":5,"sev":"HIGH","label":"rejected","comment_id":3}]},
 {"repo":"acme/app","pr":2,"split":"tune","items":[
   {"path":"d.rb","line":7,"sev":"CRITICAL","label":"accepted","comment_id":4}]}]
J
pinned=$(PATH="$PBIN:$PATH" review_eval_pin "$TMP/unpinned.json")
eq "pin: a pull request with labels on two commits becomes two reviews" "$(jq 'length' <<<"$pinned")" "3"
eq "pin: each review carries its commit" "$(jq -c '[.[] | select(.pr==1) | .commit] | sort' <<<"$pinned")" "[\"$C1\",\"$C2\"]"
eq "pin: each label goes with the commit it was written against" \
  "$(jq -c '[.[] | select(.commit=="'$C1'" and .pr==1) | .items[].comment_id]' <<<"$pinned")" "[1,3]"
eq "pin: both reviews of one pull request stay on the same side of the split" \
  "$(jq -c '[.[] | select(.pr==1) | .split] | unique' <<<"$pinned")" '["holdout"]'
if PATH="$PBIN:$PATH" "$EVAL" pin --sample "$TMP/unpinned.json" --out "$TMP/pinned.json" >/dev/null 2>&1 && [[ "$(jq 'length' "$TMP/pinned.json")" == "3" ]]; then ok "cli: pin writes the pinned sample"; else fail "cli: pin did not write the pinned sample"; fi
jq '.[1].items[0].comment_id = 99' "$TMP/unpinned.json" > "$TMP/unpinned-bad.json"; echo keep > "$TMP/pin-out.json"
PATH="$PBIN:$PATH" "$EVAL" pin --sample "$TMP/unpinned-bad.json" --out "$TMP/pin-out.json" > "$TMP/pin-bad.out" 2>&1
eq "pin: a comment whose commit cannot be found stops the pin; the output file is untouched" "$?-$(cat "$TMP/pin-out.json")" "1-keep"
if grep -q "acme/app#2" "$TMP/pin-bad.out" && grep -q "99" "$TMP/pin-bad.out"; then ok "pin: names the pull request and the comment"; else fail "pin: does not say which comment ($(cat "$TMP/pin-bad.out"))"; fi

# Scored per commit: a finding in one commit's review says nothing about the other's label.
RP="$TMP/rpin"
mkpin() { local d="$RP/acme__app-$1-${2:0:12}"; mkdir -p "$d"; jq -n --arg v "$3" --argjson f "$4" '{analysis:{status:"complete",verdict:$v},findings:$f}' > "$d/result.json"; }
mkpin 1 "$C1" block '[{"path":"b.rb","line":50,"severity":"HIGH","body":"the other commit'"'"'s label, reported here"}]'
mkpin 1 "$C2" pass '[]'
mkpin 2 "$C1" pass '[]'
sp=$(review_eval_score "$TMP/pinned.json" "$RP" all 15)
eq "pinned score: one row per reviewed commit" "$(jq '.prs' <<<"$sp")" "3"
eq "pinned score: a label is only matched in its own commit's review" "$(jq -c '[.accepted.line,.accepted.miss]' <<<"$sp")" "[0,3]"
eq "pinned score: that blocker is unlabelled in the review it appeared in" "$(jq '.unlabelled_blockers' <<<"$sp")" "1"
rm -rf "$RP/acme__app-1-${C2:0:12}"
out=$(review_eval_score "$TMP/pinned.json" "$RP" all 15 2>&1)
if [[ "$out" == *"acme/app#1@${C2:0:12}"* ]]; then ok "pinned score: a missing result is named with its commit"; else fail "pinned score: missing result not named with commit ($out)"; fi

# ---------- score ----------
SAMPLE="$TMP/sample.json"
cat > "$SAMPLE" <<'J'
[
 {"repo":"acme/app","pr":1,"split":"tune","items":[
   {"path":"a.rb","line":10,"sev":"HIGH","label":"accepted","comment_id":1},
   {"path":"b.rb","line":50,"sev":"HIGH","label":"accepted","comment_id":2},
   {"path":"c.rb","line":5,"sev":"HIGH","label":"rejected","comment_id":3}]},
 {"repo":"acme/app","pr":2,"split":"tune","items":[
   {"path":"d.rb","line":7,"sev":"CRITICAL","label":"accepted","comment_id":4},
   {"path":"e.rb","line":9,"sev":"HIGH","label":"accepted","comment_id":5}]},
 {"repo":"acme/web","pr":1,"split":"holdout","items":[
   {"path":"a.rb","line":10,"sev":"HIGH","label":"accepted","comment_id":6}]}
]
J
mkrun() { # mkrun <dir> <repo> <pr> <verdict> <findings-json>
  local d="$1/${2//\//__}-$3"; mkdir -p "$d"
  jq -n --arg v "$4" --argjson f "$5" '{analysis:{status:"complete",verdict:$v},findings:$f}' > "$d/result.json"
}
R1="$TMP/r1"
mkrun "$R1" acme/app 1 block '[{"path":"a.rb","line":20,"severity":"HIGH","body":"x"},
                               {"path":"b.rb","line":300,"severity":"CRITICAL","body":"far away"},
                               {"path":"c.rb","line":6,"severity":"HIGH","body":"the rejected one again"},
                               {"path":"z.rb","line":1,"severity":"HIGH","body":"nobody labelled this"}]'
mkrun "$R1" acme/app 2 pass  '[{"path":"d.rb","line":8,"severity":"MEDIUM","body":"seen, but lower"}]'
mkrun "$R1" acme/web 1 block '[{"path":"a.rb","line":10,"severity":"HIGH","body":"x"}]'

s=$(review_eval_score "$SAMPLE" "$R1" tune 15)
eq "score: only the requested split is counted" "$(jq '.prs' <<<"$s")" "2"
eq "score: a blocker on the same path within tolerance is a line hit" "$(jq '.accepted.line' <<<"$s")" "1"
eq "score: a blocker in the same file but far away is a path hit" "$(jq '.accepted.path' <<<"$s")" "1"
eq "score: found at the location but below blocker severity" "$(jq '.accepted.lowsev' <<<"$s")" "1"
eq "score: nothing near it is a miss" "$(jq '.accepted.miss' <<<"$s")" "1"
eq "score: accepted total" "$(jq '.accepted.n' <<<"$s")" "4"
eq "score: a rejected finding reported again is counted" "$(jq '.rejected.line' <<<"$s")" "1"
eq "score: blockers and findings totals" "$(jq -c '[.blockers,.findings]' <<<"$s")" "[4,5]"
eq "score: a blocker in a file no label mentions is unlabelled" "$(jq '.unlabelled_blockers' <<<"$s")" "1"
eq "score: verdict counts" "$(jq -c '.verdicts' <<<"$s")" '{"block":1,"pass":1}'
eq "score: the same path in another repository is not mixed in" \
  "$(jq '.accepted.line' <<<"$(review_eval_score "$SAMPLE" "$R1" holdout 15)")" "1"
eq "score: 'all' counts both splits" "$(jq '.prs' <<<"$(review_eval_score "$SAMPLE" "$R1" all 15)")" "3"
eq "score: tolerance is honoured (10 lines away, tolerance 5 → path hit)" \
  "$(jq -c '[.accepted.line,.accepted.path]' <<<"$(review_eval_score "$SAMPLE" "$R1" tune 5)")" "[0,2]"
eq "score: the tolerance used is recorded" "$(jq '.tolerance' <<<"$s")" "15"
mkrun "$TMP/rnull" acme/app 1 block '[{"path":"a.rb","line":null,"severity":"HIGH","body":"file-level"}]'
mkrun "$TMP/rnull" acme/app 2 pass '[]'
eq "score: a finding with no line is a path hit, not a crash" \
  "$(jq -c '[.accepted.line,.accepted.path]' <<<"$(review_eval_score "$SAMPLE" "$TMP/rnull" tune 15)")" "[0,1]"

# ---------- a batch that is not data ----------
RBAD="$TMP/rbad"
mkrun "$RBAD" acme/app 1 inconclusive '[]'
mkrun "$RBAD" acme/app 2 inconclusive '[]'
out=$(review_eval_score "$SAMPLE" "$RBAD" tune 15 2>&1); rc=$?
eq "invalid: a batch of inconclusive reviews is refused" "$rc" "3"
if [[ "$out" == *RUN_INVALID* ]]; then ok "invalid: says RUN_INVALID"; else fail "invalid: no RUN_INVALID token ($out)"; fi
RMISS="$TMP/rmiss"; mkrun "$RMISS" acme/app 1 pass '[]'
out=$(review_eval_score "$SAMPLE" "$RMISS" tune 15 2>&1); rc=$?
eq "invalid: a pull request with no result is refused, not counted as a miss" "$rc" "3"
if [[ "$out" == *acme/app#2* ]]; then ok "invalid: names the pull request with no result"; else fail "invalid: does not name it ($out)"; fi
RONE="$TMP/rone"
cat > "$TMP/s10.json" <<<"$(jq -n '[range(1;11) | {repo:"acme/app",pr:.,split:"tune",items:[{path:"a.rb",line:1,sev:"HIGH",label:"accepted",comment_id:.}]}]')"
for i in 1 2 3 4 5 6 7 8 9; do mkrun "$RONE" acme/app "$i" pass '[]'; done
mkrun "$RONE" acme/app 10 inconclusive '[]'
review_eval_score "$TMP/s10.json" "$RONE" tune 15 >/dev/null 2>&1
eq "invalid: one inconclusive review in ten is still a usable batch" "$?" "0"

# ---------- stability ----------
R2="$TMP/r2"
mkrun "$R2" acme/app 1 block '[{"path":"a.rb","line":22,"severity":"HIGH","body":"same finding, two lines off"}]'
mkrun "$R2" acme/app 2 block '[{"path":"d.rb","line":8,"severity":"HIGH","body":"now a blocker"}]'
st=$(review_eval_stability "$SAMPLE" "$R1" "$R2" tune 15)
eq "stability: one of two verdicts changed" "$(jq -c '[.flips,.prs]' <<<"$st")" "[1,2]"
eq "stability: names the pull request that flipped" "$(jq -c '.flipped' <<<"$st")" '["acme/app#2"]'
eq "stability: 1 of the first pass's 4 blockers came back" "$(jq -c '[.blockers_repeated,.blockers_first]' <<<"$st")" "[1,4]"

# ---------- gate ----------
# summaries as the measured experiment produced them: [tune pass1, tune pass2, holdout pass1, holdout pass2]
summ() { jq -n --argjson l "$1" --argjson r "$2" '{accepted:{line:$l},rejected:{line:$r}}'; }
gate() { # gate <base l1 l2 r1 r2 flips hl1 hl2> <cand ...>
  review_eval_gate \
    "$(jq -n --argjson a "$(summ "$1" "$3")" --argjson b "$(summ "$2" "$4")" --argjson f "$5" --argjson c "$(summ "$6" 0)" --argjson d "$(summ "$7" 0)" '{tune:[$a,$b],holdout:[$c,$d],flips:$f}')" \
    "$(jq -n --argjson a "$(summ "$8" "${10}")" --argjson b "$(summ "$9" "${11}")" --argjson f "${12}" --argjson c "$(summ "${13}" 0)" --argjson d "$(summ "${14}" 0)" '{tune:[$a,$b],holdout:[$c,$d],flips:$f}')"
}
#        baseline A: 6/6, rejected 2/2, flips 4, holdout 3/3
g=$(gate 6 6 2 2 4 3 3   8 10 5 2 4 3 3); rc=$?   # D2
eq "gate: D2 is refused" "$rc" "1"
eq "gate: D2 improved the tuning set" "$(jq -r '.checks[] | select(.name=="recall_tune") | .pass' <<<"$g")" "true"
eq "gate: D2 did not improve the holdout set" "$(jq -r '.checks[] | select(.name=="recall_holdout") | .pass' <<<"$g")" "false"
eq "gate: D2 repeated more rejected findings" "$(jq -r '.checks[] | select(.name=="rejected_repeats") | .pass' <<<"$g")" "false"
g=$(gate 6 6 2 2 4 3 3   8 9 3 2 5 3 4); rc=$?    # D
eq "gate: D is refused" "$rc" "1"
eq "gate: D: one holdout pass equal to baseline is not an improvement" "$(jq -r '.checks[] | select(.name=="recall_holdout") | .pass' <<<"$g")" "false"
eq "gate: D flipped more verdicts than the baseline" "$(jq -r '.checks[] | select(.name=="verdict_flips") | .pass' <<<"$g")" "false"
g=$(gate 6 6 2 2 4 3 3   6 6 2 2 4 3 3); rc=$?    # baseline against itself
eq "gate: no change is not an improvement" "$rc" "1"
g=$(gate 6 6 2 2 4 3 3   9 10 2 1 3 5 6); rc=$?
eq "gate: better on both sets, no more repeats, no more flips → accepted" "$rc" "0"
eq "gate: says so" "$(jq -r '.pass' <<<"$g")" "true"
eq "gate: every check carries both sides' numbers" \
  "$(jq -c '.checks[] | select(.name=="recall_tune") | [.baseline,.candidate]' <<<"$g")" "[[6,6],[9,10]]"
g=$(gate 6 9 2 2 4 3 3   8 10 2 2 4 5 6); rc=$?
eq "gate: the worse candidate pass must beat the better baseline pass" "$rc" "1"

# ---------- command line ----------
"$EVAL" sample --feedback-dir "$TMP/feedback" --out "$TMP/cli-sample.json" >/dev/null 2>&1
eq "cli: sample writes the file" "$(jq 'length' "$TMP/cli-sample.json" 2>/dev/null)" "2"
eq "cli: score prints the summary" "$("$EVAL" score --sample "$SAMPLE" --run "$R1" --split tune | jq '.accepted.line')" "1"
"$EVAL" score --sample "$SAMPLE" --run "$RBAD" --split tune >/dev/null 2>&1
eq "cli: score exits 3 on an invalid batch" "$?" "3"
eq "cli: stability" "$("$EVAL" stability --sample "$SAMPLE" --run-a "$R1" --run-b "$R2" --split tune | jq '.flips')" "1"
# gate over directories: baseline = R1 twice (no flips), candidate = R2 twice
mkrun "$R2" acme/web 1 block '[{"path":"a.rb","line":10,"severity":"HIGH","body":"x"}]'
"$EVAL" gate --sample "$SAMPLE" --baseline "$R1" "$R1" --candidate "$R2" "$R2" > "$TMP/gate.json" 2>/dev/null
eq "cli: gate exits 1 when the candidate does not beat the baseline" "$?" "1"
eq "cli: gate prints the checks" "$(jq '.checks | length' "$TMP/gate.json")" "4"
"$EVAL" gate --sample "$SAMPLE" --baseline "$R1" "$R1" --candidate "$RBAD" "$RBAD" >/dev/null 2>&1
eq "cli: gate refuses an invalid batch instead of judging it" "$?" "3"
"$EVAL" bogus >/dev/null 2>&1
eq "cli: an unknown command is an error" "$?" "2"

echo ""; echo "review-eval: $pass passed, $errors failed"
[[ $errors -eq 0 ]]
