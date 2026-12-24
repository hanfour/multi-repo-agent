#!/usr/bin/env bash
# The lint gate's own cleanliness check runs shellcheck over the whole tree,
# 2.5 to 3 minutes on CI, where a separate job of the same workflow runs the
# very same command at the same time. The test job may leave it to that job,
# and only then: when it says so, and when the workflow really has a blocking
# step that runs shellcheck over the same files.
#
# A stub stands in for shellcheck and records how it was called, so this file
# takes a second and says nothing about the tree itself.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cat > "$TMP/bin/shellcheck" <<INNER
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TMP/calls"
exit "\${STUB_RC:-0}"
INNER
chmod +x "$TMP/bin/shellcheck"

# A copy of the tree's gate definitions, so a case can change them.
tree() {
  local dir="$TMP/$1"
  mkdir -p "$dir/tests" "$dir/.github/workflows" "$dir/lib"
  cp "$SCRIPT_DIR/tests/test_lint_gate.sh" "$dir/tests/"
  cp "$SCRIPT_DIR/Makefile" "$dir/"
  cp "$SCRIPT_DIR/.github/workflows/repo-tests.yml" "$dir/.github/workflows/"
  printf '%s\n' '#!/usr/bin/env bash' 'true' > "$dir/lib/one.sh"
  printf '%s\n' "$dir"
}
gate() { # <tree> [VAR=value...]
  local dir="$1"; shift
  : > "$TMP/calls"
  # Each case starts without the variable, whatever this file was started with:
  # the CI test job has it set.
  env -u MRA_LINT_GATE_CLEAN_CHECKED_BY_CI_JOB PATH="$TMP/bin:$PATH" "$@" bash "$dir/tests/test_lint_gate.sh" 2>&1
}

T1=$(tree plain)

out=$(gate "$T1"); rc=$?
[[ $rc -eq 0 && -s "$TMP/calls" ]] && ok "the cleanliness check runs shellcheck when nothing says otherwise" \
                                    || fail "shellcheck was not run by default (rc=$rc): $out"
grep -q -- '-S warning' "$TMP/calls" && ok "it runs at the gate severity" || fail "wrong severity: $(cat "$TMP/calls")"
grep -q 'lib/one.sh' "$TMP/calls" && ok "it runs on the files the gate names" || fail "wrong files: $(cat "$TMP/calls")"

out=$(gate "$T1" STUB_RC=1); rc=$?
[[ $rc -ne 0 ]] && ok "a finding fails the gate test" || fail "a finding did not fail the gate test: $out"

out=$(gate "$T1" MRA_LINT_GATE_CLEAN_CHECKED_BY_CI_JOB=1); rc=$?
[[ $rc -eq 0 && ! -s "$TMP/calls" ]] && ok "left to the CI job, shellcheck is not run a second time" \
                                      || fail "shellcheck still ran, or the test failed (rc=$rc): $out"
case "$out" in
  *"left to the CI"*) ok "the report says the check was left to the CI job" ;;
  *) fail "the report does not say the check was skipped: $out" ;;
esac
case "$out" in
  *"agree on severity"*"same file set"*) ok "the two gates are still compared" ;;
  *) fail "the comparison of the two gates was skipped too: $out" ;;
esac

# Only the value 1 means it: a stray value must not switch the check off.
out=$(gate "$T1" MRA_LINT_GATE_CLEAN_CHECKED_BY_CI_JOB=0); rc=$?
[[ -s "$TMP/calls" ]] && ok "any other value leaves the check on" || fail "a value other than 1 switched the check off"

# Nothing to leave it to: the workflow has no blocking shellcheck step.
T2=$(tree no-ci-step)
sed -i.bak '/shellcheck -S/d' "$T2/.github/workflows/repo-tests.yml"
out=$(gate "$T2" MRA_LINT_GATE_CLEAN_CHECKED_BY_CI_JOB=1); rc=$?
[[ $rc -ne 0 ]] && ok "with no CI shellcheck step the gate test fails" || fail "the gate test passed with no CI step: $out"
[[ -s "$TMP/calls" ]] && ok "and the check is not left to a job that does not exist" \
                      || fail "the check was skipped though no CI job runs it"

# The CI step covers fewer files than make lint: it cannot stand in for it.
T3=$(tree fewer-files)
sed -i.bak -E 's#(shellcheck -S warning) lib/\*\.sh #\1 #' "$T3/.github/workflows/repo-tests.yml"
out=$(gate "$T3" MRA_LINT_GATE_CLEAN_CHECKED_BY_CI_JOB=1); rc=$?
[[ $rc -ne 0 ]] && ok "a CI step over fewer files fails the gate test" || fail "file-set drift went unnoticed: $out"
[[ -s "$TMP/calls" ]] && ok "and the check is not left to a job that covers fewer files" \
                      || fail "the check was skipped though the CI job covers fewer files"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
