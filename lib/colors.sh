#!/usr/bin/env bash
# Color output utility for mra CLI
# Usage: log_success "message" "tag"

readonly CLR_RESET='\033[0m'
readonly CLR_WHITE='\033[1;37m'
readonly CLR_GREEN='\033[0;32m'
readonly CLR_CYAN='\033[0;36m'
readonly CLR_YELLOW='\033[0;33m'
readonly CLR_RED='\033[0;31m'

# Colour only when stdout is a terminal and NO_COLOR is unset or empty
# (https://no-color.org). The check is on fd 1 at the moment of the call, so
# `log_x ... >&2` and log_error are judged by where they actually write.
_log() {
  local color="$1" message="$2" tag="${3:-}" reset="$CLR_RESET"
  if [[ -n "${NO_COLOR:-}" || ! -t 1 ]]; then
    color=""
    reset=""
  fi
  if [[ -n "$tag" ]]; then
    printf "${color}[%s]${reset} %s\n" "$tag" "$message"
  else
    printf "${color}%s${reset}\n" "$message"
  fi
}

log_progress() { _log "$CLR_WHITE" "$1" "${2:-}"; }
log_success()  { _log "$CLR_GREEN" "$1" "${2:-}"; }
log_info()     { _log "$CLR_CYAN"  "$1" "${2:-}"; }
log_warn()     { _log "$CLR_YELLOW" "$1" "${2:-}"; }
# Errors go to stderr: callers often capture a function's stdout as its
# return value, and an error printed to stdout would be silently
# swallowed into that captured value.
log_error()    { _log "$CLR_RED"   "$1" "${2:-}" >&2; }
