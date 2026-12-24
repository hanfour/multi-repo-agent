#!/usr/bin/env bash
# mra uses namerefs (local -n), associative arrays and empty-array expansion
# under `set -u`: bash 4.4 or newer. On macOS `/bin/bash` is 3.2, and there mra
# used to die while sourcing its libraries with
#   lib/scan.sh: line 63: unexpected EOF while looking for matching `''
# and exit 0. The guard in bin/mra.sh turns that into one sentence and exit 2.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

# The rule itself, read without running the rest of bin/mra.sh.
eval "$(sed -n '/^_mra_bash_supported()/,/^}/p' "$MRA_DIR/bin/mra.sh")"
if declare -F _mra_bash_supported >/dev/null; then
  _mra_bash_supported 3 2 && fail "bash 3.2 was accepted" || ok "bash 3.2 is refused"
  _mra_bash_supported 4 3 && fail "bash 4.3 was accepted" || ok "bash 4.3 is refused"
  _mra_bash_supported 4 4 && ok "bash 4.4 is accepted" || fail "bash 4.4 was refused"
  _mra_bash_supported 5 0 && ok "bash 5.0 is accepted" || fail "bash 5.0 was refused"
else
  fail "bin/mra.sh has no _mra_bash_supported"
fi

# The guard has to run before anything an old bash cannot parse.
guard_line=$(grep -n '_mra_bash_supported "' "$MRA_DIR/bin/mra.sh" | head -1 | cut -d: -f1)
libs_line=$(grep -n '^MRA_LIBS=(' "$MRA_DIR/bin/mra.sh" | cut -d: -f1)
[[ -n "$guard_line" && -n "$libs_line" && "$guard_line" -lt "$libs_line" ]] \
  && ok "the guard runs before any library is loaded" || fail "guard at line '${guard_line:-none}', libraries at '$libs_line'"

# Against a real old bash where there is one (macOS ships 3.2 as /bin/bash).
old=""
for candidate in /bin/bash /usr/bin/bash; do
  [[ -x "$candidate" ]] || continue
  if "$candidate" -c '(( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) ))' 2>/dev/null; then old="$candidate"; break; fi
done
if [[ -n "$old" ]]; then
  out=$("$old" "$MRA_DIR/bin/mra.sh" integration describe --json 2>&1); rc=$?
  [[ "$rc" -eq 2 ]] && ok "an old bash exits 2" || fail "old bash exited $rc: $out"
  grep -q "bash 4.4" <<<"$out" && ok "the message names the version mra needs" || fail "message: $out"
  grep -q "unexpected EOF\|syntax error" <<<"$out" && fail "an old bash still reached code it cannot parse: $out" || ok "no parse error reaches the user"
  [[ $(wc -l <<<"$out") -le 3 ]] && ok "the refusal is short" || fail "refusal is $(wc -l <<<"$out") lines"
else
  ok "no bash older than 4.4 on this machine; the rule is covered above"
fi

"$BASH" "$MRA_DIR/bin/mra.sh" integration describe --json >/dev/null 2>&1 && ok "the running bash ($BASH_VERSION) still starts mra" || fail "mra no longer starts under $BASH_VERSION"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
