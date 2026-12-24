#!/usr/bin/env bash
# review-eval.sh run: replay labelled pull requests through `mra integration review`.
#
# What the replay must hold constant, each learned from a run that got it wrong:
#   - It reviews the commit the labelled comment was written against
#     (original_commit_id), not the pull request's final head. The final head
#     usually contains the fix, so reviewing it measures nothing.
#   - It gives the reviewer the title and description only. The discussion
#     contains the earlier review's own comments, i.e. the answers.
#   - It never writes to GitHub and never moves a ref in the user's clone.
#   - Checkouts are removed after each review. Left in place, 325 of them filled
#     the disk (7.4 GiB) and the batch then running was lost.
#   - A review that exits 0 without an artifact has failed.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EVAL="$MRA_DIR/scripts/review-eval.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

TMP=$(cd "$(mktemp -d)" && pwd -P); trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
g() { git -c user.email=t@t.t -c user.name=t -c commit.gpgsign=false "$@"; }

# --- a repository: main, and a branch with the reviewed commit and a later fix ---
ORIGIN="$TMP/origin/app.git"; CLONES="$TMP/clones"; mkdir -p "$TMP/origin" "$CLONES"
g init -q --bare "$ORIGIN"
g clone -q "$ORIGIN" "$CLONES/app" 2>/dev/null
( cd "$CLONES/app" && g checkout -q -b main && echo base > f.txt && g add f.txt && g commit -q -m base && g push -q origin main
  g checkout -q -b feature && echo reviewed >> f.txt && g commit -q -am reviewed
  echo fixed >> f.txt && g commit -q -am fix && g push -q origin feature
  g checkout -q main && echo moved-on > other.txt && g add other.txt && g commit -q -m "main moves on" && g push -q origin main )
BASE_FORK=$(g -C "$CLONES/app" rev-parse main~1)
MAIN_TIP=$(g -C "$CLONES/app" rev-parse main)
REVIEWED=$(g -C "$CLONES/app" rev-parse feature~1)
FINAL=$(g -C "$CLONES/app" rev-parse feature)
g clone -q "$ORIGIN" "$CLONES/web" 2>/dev/null; g -C "$CLONES/web" checkout -q main

# --- stubs ---
BIN="$TMP/bin"; mkdir -p "$BIN"; GH_LOG="$TMP/gh.log"; MRA_LOG="$TMP/mra.log"; : > "$GH_LOG"; : > "$MRA_LOG"
cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$GH_LOG"
case "\$*" in
  "api repos/acme/app/pulls/7"|"api repos/acme/web/pulls/3"|"api repos/acme/gone/pulls/1")
    printf '{"title":"Add the thing","body":"Why we add it","head":{"sha":"$FINAL"},"base":{"sha":"$MAIN_TIP"}}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 1 ;;
esac
STUB
cat > "$BIN/mra-stub" <<STUB
#!/usr/bin/env bash
if [[ "\$1 \$2" == "integration describe" ]]; then
  [[ -n "\${STUB_REVIEWER:-}" ]] || exit 0
  printf '{"build":"b1","reviewer":{"fingerprint":"%s","settings":{"claude":{"provider":"claude","model":"%s","effort":null}}}}' "\${STUB_REVIEWER%%:*}" "\${STUB_REVIEWER##*:}"; exit 0
fi
req=""; res=""
while [[ \$# -gt 0 ]]; do case "\$1" in --request) req="\$2"; shift 2 ;; --result) res="\$2"; shift 2 ;; *) shift ;; esac; done
co=\$(jq -r '.subject.checkout' "\$req"); proj=\$(jq -r '.subject.project' "\$req")
echo "project=\$proj why=\${MRA_REVIEW_WHY:-unset} head=\$(git -C "\$co" rev-parse HEAD 2>/dev/null) checkout=\$co" >> "$MRA_LOG"
[[ "\$proj" == "\${STUB_FAIL:-}" ]] && exit 7
[[ "\$proj" == "\${STUB_SILENT:-}" ]] && exit 0
if [[ "\$proj" == "\${STUB_PARTIAL:-}" ]]; then
  printf '{"analysis":{"status":"partial","verdict":"inconclusive"},"findings":[],"errors":[{"reason":"turns ran out"}]}' > "\$res"; exit 1
fi
printf '{"analysis":{"status":"complete","verdict":"pass"},"findings":[]}' > "\$res"
STUB
chmod +x "$BIN/gh" "$BIN/mra-stub"
export PATH="$BIN:$PATH" MRA_REVIEW_EVAL_MRA="$BIN/mra-stub" MRA_REVIEW_WHY=1

SAMPLE="$TMP/sample.json"
jq -n --arg c "$REVIEWED" '
[{repo:"acme/app",pr:7,commit:$c,split:"tune",items:[{path:"f.txt",line:2,sev:"HIGH",label:"accepted",comment_id:101}]},
 {repo:"acme/web",pr:3,commit:$c,split:"holdout",items:[{path:"f.txt",line:2,sev:"HIGH",label:"accepted",comment_id:301}]}]' > "$SAMPLE"
K="${REVIEWED:0:12}"
refs_before=$(g -C "$CLONES/app" for-each-ref; g -C "$CLONES/app" rev-parse HEAD)

OUT="$TMP/out"; WS="$TMP/ws"
"$EVAL" run --sample "$SAMPLE" --out "$OUT" --clones-root "$CLONES" --provider claude --ws-root "$WS" > "$TMP/run.out" 2>&1; rc=$?
eq "run: exits 0 when every review produced an artifact" "$rc" "0"
D="$OUT/acme__app-7-$K"
eq "run: the artifact is where score looks for it" "$(jq -r '.analysis.verdict' "$D/result.json" 2>/dev/null)" "pass"
eq "run: reviews the commit the sample pins, not the final head" "$(jq -r '.subject.headSha' "$D/request.json")" "$REVIEWED"
eq "run: the base is where the branch left main, not main's tip" "$(jq -r '.subject.baseSha' "$D/request.json")" "$BASE_FORK"
eq "run: asks for the named provider, standard strategy" "$(jq -c '.review' "$D/request.json")" '{"provider":"claude","strategy":"standard"}'
eq "run: context is the title and description, nothing else" "$(jq -c '.context' "$D/request.json")" '{"pr":{"title":"Add the thing","body":"Why we add it"}}'
eq "run: request names the pull request and project" "$(jq -c '[.subject.project,.subject.pullRequest,.protocolVersion]' "$D/request.json")" '["app",7,"1.0"]'
if grep -q "project=app why=unset head=$REVIEWED" "$MRA_LOG"; then ok "run: the checkout is at the reviewed commit, and history lookup is off"; else fail "run: wrong checkout or MRA_REVIEW_WHY leaked ($(cat "$MRA_LOG"))"; fi
co=$(sed -n 's/^project=app .* checkout=//p' "$MRA_LOG" | head -1)
case "$co" in "$WS"/*) ok "run: checkouts go under --ws-root" ;; *) fail "run: checkout not under --ws-root ($co)" ;; esac
if [[ -n "$co" && ! -e "$co" ]]; then ok "run: the checkout is removed after the review"; else fail "run: checkout left behind ($co)"; fi
eq "run: the user's clone has the same refs and HEAD as before" "$(g -C "$CLONES/app" for-each-ref; g -C "$CLONES/app" rev-parse HEAD)" "$refs_before"
if grep -vqE '^api repos/[^ ]+/pulls/[0-9]+$' "$GH_LOG"; then fail "run: gh was called with something other than reading the pull request ($(cat "$GH_LOG"))"; else ok "run: gh is only asked to read the pull request"; fi
eq "run: both pull requests ran" "$(grep -c '^project=' "$MRA_LOG")" "2"

: > "$MRA_LOG"
"$EVAL" run --sample "$SAMPLE" --out "$OUT" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/run2.out" 2>&1
eq "resume: a pull request that already has an artifact is not reviewed again" "$(grep -c '^project=' "$MRA_LOG")" "0"
if grep -q "skipped acme/app#7@$K" "$TMP/run2.out"; then ok "resume: says it skipped it"; else fail "resume: silent ($(cat "$TMP/run2.out"))"; fi

: > "$MRA_LOG"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/out-split" --clones-root "$CLONES" --ws-root "$WS" --split holdout >/dev/null 2>&1
eq "split: only the holdout pull request runs" "$(sed -n 's/^project=\([a-z]*\) .*/\1/p' "$MRA_LOG" | tr '\n' ' ')" "web "

: > "$MRA_LOG"
STUB_FAIL=app "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-fail" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/fail.out" 2>&1; rc=$?
eq "failure: a failed review makes the run exit 1" "$rc" "1"
if grep -q "failed acme/app#7@$K" "$TMP/fail.out"; then ok "failure: names the pull request that failed"; else fail "failure: does not name it ($(cat "$TMP/fail.out"))"; fi
if [[ -f "$TMP/out-fail/acme__web-3-$K/result.json" ]]; then ok "failure: the other pull request still ran"; else fail "failure: one failure stopped the batch"; fi
if [[ ! -f "$TMP/out-fail/acme__app-7-$K/result.json" ]]; then ok "failure: no artifact is left for the failed one"; else fail "failure: artifact exists for a failed review"; fi
if [[ -z "$(find "$WS" -mindepth 1 -maxdepth 3 -name app 2>/dev/null)" ]]; then ok "failure: its checkout is removed too"; else fail "failure: checkout left behind after a failure"; fi

STUB_SILENT=app "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-silent" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/silent.out" 2>&1; rc=$?
eq "failure: exit 0 with no artifact is a failure" "$rc" "1"

# mra writes a signed "inconclusive" artifact and exits non-zero when the
# provider did not finish. That is the reviewer's real outcome on this pull
# request, and score already allows a fifth of a batch to be like it. Deleting
# it turned one unfinished review into a batch that could not be scored, and
# threw away the artifact's own account of why.
STUB_PARTIAL=app "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-partial" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/partial.out" 2>&1; rc=$?
eq "inconclusive: the artifact is kept" "$(jq -r '.analysis.verdict' "$TMP/out-partial/acme__app-7-$K/result.json" 2>/dev/null)" "inconclusive"
eq "inconclusive: its reason is kept with it" "$(jq -r '.errors[0].reason' "$TMP/out-partial/acme__app-7-$K/result.json" 2>/dev/null)" "turns ran out"
if grep -q "ok acme/app#7@$K: inconclusive" "$TMP/partial.out"; then ok "inconclusive: reported as a result, with its verdict"; else fail "inconclusive: not reported ($(cat "$TMP/partial.out"))"; fi
eq "inconclusive: the run itself succeeded" "$rc" "0"
: > "$MRA_LOG"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/out-partial" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "inconclusive: not retried on resume (retrying until it passes would flatter the reviewer)" "$(grep -c '^project=' "$MRA_LOG")" "0"

jq -n --arg c "$REVIEWED" '[{repo:"acme/gone",pr:1,commit:$c,split:"tune",items:[{path:"f.txt",line:2,sev:"HIGH",label:"accepted",comment_id:1}]}]' > "$TMP/gone.json"
"$EVAL" run --sample "$TMP/gone.json" --out "$TMP/out-gone" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/gone.out" 2>&1; rc=$?
eq "failure: a repository with no local clone fails" "$rc" "1"
if grep -q "$CLONES/gone" "$TMP/gone.out"; then ok "failure: says which clone is missing"; else fail "failure: does not say which clone ($(cat "$TMP/gone.out"))"; fi

# Two commits of one pull request are two reviews, each in its own directory.
jq -n --arg a "$REVIEWED" --arg b "$FINAL" '
[{repo:"acme/app",pr:7,commit:$a,split:"tune",items:[{path:"f.txt",line:2,sev:"HIGH",label:"accepted",comment_id:101}]},
 {repo:"acme/app",pr:7,commit:$b,split:"tune",items:[{path:"f.txt",line:3,sev:"HIGH",label:"accepted",comment_id:102}]}]' > "$TMP/two.json"
: > "$MRA_LOG"
"$EVAL" run --sample "$TMP/two.json" --out "$TMP/out-two" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "per commit: both commits of the pull request are reviewed" "$(sed -n 's/.* head=\([0-9a-f]*\) .*/\1/p' "$MRA_LOG" | sort | tr '\n' ' ')" "$(printf '%s\n' "$REVIEWED" "$FINAL" | sort | tr '\n' ' ')"
eq "per commit: each has its own artifact" "$(find "$TMP/out-two" -maxdepth 2 -path '*/acme__app-7-*/result.json' | wc -l | tr -d ' ')" "2"
jq 'map(del(.commit))' "$SAMPLE" > "$TMP/unpinned.json"; : > "$MRA_LOG"
"$EVAL" run --sample "$TMP/unpinned.json" --out "$TMP/out-unpinned" --clones-root "$CLONES" > "$TMP/unpinned.out" 2>&1
eq "per commit: a sample that was not pinned is refused, and nothing runs" "$?-$(grep -c . "$MRA_LOG")" "2-0"
if grep -q "review-eval.sh pin" "$TMP/unpinned.out"; then ok "per commit: says to pin it first"; else fail "per commit: does not say how to fix it ($(cat "$TMP/unpinned.out"))"; fi

# A batch says which reviewer it measured, so two reviewers never share one.
STUB_REVIEWER=fp1:sonnet "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-stamp" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "stamp: a new batch records the reviewer" "$(jq -c '[.schema, .fingerprint, .setting.provider, .setting.model, has("build")]' "$TMP/out-stamp/method.json")" '["io.mra.review-eval.method/v1","fp1","claude","sonnet",false]'
rm -rf "$TMP/out-stamp"/acme__web-3-*; : > "$MRA_LOG"
STUB_REVIEWER=fp1:sonnet "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-stamp" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "stamp: the same reviewer continues the batch" "$?-$(grep -c . "$MRA_LOG")" "0-1"
rm -rf "$TMP/out-stamp"/acme__web-3-*; : > "$MRA_LOG"
STUB_REVIEWER=fp1:opus "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-stamp" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/stamp.out" 2>&1
eq "stamp: another model is refused, and nothing runs" "$?-$(grep -c . "$MRA_LOG")" "2-0"
if grep -q "new --out" "$TMP/stamp.out"; then ok "stamp: says to use a new directory"; else fail "stamp: no way forward given ($(cat "$TMP/stamp.out"))"; fi
STUB_REVIEWER=fp2:sonnet "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-stamp" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "stamp: other review code is refused" "$?" "2"
rm -rf "$TMP/out-stamp"/acme__web-3-*; : > "$MRA_LOG"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/out-stamp" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "stamp: a reviewer that does not report itself cannot add to a stamped batch" "$?-$(grep -c . "$MRA_LOG")" "2-0"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/out-nostamp" --clones-root "$CLONES" --ws-root "$WS" > "$TMP/nostamp.out" 2>&1
eq "stamp: an mra that does not report its reviewer still runs, without a stamp" "$?-$([[ -e "$TMP/out-nostamp/method.json" ]] && echo stamped || echo none)" "0-none"
if grep -q "qualify" "$TMP/nostamp.out"; then ok "stamp: says the batch cannot be used to qualify"; else fail "stamp: silent about the missing stamp"; fi
rm -rf "$TMP/out-nostamp"/acme__web-3-*
STUB_REVIEWER=fp1:sonnet "$EVAL" run --sample "$SAMPLE" --out "$TMP/out-nostamp" --clones-root "$CLONES" --ws-root "$WS" >/dev/null 2>&1
eq "stamp: results from before stamping are not given one afterwards" "$?-$([[ -e "$TMP/out-nostamp/method.json" ]] && echo stamped || echo none)" "0-none"

echo '[]' > "$TMP/empty.json"; : > "$MRA_LOG"
"$EVAL" run --sample "$TMP/empty.json" --out "$TMP/out-empty" --clones-root "$CLONES" >/dev/null 2>&1
eq "usage: a sample with nothing to run is an error, and nothing is run" "$?-$(grep -c . "$MRA_LOG")" "2-0"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/x" >/dev/null 2>&1
eq "usage: --clones-root is required" "$?" "2"
"$EVAL" run --sample "$SAMPLE" --out "$TMP/x" --clones-root "$CLONES" --provider "cl;aude" >/dev/null 2>&1
eq "usage: the provider must be a plain name" "$?" "2"

echo ""; echo "review-eval run: $pass passed, $errors failed"
[[ $errors -eq 0 ]]
