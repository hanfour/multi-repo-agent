#!/usr/bin/env bash
# What a codex run reported, read from its own event stream (issue #106).
#
# `codex exec --json` writes one JSON event per line on stdout. codex's own
# reports are top-level events: `error` (each reconnect notice, then the final
# reason) and `turn.failed`, which repeats the final reason. Everything the
# model or a tool produced, the diff it read and every command's output
# included, arrives only inside `item.*` events. So a failure is classified from
# the top-level events alone, and never from text a pull request could write.
# Before this, mra grepped codex's stderr, where a tool's output line
# "ERROR: unexpected status 401 Unauthorized" is byte-identical to codex's own
# report: a diff could turn an outage into a non-retryable account error, and
# its line was copied into the result message.
#
# The texts matched below are codex's own templates and the provider's status
# line as codex 0.174.0 reports them. They are a codex-version contract, not a
# schema, so a message nothing matches is `unknown`: retryable, never an
# account error.

# Lines of one command's output the transcript shows; the rest is counted.
_MRA_CODEX_TRANSCRIPT_OUTPUT_LINES=20

# _codex_json_supported: whether the codex binary takes `exec --json`. Asked
# once per binary per shell; a shell that asks before it forks (review_project)
# answers every provider call of its review. Without --json, mra falls back to
# reading codex's stderr, which carries tool output too, and says so once.
# The question runs codex outside the review's isolation, so it gets no
# environment, an empty home, and not the run record's descriptors 7 and 8
# (_review_run_records_open): printing help needs none of them. Its 5 s bound
# comes from perl (_mra_bounded_runner); without perl it is unbounded, as every
# other bounded call is, and _codex_events_active needs perl as well.
_codex_json_supported() {
  local bin="${MRA_CODEX_BIN:-codex}" help="" empty_home
  # A codex that is not there has no options to ask about: the call that runs
  # it reports that it was not found (review_call_model).
  command -v "$bin" >/dev/null 2>&1 || return 1
  if [[ "${_MRA_CODEX_JSON_BIN:-}" != "$bin" ]]; then
    local -a probe=()
    _mra_bounded_runner probe 5 "$bin"
    if empty_home=$(mktemp -d "${TMPDIR:-/tmp}/mra-codex-probe.XXXXXX"); then
      help=$(env -i PATH="$PATH" HOME="$empty_home" CODEX_HOME="$empty_home" TMPDIR="${TMPDIR:-/tmp}" \
        "${probe[@]}" exec --help </dev/null 2>/dev/null 7<&- 8>&-) || true
      rm -rf "$empty_home"
    fi
    _MRA_CODEX_JSON_BIN="$bin" _MRA_CODEX_JSON=0
    if [[ "$help" =~ (^|$'\n')[[:space:]]+--json([[:space:],]|$) ]]; then
      _MRA_CODEX_JSON=1
    else
      log_warn "codex exec has no --json option: codex failures are classified from its stderr, which also carries tool output (degraded; upgrade codex)" "review" >&2
    fi
  fi
  [[ "$_MRA_CODEX_JSON" == 1 ]]
}

# The reason a message from codex names, from a fixed set. A reconnect notice
# ("Reconnecting... 2/5 (<reason>)") is classified by the reason it carries.
_CODEX_REASON_JQ='
def codex_reason:
  if test("^Reconnecting\\.\\.\\. waiting for network") then "network"
  else ((capture("^Reconnecting\\.\\.\\. [^(]*\\((?<r>.*)\\)$"; "p") | .r) // .)
    | if test("^Codex ran out of room in the model.s context window|input exceeds the maximum length|context_length_exceeded"; "i") then "context_window"
      elif test("^Quota exceeded\\.|insufficient_quota|INSUFFICIENT_BALANCE") then "quota"
      elif test("^unexpected status (401|403) |GROUP_NOT_ALLOWED|API_KEY_REQUIRED|INVALID_API_KEY") then "account"
      elif test("^unexpected status 5[0-9][0-9] ") then "server_error"
      elif test("^We.re currently experiencing high demand") then "high_demand"
      elif test("^stream disconnected before completion") then "stream_disconnected"
      elif test("^exceeded retry limit, last status: 429|^unexpected status 429 ") then "rate_limited"
      elif test("^Connection failed") then "network"
      else "unknown" end
  end;
def classify($rc):
  if . == null then (if $rc == 142 then "hang" else "unknown" end)
  else codex_reason | if . == "unknown" and $rc == 142 then "hang" else . end end;
'

# _codex_failure_report <json|plain> <rc> <stdout-file> <stderr-file>
# Why a codex run that exited <rc> failed, as {"reason": <reason>, "said":
# <codex's own words or null>}. With --json, the words are turn.failed's message,
# or the last top-level error event when the run was killed before it ended. A
# run with no events at all never started. Without --json they are the last
# "ERROR:" line of stderr, which a tool can print too: that mode is degraded.
_codex_failure_report() {
  local mode="$1" rc="$2" out="$3" err="$4"
  if [[ "$mode" == "json" ]]; then
    jq -cRn --argjson rc "$rc" "$_CODEX_REASON_JQ"'
      [inputs | fromjson? | objects | select(.type | type == "string")] as $ev
      | if ($ev | length) == 0 then {reason: (if $rc == 142 then "hang" else "not_started" end), said: null}
        else (([$ev[] | select(.type == "turn.failed") | .error.message? | strings] | last)
              // ([$ev[] | select(.type == "error") | .message? | strings] | last)) as $m
          | {reason: ($m | classify($rc)), said: $m}
        end' <"$out"
  else
    jq -cRn --argjson rc "$rc" "$_CODEX_REASON_JQ"'
      ([inputs | select(test("^error: "; "i")) | sub("^error: "; ""; "i")] | last) as $m
      | {reason: ($m | classify($rc)), said: $m}' <"$err"
  fi
}

# _codex_failure_json <reason>: {code, retryable, message} for a caller to act
# on. Every message is a fixed sentence: nothing from the provider's response,
# its URL or the run's output reaches it. Prints nothing for a reason not here.
_codex_failure_json() {
  local code retryable message
  case "$1" in
    context_window) code=input_too_large retryable=false
      message="the review input is larger than the model accepts (codex ran out of room in its context window); a smaller diff or a model with a larger context window is needed" ;;
    account) code=provider_account retryable=false
      message="the model provider refused the account (authentication or access); check the codex API key and the account it belongs to" ;;
    quota) code=provider_account retryable=false
      message="the model provider account has no quota or balance left; check its plan and billing" ;;
    server_error) code=provider_unavailable retryable=true
      message="the model provider returned a server error; a retry may succeed" ;;
    high_demand) code=provider_unavailable retryable=true
      message="the model provider reported high demand; a retry may succeed" ;;
    stream_disconnected) code=provider_unavailable retryable=true
      message="the model provider's response stream ended before it completed; a retry may succeed" ;;
    rate_limited) code=provider_unavailable retryable=true
      message="the model provider rate-limited the review and codex's own retries ran out; a later retry may succeed" ;;
    network) code=provider_unavailable retryable=true
      message="codex could not reach the model provider and was stopped while still reconnecting; a retry may succeed" ;;
    hang) code=provider_unavailable retryable=true
      message="codex stopped making progress and was stopped by mra's watchdog; a retry may succeed" ;;
    not_started) code=provider_unavailable retryable=true
      message="codex did not start: it exited before reporting any event; check that the codex CLI runs" ;;
    not_found) code=provider_unavailable retryable=false
      message="the codex CLI was not found on the PATH of the process that ran the review; install it there or point MRA_CODEX_BIN at it" ;;
    unknown) code=analysis_incomplete retryable=true
      message="codex reported an error mra does not recognise; a retry may succeed" ;;
    *) return 0 ;;
  esac
  jq -cn --arg code "$code" --argjson retryable "$retryable" --arg message "$message" \
    '{code: $code, retryable: $retryable, message: $message}'
}

# Settings mra forwards from the operator's config.toml because
# --ignore-user-config would drop them (_review_codex_runtime_overrides). The
# review works without any of them, so one that codex refuses is left out.
_MRA_CODEX_OPTIONAL_SETTINGS="model_context_window model_auto_compact_token_limit service_tier disable_response_storage"

# _codex_refused_setting <stdout-file> <stderr-file>: the optional setting a
# codex that never started refused, if that is why it did not start. codex
# 0.179.0 only warns about a setting it no longer knows in config.toml, and
# exits on the same setting given as `-c`:
#   Error: unknown configuration field `<key>` for -c/--config. ...
# Read only when codex wrote nothing on stdout: it had run no model and no
# tool, so the line is codex's own. The key must be one of the names above,
# so nothing else on stderr can choose what is removed.
_codex_refused_setting() {
  local out="$1" err="$2" line key
  [[ ! -s "$out" && -s "$err" ]] || return 1
  IFS= read -r line <"$err" || [[ -n "$line" ]] || return 1
  [[ "$line" =~ ^Error:\ unknown\ configuration\ field\ \`([A-Za-z0-9_.]+)\`\ for\ -c/--config ]] || return 1
  for key in $_MRA_CODEX_OPTIONAL_SETTINGS; do
    [[ "$key" != "${BASH_REMATCH[1]}" ]] || { printf '%s' "$key"; return 0; }
  done
  return 1
}

# _codex_drop_setting <args-array-name> <key>: remove `-c <key>=...` from the
# arguments. Fails when the arguments did not carry it, so a codex that keeps
# naming the same setting cannot be rerun forever.
_codex_drop_setting() {
  local -n _cds_args="$1"
  local key="$2" i found=1
  local -a kept=()
  for ((i = 0; i < ${#_cds_args[@]}; i++)); do
    if [[ "${_cds_args[i]}" == "-c" && "${_cds_args[i+1]:-}" == "$key="* ]]; then
      i=$((i + 1)); found=0
      continue
    fi
    kept+=("${_cds_args[i]}")
  done
  _cds_args=("${kept[@]}")
  return "$found"
}

# Whether mra itself may retry a codex run that failed for <reason>: only for a
# provider that may answer next time. A codex that never started would not.
_codex_reason_retried() {
  case "$1" in
    server_error|high_demand|stream_disconnected|rate_limited|network) return 0 ;;
    *) return 1 ;;
  esac
}

# _codex_events_active <window> <events-file>: whether a run killed at its bound
# was still working. Its last event must be work (a turn or an item, other than
# an error item) written within <window> seconds. A provider that is only
# reconnecting writes top-level `error` events, and that is waiting, not work:
# it is a hang, and a hang is retried once. A last line without its newline
# was still being written, which is work. The last complete line is read whole,
# however long: a fixed tail window would cut a long event and misread it.
_codex_events_active() {
  perl -MJSON::PP -e '
    my ($window, $file) = @ARGV;
    my @st = stat($file) or exit 1;
    my $size = $st[7];
    exit 1 unless $size > 0 && time - $st[9] <= $window;
    open(my $fh, "<", $file) or exit 1;
    binmode $fh;
    my $end = $size;
    seek($fh, $end - 1, 0); read($fh, my $c, 1);
    exit 0 unless $c eq "\n";
    # Skip trailing blank lines, then find where the last line starts.
    while ($end > 0) { seek($fh, $end - 1, 0); read($fh, $c, 1); last unless $c =~ /\s/; $end--; }
    exit 1 if $end == 0;
    my ($start, $chunk) = ($end, 65536);
    FIND: while ($start > 0) {
      my $from = $start > $chunk ? $start - $chunk : 0;
      seek($fh, $from, 0); read($fh, my $buf, $start - $from);
      my $nl = rindex($buf, "\n");
      if ($nl >= 0) { $start = $from + $nl + 1; last FIND; }
      $start = $from;
    }
    seek($fh, $start, 0); read($fh, my $line, $end - $start);
    my $ev = eval { JSON::PP::decode_json($line) };
    exit 1 unless ref $ev eq "HASH";
    my $item = ref $ev->{item} eq "HASH" ? ($ev->{item}{type} // "") : "";
    exit 1 if $item eq "error";
    exit(($ev->{type} // "") =~ /^(turn\.started|turn\.completed|item\.(started|updated|completed))$/ ? 0 : 1);
  ' "$1" "$2"
}

# _codex_events_render <events-file> <model> <provider> <sandbox> <effort>
# The transcript codex used to print on stderr, from its events: what the model
# said, each command with its exit code and output (the first
# _MRA_CODEX_TRANSCRIPT_OUTPUT_LINES lines), codex's errors and warnings, and
# the token usage. The header fields are not in any event; they are mra's own
# arguments.
_codex_events_render() {
  local file="$1"
  printf 'codex exec: model %s, provider %s, sandbox %s, reasoning effort %s\n' \
    "${2:-default}" "${3:-default}" "${4:-default}" "${5:-default}"
  jq -Rrn --argjson max "$_MRA_CODEX_TRANSCRIPT_OUTPUT_LINES" '
    def clip: (rtrimstr("\n") | split("\n")) as $l
      | if ($l | length) > $max then $l[:$max] + ["... +\(($l | length) - $max) lines"] else $l end
      | join("\n");
    inputs | fromjson? | objects
    | if .type == "thread.started" then "session id: \(.thread_id)"
      elif .type == "item.started" and .item.type? == "command_execution" then "exec\n\(.item.command)"
      elif .type == "item.completed" and (.item | type) == "object" then
        .item as $i
        | if $i.type == "agent_message" then "codex\n\($i.text)"
          elif $i.type == "reasoning" then "thinking\n\($i.text // "")"
          elif $i.type == "command_execution" then
            (if $i.exit_code == 0 then " succeeded:" else " exited \($i.exit_code // "?"):" end)
            + (if (($i.aggregated_output // "") | length) > 0 then "\n" + ($i.aggregated_output | clip) else "" end)
          elif $i.type == "error" then "warning: \($i.message)"
          else "[\($i.type)]" end
      elif .type == "error" then "ERROR: \(.message)"
      elif .type == "turn.failed" then "ERROR: \(.error.message)"
      elif .type == "turn.completed" then
        .usage as $u
        | "tokens used: input \($u.input_tokens // 0) (cached \($u.cached_input_tokens // 0)), output \($u.output_tokens // 0) (reasoning \($u.reasoning_output_tokens // 0))"
      else empty end' <"$file"
}

# The last thing the model said, from the events: what `-o` holds, for a run
# whose `-o` file stayed empty.
_codex_events_last_message() {
  jq -Rrn '[inputs | fromjson? | objects
    | select(.type == "item.completed" and .item.type? == "agent_message") | .item.text | strings] | last // empty' <"$1"
}
