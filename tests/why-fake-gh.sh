#!/usr/bin/env bash
# Shared by the tests of `mra why` and of the review that uses it: a fake `gh`
# serving recorded REST responses, and helpers that record them. Source it with
# FAKE_GH_FIXTURES (the response directory) and FAKE_GH_LOG set, then call
# why_install_fake_gh <bin-dir> and put <bin-dir> first on PATH.

# shellcheck shell=bash

# Fake gh: `gh api [-i] <path>` serves $FAKE_GH_FIXTURES/<path with /?&= as _>.json; a
# `.next` file adds a Link rel="next" header; a `.fail` file is printed to
# stderr with exit 1, the way gh reports an HTTP error; a `.sleep` file holds
# the seconds to wait before answering. Anything missing is a 404. Every
# request path is logged.
why_install_fake_gh() {
  local bin="$1"
  mkdir -p "$bin"
  cat > "$bin/gh" <<'GH'
#!/usr/bin/env bash
set -uo pipefail
[[ "${1-}" == api ]] || { echo "fake gh: unsupported: $*" >&2; exit 2; }
shift
include=false; path=""; host=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--include) include=true ;;
    --hostname) host="$2"; shift ;;
    -*) echo "fake gh: unexpected flag $1" >&2; exit 2 ;;
    *) path="$1" ;;
  esac
  shift
done
# Every call names github.com: GH_HOST must not send it to another host.
[[ "$host" == github.com ]] || { echo "fake gh: no --hostname github.com ($*)" >&2; exit 2; }
printf '%s\n' "$path" >> "$FAKE_GH_LOG"
key=$(printf '%s' "$path" | tr '/?&=' '____')
f="$FAKE_GH_FIXTURES/$key"
if [[ -f "$f.sleep" ]]; then sleep "$(cat "$f.sleep")"; fi
if [[ -f "$f.fail" ]]; then cat "$f.fail" >&2; exit 1; fi
if [[ ! -f "$f.json" ]]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
if $include; then
  printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n'
  if [[ -f "$f.next" ]]; then
    printf 'Link: <https://api.github.com/%s&page=2>; rel="next", <https://api.github.com/x?page=2>; rel="last"\r\n' "$path"
  fi
  printf '\r\n'
fi
cat "$f.json"
GH
  chmod +x "$bin/gh"
}

key_of() { printf '%s' "$1" | tr '/?&=' '____'; }
list_path() { printf '%s?per_page=100&page=%s' "$1" "${2:-1}"; }
fx()      { printf '%s' "$2" > "$FAKE_GH_FIXTURES/$(key_of "$1").json"; }
fx_next() { : > "$FAKE_GH_FIXTURES/$(key_of "$1").next"; }
fx_fail() { printf '%s\n' "$2" > "$FAKE_GH_FIXTURES/$(key_of "$1").fail"; }
fx_sleep() { printf '%s\n' "$2" > "$FAKE_GH_FIXTURES/$(key_of "$1").sleep"; }
fx_unsleep() { rm -f "$FAKE_GH_FIXTURES/$(key_of "$1").sleep"; }
fx_unfail() { rm -f "$FAKE_GH_FIXTURES/$(key_of "$1").fail"; }
gh_calls() { grep -c -F -x "$1" "$FAKE_GH_LOG" || true; }
