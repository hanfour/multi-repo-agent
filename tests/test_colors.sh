#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"

errors=0

output=$(log_progress "testing progress")
if [[ -z "$output" ]]; then echo "FAIL: log_progress empty"; errors=$((errors+1)); fi

output=$(log_success "testing success")
if [[ -z "$output" ]]; then echo "FAIL: log_success empty"; errors=$((errors+1)); fi

output=$(log_info "testing info")
if [[ -z "$output" ]]; then echo "FAIL: log_info empty"; errors=$((errors+1)); fi

output=$(log_warn "testing warn")
if [[ -z "$output" ]]; then echo "FAIL: log_warn empty"; errors=$((errors+1)); fi

# log_error must write to stderr, never stdout: many functions return
# values via stdout command substitution, and an error printed to stdout
# would be swallowed into the captured value instead of shown.
output=$(log_error "testing error" 2>/dev/null)
if [[ -n "$output" ]]; then echo "FAIL: log_error leaked to stdout"; errors=$((errors+1)); fi

output=$(log_error "testing error" 2>&1 >/dev/null)
if [[ "$output" != *"testing error"* ]]; then echo "FAIL: log_error missing on stderr"; errors=$((errors+1)); fi

output=$(log_progress "hello" "test")
if [[ "$output" != *"[test]"* ]]; then echo "FAIL: tag not found"; errors=$((errors+1)); fi
if [[ "$output" != *"hello"* ]]; then echo "FAIL: message not found"; errors=$((errors+1)); fi

# Colour is for a person at a terminal. A pipe, a file or a command
# substitution gets the plain text, so whatever reads it — a script, a log, an
# agent — is not handed escape codes to strip.
ESC=$'\033'
for fn in log_progress log_success log_info log_warn; do
  output=$($fn "plain message" "tag")
  if [[ "$output" != "[tag] plain message" ]]; then
    echo "FAIL: $fn into a pipe should be plain text, got: $(printf '%q' "$output")"; errors=$((errors+1))
  fi
  output=$($fn "plain message")
  if [[ "$output" != "plain message" ]]; then
    echo "FAIL: $fn with no tag into a pipe should be plain text, got: $(printf '%q' "$output")"; errors=$((errors+1))
  fi
done

output=$(log_error "plain message" "tag" 2>&1 >/dev/null)
if [[ "$output" != "[tag] plain message" ]]; then
  echo "FAIL: log_error into a pipe should be plain text, got: $(printf '%q' "$output")"; errors=$((errors+1))
fi

COLOR_TMP=$(mktemp -d)
trap 'rm -rf "$COLOR_TMP"' EXIT
log_success "to a file" "tag" > "$COLOR_TMP/out"
if grep -q "$ESC" "$COLOR_TMP/out"; then
  echo "FAIL: colour codes written to a file"; errors=$((errors+1))
fi

# on_tty <env assignments...>: every log function, run with a terminal on
# stdout and stderr.
on_tty() {
  env -u NO_COLOR "$@" python3 -c '
import pty, sys
sys.exit(pty.spawn(sys.argv[1:]) and 1)
' bash -c 'source "$1/lib/colors.sh"
    log_progress p tag; log_success s tag; log_info i tag; log_warn w tag; log_error e tag; log_info untagged' \
    _ "$SCRIPT_DIR" </dev/null
}

if command -v python3 >/dev/null 2>&1; then
  output=$(on_tty)
  for expected in "${ESC}[1;37m[tag]${ESC}[0m p" "${ESC}[0;32m[tag]${ESC}[0m s" \
      "${ESC}[0;36m[tag]${ESC}[0m i" "${ESC}[0;33m[tag]${ESC}[0m w" \
      "${ESC}[0;31m[tag]${ESC}[0m e" "${ESC}[0;36muntagged${ESC}[0m"; do
    if [[ "$output" != *"$expected"* ]]; then
      echo "FAIL: on a terminal expected $(printf '%q' "$expected") in: $(printf '%q' "$output")"; errors=$((errors+1))
    fi
  done

  output=$(on_tty NO_COLOR=1)
  if [[ "$output" == *"$ESC"* ]]; then
    echo "FAIL: NO_COLOR=1 should disable colour on a terminal: $(printf '%q' "$output")"; errors=$((errors+1))
  fi
  if [[ "$output" != *"[tag] e"* || "$output" != *"untagged"* ]]; then
    echo "FAIL: NO_COLOR=1 dropped text: $(printf '%q' "$output")"; errors=$((errors+1))
  fi

  # An empty NO_COLOR does not count as set (no-color.org).
  output=$(on_tty NO_COLOR=)
  if [[ "$output" != *"${ESC}[0;32m[tag]${ESC}[0m s"* ]]; then
    echo "FAIL: an empty NO_COLOR should leave colour on: $(printf '%q' "$output")"; errors=$((errors+1))
  fi
else
  echo "SKIP: python3 not found, terminal colour cases not run"
fi

if [[ $errors -eq 0 ]]; then
  echo "PASS: all color tests passed"
else
  echo "FAIL: $errors tests failed"
  exit 1
fi
