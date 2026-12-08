#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/review-diff.sh"

errors=0
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT

git -C "$TEST_DIR" init -b main repo &>/dev/null
R="$TEST_DIR/repo"
git -C "$R" config user.email t@t.t; git -C "$R" config user.name t
printf 'a\n' > "$R/f.txt"; git -C "$R" add f.txt; git -C "$R" commit -m c1 &>/dev/null
A=$(git -C "$R" rev-parse HEAD)
printf 'b\n' >> "$R/f.txt"; git -C "$R" add f.txt; git -C "$R" commit -m c2 &>/dev/null
B=$(git -C "$R" rev-parse HEAD)

# range mode: A..B contains c2's change
out=$(review_diff_text "$R" range "$A..$B")
case "$out" in *'+b'*) : ;; *) echo "FAIL: range A..B should contain c2 change (+b): $out"; errors=$((errors+1)) ;; esac
files=$(review_diff_files "$R" range "$A..$B")
case "$files" in *f.txt*) : ;; *) echo "FAIL: range changed-files should list f.txt: $files"; errors=$((errors+1)) ;; esac

# range mode: empty range yields empty output (no error)
out=$(review_diff_text "$R" range "$B..$B")
if [[ -n "$out" ]]; then echo "FAIL: empty range should yield empty diff: $out"; errors=$((errors+1)); fi

# working mode unchanged (regression)
printf 'c\n' >> "$R/f.txt"
out=$(review_diff_text "$R" working "")
case "$out" in *'+c'*) : ;; *) echo "FAIL: working mode should capture unstaged change: $out"; errors=$((errors+1)) ;; esac

# --- generated artifacts are summarised, not quoted ---------------------------
# A lockfile is a derivative of a file that IS reviewed, so quoting it buys no
# review and costs the whole budget. On 2026-08-14 acme/nest-monorepo-2.0#892 sent
# codex 1,087,072 characters against its 1,048,576 limit; pnpm-lock.yaml alone
# was 465,442 of them (46%). Dropping it outright would be worse than quoting
# it — the model must still learn the file changed — so the content goes and a
# one-line summary stays.
G="$TEST_DIR/gen"
git -C "$TEST_DIR" init -b main gen &>/dev/null
git -C "$G" config user.email t@t.t; git -C "$G" config user.name t
printf 'real code\n' > "$G/app.js"
printf 'lockfile v1\n' > "$G/pnpm-lock.yaml"
printf 'x\n' > "$G/bundle.min.js"
git -C "$G" add .; git -C "$G" commit -m c1 &>/dev/null
GA=$(git -C "$G" rev-parse HEAD)
printf 'real change\n' >> "$G/app.js"
printf 'LOCKFILE-CONTENT-MARKER\n' >> "$G/pnpm-lock.yaml"
printf 'MINIFIED-CONTENT-MARKER\n' >> "$G/bundle.min.js"
git -C "$G" add .; git -C "$G" commit -m c2 &>/dev/null
GB=$(git -C "$G" rev-parse HEAD)

gen_out=$(review_diff_text "$G" range "$GA..$GB")
case "$gen_out" in *'real change'*) : ;; *) echo "FAIL: reviewable code must still be quoted in full"; errors=$((errors+1)) ;; esac
case "$gen_out" in *LOCKFILE-CONTENT-MARKER*) echo "FAIL: lockfile content still quoted in the diff"; errors=$((errors+1)) ;; *) : ;; esac
case "$gen_out" in *MINIFIED-CONTENT-MARKER*) echo "FAIL: minified bundle content still quoted in the diff"; errors=$((errors+1)) ;; *) : ;; esac
# The model must not silently lose the fact that these files moved.
case "$gen_out" in *pnpm-lock.yaml*) : ;; *) echo "FAIL: omitted file must still be named: $gen_out"; errors=$((errors+1)) ;; esac
case "$gen_out" in *bundle.min.js*) : ;; *) echo "FAIL: omitted file must still be named: $gen_out"; errors=$((errors+1)) ;; esac

# The changed-files list is a manifest, not a quote — it stays complete.
gen_files=$(review_diff_files "$G" range "$GA..$GB")
for f in app.js pnpm-lock.yaml bundle.min.js; do
  case "$gen_files" in *"$f"*) : ;; *) echo "FAIL: changed-files list dropped $f: $gen_files"; errors=$((errors+1)) ;; esac
done

# A repo that changes nothing but generated files must not look like an empty
# review — the summary is the whole answer there.
printf 'lockfile v3\n' >> "$G/pnpm-lock.yaml"
git -C "$G" add .; git -C "$G" commit -m c3 &>/dev/null
GC=$(git -C "$G" rev-parse HEAD)
only_gen=$(review_diff_text "$G" range "$GB..$GC")
case "$only_gen" in *pnpm-lock.yaml*) : ;; *) echo "FAIL: generated-only change produced no account of itself: '$only_gen'"; errors=$((errors+1)) ;; esac

# Opt out: a caller that really wants the bytes can have them.
raw=$(MRA_REVIEW_QUOTE_GENERATED=1 review_diff_text "$G" range "$GA..$GB")
case "$raw" in *LOCKFILE-CONTENT-MARKER*) : ;; *) echo "FAIL: MRA_REVIEW_QUOTE_GENERATED=1 should restore full content"; errors=$((errors+1)) ;; esac

# A non-ASCII file name is listed as the name itself. git quotes it as
# "app/\344\275\277.rb" by default, which no suffix or path match recognises.
U="$TEST_DIR/unicode"
git -C "$TEST_DIR" init -b main unicode &>/dev/null
git -C "$U" config user.email t@t.t; git -C "$U" config user.name t
mkdir -p "$U/app/models"
printf 'class A; end\n' > "$U/app/models/使用者.rb"
git -C "$U" add .; git -C "$U" commit -m c1 &>/dev/null
UA=$(git -C "$U" rev-parse HEAD)
printf 'class A; def b; end; end\n' > "$U/app/models/使用者.rb"
git -C "$U" commit -am c2 &>/dev/null
UB=$(git -C "$U" rev-parse HEAD)
unicode_files=$(review_diff_files "$U" range "$UA..$UB")
[[ "$unicode_files" == "app/models/使用者.rb" ]] \
  || { echo "FAIL: range changed-files should name a non-ASCII file as itself: $unicode_files"; errors=$((errors+1)); }
printf '# edited\n' >> "$U/app/models/使用者.rb"
unicode_files=$(review_diff_files "$U" working "")
[[ "$unicode_files" == "app/models/使用者.rb" ]] \
  || { echo "FAIL: working changed-files should name a non-ASCII file as itself: $unicode_files"; errors=$((errors+1)); }

# Where each range's diff ends, in a repository with a root commit, a commit
# whose message contains "..", a two-parent merge and a three-parent merge.
H="$TEST_DIR/heads"
git -C "$TEST_DIR" init -b main heads &>/dev/null
git -C "$H" config user.email t@t.t; git -C "$H" config user.name t
commit_in_heads() {
  git -C "$H" commit -q --allow-empty -m "$1" && git -C "$H" rev-parse HEAD
}
H0=$(commit_in_heads root)
H1=$(commit_in_heads "fix.. the parser")
git -C "$H" checkout -q -b side "$H0"
SIDE=$(commit_in_heads side)
git -C "$H" checkout -q main
git -C "$H" merge -q --no-ff -m merge side
MERGE=$(git -C "$H" rev-parse HEAD)
for branch in o1 o2; do
  git -C "$H" checkout -q -b "$branch" "$MERGE"
  commit_in_heads "$branch" >/dev/null
done
git -C "$H" checkout -q main
git -C "$H" merge -q --no-ff -m octopus o1 o2 >/dev/null
OCTOPUS=$(git -C "$H" rev-parse HEAD)

while IFS='|' read -r mode arg expected; do
  if got=$(review_diff_head "$H" "$mode" "$arg"); then status=placed; else status=unplaced; fi
  [[ "$status:$got" == "$expected" ]] \
    || { echo "FAIL: review_diff_head $mode '$arg' should be [$expected]: [$status:$got]"; errors=$((errors+1)); }
done <<CASES
working||placed:
range|$H0..$H1|placed:$H1
range|$H0...$H1|placed:$H1
range|$H0..|placed:$OCTOPUS
range|$H1^!|placed:$H1
range|$H1^-|placed:$H1
range|$H1|placed:
range|$H0^!|placed:
range|HEAD^{/fix..}|placed:
range|$MERGE^@|placed:$SIDE
range|$OCTOPUS^@|unplaced:
range|no-such-ref..$H1|unplaced:
range|$H0..$H1..$MERGE|unplaced:
CASES

# --- changed lines: what the review's time budget is sized from ---------------
# Added plus deleted lines of the quoted diff. A generated file's content is not
# quoted, so its lines do not count; a binary file has no lines to count.
git -C "$TEST_DIR" init -b main sized &>/dev/null
S="$TEST_DIR/sized"
git -C "$S" config user.email t@t.t; git -C "$S" config user.name t
printf 'one\ntwo\nthree\n' > "$S/src.txt"; printf 'lock-1\n' > "$S/package-lock.json"
git -C "$S" add .; git -C "$S" commit -m base &>/dev/null
S0=$(git -C "$S" rev-parse HEAD)
printf 'one\nTWO\nthree\nfour\n' > "$S/src.txt"
seq 1 400 > "$S/package-lock.json"
printf '\000\001\002' > "$S/blob.bin"
git -C "$S" add .; git -C "$S" commit -m head &>/dev/null
got=$(review_diff_changed_lines "$S" range "$S0..HEAD")
[[ "$got" == 3 ]] || { echo "FAIL: changed lines should be 3 (2 added + 1 deleted): [$got]"; errors=$((errors+1)); }
got=$(MRA_REVIEW_QUOTE_GENERATED=1 review_diff_changed_lines "$S" range "$S0..HEAD")
[[ "$got" == 404 ]] || { echo "FAIL: a quoted generated file's lines count: [$got]"; errors=$((errors+1)); }
printf 'five\n' >> "$S/src.txt"
got=$(review_diff_changed_lines "$S" working "")
[[ "$got" == 1 ]] || { echo "FAIL: working-tree changed lines should be 1: [$got]"; errors=$((errors+1)); }
if review_diff_changed_lines "$S" range "no-such-ref..HEAD" >/dev/null 2>&1; then
  echo "FAIL: a range git cannot diff must fail, not count 0"; errors=$((errors+1))
fi

if [[ $errors -eq 0 ]]; then
  echo "PASS: review-diff range/working tests passed"
else
  echo "FAIL: $errors tests failed"
  exit 1
fi
