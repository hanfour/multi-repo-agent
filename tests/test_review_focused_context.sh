#!/usr/bin/env bash
# build_focused_context: the --add-dir set handed to review agents is the
# unique existing directories of the changed files, in first-seen order, plus
# the project root exactly once.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/args.sh"
source "$MRA_DIR/lib/review-strategy.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PROJ="$TMP/my proj"
mkdir -p "$PROJ/src/a b" "$PROJ/src/lib" "$PROJ/docs"

dirs_of() {
  local -a arr=()
  expand_add_dir_string arr "$1" || { echo "UNPARSEABLE"; return; }
  local i
  for ((i = 1; i < ${#arr[@]}; i += 2)); do printf '%s\n' "${arr[i]}"; done
}

files=$'src/a b/x.ts\nsrc/lib/y.ts\nsrc/a b/z.ts\ngone/q.ts\n\ndocs/r.md'
got=$(dirs_of "$(build_focused_context "$PROJ" "$files")")
want=$(printf '%s\n' "$PROJ/src/a b" "$PROJ/src/lib" "$PROJ/docs" "$PROJ")
[[ "$got" == "$want" ]] && ok "unique existing dirs in order, root last" \
  || fail "dirs: got [$got] want [$want]"

files=$'README.md\nsrc/lib/y.ts'
got=$(dirs_of "$(build_focused_context "$PROJ" "$files")")
want=$(printf '%s\n' "$PROJ" "$PROJ/src/lib")
[[ "$got" == "$want" ]] && ok "root listed once when a root-level file changed" \
  || fail "root file: got [$got] want [$want]"

got=$(build_focused_context "$PROJ" "")
want=$(build_add_dir_string "$PROJ")
[[ "$got" == "$want" ]] && ok "no changed files yields just the root" \
  || fail "empty list: got [$got] want [$want]"

# The string is the same serialisation build_add_dir_string produces, so it
# survives expand_add_dir_string with awkward characters intact.
odd="$TMP/q'uo\"te \$x \`y\`"
mkdir -p "$odd/sub"
got=$(build_focused_context "$odd" "sub/f.ts")
want=$(build_add_dir_string "$odd/sub" "$odd")
[[ "$got" == "$want" ]] && ok "serialisation matches build_add_dir_string" \
  || fail "serialisation: got [$got] want [$want]"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
