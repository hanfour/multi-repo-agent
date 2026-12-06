#!/usr/bin/env bash
# PKB build lock (_pkb_lock_* in lib/pkb.sh): one holder under contention, one
# taker of a stale lock, and lock directories left by older mra still honored.
set -uo pipefail
MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/colors.sh"
source "$MRA_DIR/lib/lock.sh"
source "$MRA_DIR/lib/pkb.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 — expected [$2] got [$3]"; fi; }

DEAD_PID=99999999
OLD_STAMP=202001010000

# Eight processes call _pkb_lock_acquire on the same lock at once; prints how
# many got it. A winner stays alive until every contender has tried, because a
# contender that sees a lock whose owner already exited is right to take it over.
race_lock() {
  local dir="$1" n=8 i
  mkdir -p "$dir/won" "$dir/tried"
  for ((i = 1; i <= n; i++)); do
    (
      if _pkb_lock_acquire "$dir/pkb.lock" >/dev/null 2>&1; then
        : > "$dir/won/$i"
      fi
      : > "$dir/tried/$i"
      if [[ -e "$dir/won/$i" ]]; then
        while [[ "$(find "$dir/tried" -type f | wc -l | tr -d ' ')" -lt "$n" ]]; do sleep 0.01; done
      fi
    ) &
  done
  wait
  find "$dir/won" -type f | wc -l | tr -d ' '
}

seed_none()       { :; }
seed_dead_file()  { printf '%s %s\n' "$DEAD_PID" "$(date +%s)" > "$1"; }
seed_dead_dir()   { mkdir "$1" && printf '%s %s\n' "$DEAD_PID" "$(date +%s)" > "$1/owner"; }

# race_rounds <label> <seed function> <rounds>
race_rounds() {
  local label="$1" seed="$2" rounds="$3" trial bad=0 dir
  for ((trial = 0; trial < rounds; trial++)); do
    dir="$TMP/race-$seed-$trial"
    mkdir -p "$dir"
    "$seed" "$dir/pkb.lock"
    [[ "$(race_lock "$dir")" == 1 ]] || bad=$((bad + 1))
  done
  eq "$label: exactly one holder in each of $rounds rounds" "0" "$bad"
  [[ -f "$dir/pkb.lock" ]] && ok "$label: the lock is a regular file afterwards" \
    || fail "$label: the lock is not a regular file afterwards"
  [[ ! -e "$dir/pkb.lock.reap" ]] && ok "$label: no takeover marker is left behind" \
    || fail "$label: a takeover marker was left behind"
}

race_rounds "free lock" seed_none 100
race_rounds "stale lock from a dead owner" seed_dead_file 50
race_rounds "old-mra lock directory from a dead owner" seed_dead_dir 50

# An older mra that is still running holds its lock as a directory.
sleep 300 &
live_pid=$!
lock="$TMP/live-dir/pkb.lock"
mkdir -p "$lock"
printf '%s %s\n' "$live_pid" "$(date +%s)" > "$lock/owner"
if _pkb_lock_acquire "$lock" >/dev/null 2>&1; then
  fail "a live old-mra lock directory was taken"
else
  ok "a live old-mra lock directory reads as held"
fi
eq "the live old-mra owner is untouched" "$live_pid" "$(cut -d' ' -f1 "$lock/owner")"
_pkb_lock_release "$lock"
[[ -f "$lock/owner" ]] && ok "release leaves an old-mra lock it does not own alone" \
  || fail "release removed an old-mra lock it does not own"
kill "$live_pid" 2>/dev/null
wait "$live_pid" 2>/dev/null

# A lock with no owner recorded: an old mra killed between mkdir and writing
# owner, or a new one between creating the file and writing it. Held while it
# is fresh, stale once it has sat that way for a minute, so it cannot wedge
# every later build.
ownerless_case() {
  local label="$1" make="$2" lock="$TMP/$3/pkb.lock"
  mkdir -p "$(dirname "$lock")"
  "$make" "$lock"
  if ( _pkb_lock_acquire "$lock" ) >/dev/null 2>&1; then
    fail "$label: taken while fresh"
  else
    ok "$label: held while fresh"
  fi
  touch -t "$OLD_STAMP" "$lock"
  if _pkb_lock_acquire "$lock" >/dev/null 2>&1; then
    ok "$label: taken once a minute old"
    eq "$label: the new lock records this process" "$BASHPID" "$(cut -d' ' -f1 "$lock" 2>/dev/null)"
    _pkb_lock_release "$lock"
    [[ ! -e "$lock" ]] && ok "$label: released" || fail "$label: still present after release"
  else
    fail "$label: still held a minute later"
  fi
}
make_empty_dir()  { mkdir "$1"; }
make_empty_file() { : > "$1"; }
make_garbage()    { printf 'not an owner\n' > "$1"; }
ownerless_case "old-mra lock directory without owner" make_empty_dir ownerless-dir
ownerless_case "empty lock file" make_empty_file ownerless-file
ownerless_case "unreadable lock file" make_garbage garbage-file

# A crashed takeover leaves its marker. It must not block takeovers forever.
lock="$TMP/stuck-reap/pkb.lock"
mkdir -p "$(dirname "$lock")"
seed_dead_file "$lock"
: > "$lock.reap"
touch -t "$OLD_STAMP" "$lock.reap"
if _pkb_lock_acquire "$lock" >/dev/null 2>&1; then
  ok "an abandoned takeover marker does not block the takeover"
  _pkb_lock_release "$lock"
else
  fail "an abandoned takeover marker blocks the takeover"
fi
[[ ! -e "$lock.reap" ]] && ok "the abandoned takeover marker is cleared" \
  || fail "the abandoned takeover marker remains"

# Only the owner releases.
lock="$TMP/release/pkb.lock"
mkdir -p "$(dirname "$lock")"
if _pkb_lock_acquire "$lock" >/dev/null 2>&1; then ok "a free lock is acquired"; else fail "a free lock was not acquired"; fi
( _pkb_lock_release "$lock" )
[[ -e "$lock" ]] && ok "another process cannot release the lock" || fail "another process released the lock"
if ( _pkb_lock_acquire "$lock" ) >/dev/null 2>&1; then
  fail "a held lock was acquired again"
else
  ok "a held lock is not acquired again"
fi
_pkb_lock_release "$lock"
[[ ! -e "$lock" ]] && ok "the owner releases the lock" || fail "the owner could not release the lock"

# pkb_generate_locked: the lock is held for exactly the build, however it ends.
# pkb_generate is replaced so the test controls how the build ends.
source "$MRA_DIR/lib/pkb-cache.sh"
proj="$TMP/locked-build"
mkdir -p "$proj"
lock="$proj/.mra/pkb.lock"
pkb_generate() {
  [[ -e "$lock" ]] && : > "$TMP/held-during-build"
  case "${BUILD_ENDS:-ok}" in
    fail) return 1 ;;
    hang) printf '%s\n' "$BASHPID" > "$TMP/build-started"; sleep 30 & wait "$!" ;;
  esac
}
rm -f "$TMP/held-during-build"
BUILD_ENDS=ok pkb_generate_locked p "$proj" >/dev/null 2>&1; rc=$?
eq "a successful locked build returns 0" 0 "$rc"
[[ -e "$TMP/held-during-build" ]] && ok "the lock is held while the build runs" || fail "the build ran without the lock"
[[ ! -e "$lock" ]] && ok "a successful build releases the lock" || fail "a successful build left the lock"
[[ -f "$proj/.mra/.gitignore" ]] && ok "the locked build keeps .mra out of git" || fail "the locked build left .mra unignored"

BUILD_ENDS=fail pkb_generate_locked p "$proj" >/dev/null 2>&1; rc=$?
eq "a failed locked build returns its failure" 1 "$rc"
[[ ! -e "$lock" ]] && ok "a failed build releases the lock" || fail "a failed build left the lock"

# TERM goes to the process that runs the build: the subshell holding the lock.
rm -f "$TMP/build-started"
BUILD_ENDS=hang pkb_generate_locked p "$proj" >/dev/null 2>&1 &
job_pid=$!
for _ in $(seq 100); do [[ -s "$TMP/build-started" ]] && break; sleep 0.05; done
builder=$(cat "$TMP/build-started")
kill -TERM "$builder"; wait "$job_pid"; rc=$?
eq "a terminated locked build exits 143" 143 "$rc"
[[ ! -e "$lock" ]] && ok "a terminated build releases the lock" || fail "a terminated build left the lock"
pkill -P "$builder" sleep 2>/dev/null || true

printf '%s %s\n' "$$" "$(date +%s)" > "$lock"
rm -f "$TMP/held-during-build"
out=$(pkb_generate_locked p "$proj" 2>&1); rc=$?
eq "a held lock refuses the build" 1 "$rc"
[[ ! -e "$TMP/held-during-build" ]] && ok "a held lock runs no build" || fail "a held lock still ran the build"
[[ "$out" == *"already running"* ]] && ok "a held lock says a build is already running" || fail "held-lock message: $out"
[[ "$(cat "$lock")" == "$$ "* ]] && ok "a held lock is left with its owner" || fail "a held lock was changed"
rm -f "$lock"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
