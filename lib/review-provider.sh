#!/usr/bin/env bash
# Provider policy + invocation helpers for mra review.
#
# Review defaults to Codex, while Claude remains available as an explicit
# provider or fallback. The helpers here keep provider selection separate from
# review prompt construction and PR posting.
# shellcheck source=lib/codex-events.sh
source "$(dirname "${BASH_SOURCE[0]}")/codex-events.sh"

_review_config_value() {
  local key="$1" val
  val=$(config_get "review.$key" 2>/dev/null) || val=""
  [[ "$val" == "null" ]] && val=""
  printf '%s' "$val"
}

review_provider_default_mode() {
  local v config_version
  v=$(_review_config_value "providerMode")
  config_version=$(config_get "configVersion" 2>/dev/null || true)
  if [[ -z "$v" && ( -z "$config_version" || "$config_version" == "null" ) ]]; then
    printf '%s' "claude"
    return 0
  fi
  printf '%s' "${v:-codex}"
}

review_provider_allow_user_override() {
  local v
  v=$(_review_config_value "allowUserOverride")
  [[ "$v" == "true" || "$v" == "1" ]]
}

review_provider_validate_name() {
  case "$1" in
    claude|codex|fallback|dual) return 0 ;;
    *) return 1 ;;
  esac
}

review_provider_effective() {
  local requested="${1:-}" configured
  configured="${MRA_REVIEW_PROVIDER:-$(review_provider_default_mode)}"
  [[ -z "$configured" ]] && configured="codex"

  if ! review_provider_validate_name "$configured"; then
    log_error "invalid configured review provider: $configured (use claude|codex|fallback|dual)" "review"
    return 1
  fi

  if [[ -z "$requested" ]]; then
    printf '%s' "$configured"
    return 0
  fi
  if ! review_provider_validate_name "$requested"; then
    log_error "invalid --provider value: $requested (use claude|codex|fallback|dual)" "review"
    return 1
  fi

  if [[ "$requested" != "$configured" && "${MRA_REVIEW_ADMIN_OVERRIDE:-}" != "1" ]] && ! review_provider_allow_user_override; then
    log_error "--provider $requested is blocked by review.allowUserOverride=false (configured provider: $configured)" "review"
    return 1
  fi

  printf '%s' "$requested"
}

review_provider_primary() {
  local v
  v=$(_review_config_value "primaryProvider")
  printf '%s' "${v:-codex}"
}

review_provider_secondary() {
  local v
  v=$(_review_config_value "secondaryProvider")
  printf '%s' "${v:-claude}"
}

review_provider_dual_merge_policy() {
  local v
  v=$(_review_config_value "dualMergePolicy")
  case "${v:-union}" in
    union|primary|intersection) printf '%s' "${v:-union}" ;;
    *) printf '%s' "union" ;;
  esac
}

_review_provider_validate_backend() {
  case "$1" in
    claude|codex) return 0 ;;
    *) return 1 ;;
  esac
}

review_provider_effective_model() {
  local provider="$1" cli_model="${2:-}" cli_model_provided="${3:-false}" cfg
  if [[ "$cli_model_provided" == "true" ]]; then
    printf '%s' "$cli_model"
    return 0
  fi

  cfg=$(_review_config_value "models.$provider")
  if [[ -n "$cfg" ]]; then
    printf '%s' "$cfg"
  elif [[ "$provider" == "claude" ]]; then
    printf '%s' "sonnet"
  else
    # Empty means "use the Codex CLI configured default". This avoids baking a
    # model slug into MRA that may not exist in every Codex installation.
    printf '%s' ""
  fi
}

# Codex reviews run with --ignore-user-config, so ~/.codex/config.toml never
# reaches the child and its model_reasoning_effort is silently ignored. The
# effort therefore has to travel as an explicit -c override, or every review
# runs at whatever the Codex CLI defaults to. Empty means "defer to that
# default"; the value is spliced into a TOML string, so it is whitelisted the
# same way the provider transport overrides are.
review_provider_codex_reasoning_effort() {
  local v
  v=$(_review_config_value "codexReasoningEffort")
  [[ -n "$v" ]] || return 0
  if [[ ! "$v" =~ ^[A-Za-z0-9._-]+$ ]]; then
    log_warn "ignoring invalid review.codexReasoningEffort='$v' (expected an identifier such as max, xhigh, high)" "review" >&2
    return 0
  fi
  printf '%s' "$v"
}

review_provider_label() {
  local provider="$1" model="${2:-}"
  if [[ -n "$model" ]]; then
    printf '%s (%s)' "$provider" "$model"
  else
    printf '%s (default model)' "$provider"
  fi
}

_review_sandbox_quote() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

_review_sandbox_canonical_path() {
  local path="$1" parent base real_parent
  parent=$(dirname "$path")
  base=$(basename "$path")
  if [[ -d "$parent" ]]; then
    real_parent=$(cd "$parent" && pwd -P) || real_parent="$parent"
    printf '%s/%s' "$real_parent" "$base"
  else
    printf '%s' "$path"
  fi
}

# _review_codex_provider_overrides <out-array-name>
# The validated `-c ...` transport overrides codex needs when it runs with an
# isolated CODEX_HOME, which has no config.toml of its own. MUST be called
# BEFORE the isolation redirects CODEX_HOME — it reads the operator's real
# config to learn where their relay is.
#
# Without these codex silently falls back to api.openai.com and every call comes
# back 401 with a key that is perfectly valid for the relay it never reached.
# Shared by the review and plan paths: a second copy of this parsing would
# drift, and the values are security-relevant (they decide where the prompt is
# sent), so each is pattern-validated before being spliced into TOML.
_review_codex_provider_overrides() {
  local -n _rcpo_out="$1"
  local codex_config provider_name base_url wire_api requires_openai_auth
  codex_config="${CODEX_HOME:-${HOME:-}/.codex}/config.toml"
  provider_name=$(_review_toml_string_value "$codex_config" "" model_provider)
  # A ChatGPT login is used through codex's built-in provider. The defaults
  # below would send it to api.openai.com, which answers that login 401. A
  # provider the operator configured is still forwarded.
  if [[ -z "$provider_name" && "$(_review_codex_operator_login_kind)" == chatgpt* ]]; then
    _rcpo_out=()
    return 0
  fi
  [[ "$provider_name" =~ ^[A-Za-z0-9._-]+$ ]] || provider_name="OpenAI"
  base_url=$(_review_toml_string_value "$codex_config" "model_providers.$provider_name" base_url)
  wire_api=$(_review_toml_string_value "$codex_config" "model_providers.$provider_name" wire_api)
  requires_openai_auth=$(_review_toml_string_value "$codex_config" "model_providers.$provider_name" requires_openai_auth)
  [[ "$base_url" =~ ^https://[A-Za-z0-9._:/-]+$ ]] || base_url="https://api.openai.com/v1"
  [[ "$wire_api" =~ ^(responses|chat)$ ]] || wire_api="responses"
  _rcpo_out=(
    -c "model_provider=\"$provider_name\""
    -c "model_providers.$provider_name.name=\"$provider_name\""
    -c "model_providers.$provider_name.base_url=\"$base_url\""
    -c "model_providers.$provider_name.wire_api=\"$wire_api\""
  )
  if [[ "$requires_openai_auth" == "true" || "$requires_openai_auth" == "false" ]]; then
    _rcpo_out+=(-c "model_providers.$provider_name.requires_openai_auth=$requires_openai_auth")
  fi
}

# _review_write_codex_sandbox_profile <profile> <original-home> <model-home> <writable-root>...
#
# mra is the ONLY sandbox around codex, so this profile has to carry the write
# protection too.
#
# codex sandboxes every tool command it runs by applying a deny-default seatbelt
# profile. macOS refuses that when the process is already sandboxed —
# `sandbox-exec: sandbox_apply: Operation not permitted` — so wrapping codex made
# every command fail: no file reads, no grep, no git, on every macOS machine,
# silently, while the review prompt instructed the model to verify by reading
# code. Measured A/B: identical codex invocation succeeds unwrapped and fails
# wrapped. No outer profile can fix it; nesting a deny-default profile is refused
# regardless of how permissive the outer one is.
#
# The invocation therefore tells codex not to sandbox itself. That hands this
# profile a responsibility it did not have: it used to be `(allow default)` plus
# credential denials, which permitted writes anywhere — weaker than the codex
# sandbox it now replaces. Writes are denied by default and re-allowed only for
# the model home, the review's own working roots, the temporary directory and
# the standard devices.
_review_write_codex_sandbox_profile() {
  local profile="$1" original_home="$2" model_home="${3:-}" path quoted
  shift 3 2>/dev/null || shift $#
  local writable_roots=("$@")
  {
    echo "(version 1)"
    echo "(allow default)"
    for path in /bin/ps /usr/bin/ps /sbin/sysctl /usr/sbin/sysctl; do
      quoted=$(_review_sandbox_quote "$path")
      echo "(deny process-exec (literal $quoted))"
    done
    for path in \
      "$(_review_codex_home "$original_home")" \
      "$original_home/.codex" \
      "$original_home/.claude" \
      "$original_home/.config/gh" \
      "$original_home/.ssh" \
      "$original_home/.aws" \
      "$original_home/.gnupg" \
      "$original_home/.docker" \
      "$original_home/.netrc" \
      "$original_home/.npmrc" \
      "$original_home/.pypirc"
    do
      path=$(_review_sandbox_canonical_path "$path")
      quoted=$(_review_sandbox_quote "$path")
      echo "(deny file-read* (subpath $quoted))"
      echo "(deny file-write* (subpath $quoted))"
    done

    # Write protection, previously supplied by codex's own sandbox.
    echo "(deny file-write*)"
    local root
    for root in "$model_home" "${writable_roots[@]}" "${TMPDIR:-/tmp}"; do
      [[ -n "$root" ]] || continue
      root=$(_review_sandbox_canonical_path "$root")
      quoted=$(_review_sandbox_quote "$root")
      echo "(allow file-write* (subpath $quoted))"
    done
    # Redirection, pipes and terminal output must keep working or every command
    # the model runs fails on its own stdout.
    echo '(allow file-write-data (literal "/dev/null") (literal "/dev/zero") (literal "/dev/stdout") (literal "/dev/stderr") (literal "/dev/tty"))'
    echo '(allow file-write* (regex #"^/dev/fd/"))'
    # codex runs shell commands through a pseudo-terminal, which needs
    # /dev/ptmx opened read-write and the allocated /dev/ttysNNN. Denying them
    # does not merely lose colour: the process cannot be created at all
    # ("Failed to create unified exec process: No such file or directory"), so
    # every command the model runs fails — the same symptom the nested sandbox
    # produced, from a different cause.
    echo '(allow file-write* (literal "/dev/ptmx"))'
    echo '(allow file-write* (regex #"^/dev/ttys[0-9]+$"))'
    echo '(allow pseudo-tty)'
  } > "$profile"
  chmod 600 "$profile"
}

_review_without_github_credentials() {
  (
    _review_run_records_detach
    local original_home="${HOME:-}" model_home prefix codex_sandbox_profile="" codex_auth_file="" codex_auth_deleter="" claude_sandbox_profile=""
    prefix="${MRA_REVIEW_MODEL_HOME:-${TMPDIR:-/tmp}/mra-review-model-home-${UID:-user}}"
    model_home=$(mktemp -d "${prefix}.XXXXXX") || return 1
    trap 'chmod -R u+w "$model_home" 2>/dev/null || true; rm -rf "$model_home"' EXIT HUP INT TERM
    mkdir -p "$model_home/.config" "$model_home/gh" "$model_home/.codex" "$model_home/.claude"
    chmod 700 "$model_home" "$model_home/.config" "$model_home/gh" "$model_home/.codex" "$model_home/.claude"
    if [[ "${MRA_REVIEW_AUTH_PROVIDER:-}" == "codex" ]]; then
      codex_auth_file="$model_home/.codex/auth.json"
      local codex_login_kind=""
      _review_copy_auth_file "$(_review_codex_home "$original_home")/auth.json" "$codex_auth_file"
      [[ ! -s "$codex_auth_file" ]] || codex_login_kind=$(_review_codex_login_kind "$codex_auth_file")
      case "$codex_login_kind" in
        api_key) ;;
        chatgpt)
          # The copy can use the login but cannot renew it. A renewal replaces
          # the refresh token, and one made in this throwaway home would leave
          # the operator's own file holding a token that no longer works.
          # codex accepts an empty refresh token and refuses a missing one.
          local codex_auth_tmp="$codex_auth_file.tmp"
          if ! ( umask 077; jq -c '.tokens.refresh_token = ""' "$codex_auth_file" > "$codex_auth_tmp" ) ||
              ! mv "$codex_auth_tmp" "$codex_auth_file"; then
            rm -f "$codex_auth_tmp" "$codex_auth_file"
            log_error "could not prepare the codex login for the isolated review" "review" >&2
            return 1
          fi
          ;;
        chatgpt_expired)
          rm -f "$codex_auth_file"
          log_error "the codex ChatGPT login has expired; run codex once as the operator to renew it, or run codex login" "review" >&2
          return 1
          ;;
        *)
          rm -f "$codex_auth_file"
          log_error "codex review requires an owner-controlled ~/.codex/auth.json OPENAI_API_KEY, or a ChatGPT login made with codex login" "review" >&2
          return 1
          ;;
      esac
      codex_sandbox_profile="$model_home/codex-sensitive.sb"
      local -a _sandbox_roots=()
      if [[ -n "${MRA_REVIEW_SANDBOX_WRITABLE_ROOTS:-}" ]]; then
        while IFS= read -r _root; do
          [[ -n "$_root" ]] && _sandbox_roots+=("$_root")
        done <<< "$MRA_REVIEW_SANDBOX_WRITABLE_ROOTS"
      fi
      _review_write_codex_sandbox_profile "$codex_sandbox_profile" "$original_home" \
        "$model_home" "${_sandbox_roots[@]}" || return 1
    else
      _review_provision_claude_credential "$original_home" "$model_home" || return 1
      # The token reaches claude through its environment and nowhere else. With
      # none provisioned (a pinned config dir, a copied login), one inherited
      # from the caller must not override the login that was chosen.
      local claude_token_file
      claude_token_file=$(_review_claude_token_file "$model_home")
      if [[ -s "$claude_token_file" ]]; then
        CLAUDE_CODE_OAUTH_TOKEN=$(cat "$claude_token_file"); export CLAUDE_CODE_OAUTH_TOKEN
      else
        unset CLAUDE_CODE_OAUTH_TOKEN
      fi
      rm -f "$claude_token_file"
      # A claude review whose artifact promises a sandboxed run gets the same
      # outer sandbox as codex: no reading the operator's credentials, no
      # writing outside this review's own directories. The profile reaches
      # claude_invoke, which wraps the binary itself (a shell function cannot be
      # run by sandbox-exec).
      if [[ "${MRA_REVIEW_SANDBOXED_CONTEXT:-}" == "1" ]]; then
        if command -v sandbox-exec >/dev/null 2>&1; then
          claude_sandbox_profile="$model_home/claude-sensitive.sb"
          local -a _claude_sandbox_roots=()
          if [[ -n "${MRA_REVIEW_SANDBOX_WRITABLE_ROOTS:-}" ]]; then
            while IFS= read -r _root; do
              [[ -n "$_root" ]] && _claude_sandbox_roots+=("$_root")
            done <<< "$MRA_REVIEW_SANDBOX_WRITABLE_ROOTS"
          fi
          _review_write_codex_sandbox_profile "$claude_sandbox_profile" "$original_home" \
            "$model_home" "${_claude_sandbox_roots[@]}" || return 1
          export MRA_CLAUDE_SANDBOX_PROFILE="$claude_sandbox_profile"
        elif [[ "${MRA_REVIEW_ALLOW_UNSANDBOXED_CLAUDE:-}" != "1" ]]; then
          log_error "claude requires sandbox-exec to block access to local credentials; set MRA_REVIEW_ALLOW_UNSANDBOXED_CLAUDE=1 to run without it (the model can then read ~/.ssh, ~/.aws and other credentials)" "review" >&2
          return 1
        fi
      fi
    fi
    unset GH_TOKEN GITHUB_TOKEN
    # Auth-file lifetime (issue #17): the codex CLI re-reads auth.json on
    # stream reconnects, so the copied key must live for the whole invocation
    # — it is removed right after the child exits (and by the EXIT trap). A
    # fixed early-delete timer turned every transient relay drop into a
    # guaranteed 401. MRA_CODEX_AUTH_FILE_TTL_SECONDS is now opt-in: set it to
    # restore a hard deletion deadline (0 = delete immediately).
    _codex_start_auth_deleter() {
      local auth_file="$1"
      [[ -n "${MRA_CODEX_AUTH_FILE_TTL_SECONDS:-}" ]] || return 0
      ( sleep "$MRA_CODEX_AUTH_FILE_TTL_SECONDS"; rm -f "$auth_file" ) &
      codex_auth_deleter=$!
    }
    # Kill the deleter instead of waiting it out: waiting on a still-sleeping
    # TTL timer kept the review blocked long after codex exited (issue #18's
    # wait-on-sleeper hang). The auth file is already removed by the caller.
    _codex_stop_auth_deleter() {
      [[ -n "$codex_auth_deleter" ]] || return 0
      kill "$codex_auth_deleter" 2>/dev/null || true
      wait "$codex_auth_deleter" 2>/dev/null || true
    }
    export HOME="$model_home"
    export XDG_CONFIG_HOME="$model_home/.config"
    export GH_CONFIG_DIR="$model_home/gh"
    export GIT_CONFIG_GLOBAL=/dev/null
    export CODEX_HOME="$model_home/.codex"
    local rc=0
    if [[ "${MRA_REVIEW_AUTH_PROVIDER:-}" == "codex" ]]; then
      if ! command -v sandbox-exec >/dev/null 2>&1; then
        if [[ "${MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX:-}" == "1" ]]; then
          _codex_start_auth_deleter "$codex_auth_file"
          "$@" || rc=$?
          rm -f "$codex_auth_file"
          _codex_stop_auth_deleter
          return "$rc"
        fi
        log_error "codex requires sandbox-exec to block access to local credentials; set MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 to run without it (the model can then read ~/.ssh, ~/.aws and other credentials)" "review" >&2
        return 1
      fi
      _codex_start_auth_deleter "$codex_auth_file"
      sandbox-exec -f "$codex_sandbox_profile" "$@" || rc=$?
      rm -f "$codex_auth_file"
      _codex_stop_auth_deleter
    else
      "$@" || rc=$?
    fi
    return "$rc"
  )
}

_review_file_owner_uid() {
  local uid
  uid=$(stat -c '%u' "$1" 2>/dev/null || true)
  if [[ "$uid" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$uid"
    return 0
  fi
  uid=$(stat -f '%u' "$1" 2>/dev/null || true)
  if [[ "$uid" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$uid"
    return 0
  fi
  return 1
}

# Where the operator's codex keeps its login and config: CODEX_HOME when it is
# set, as codex itself reads it, else ~/.codex under <home>.
_review_codex_home() {
  printf '%s' "${CODEX_HOME:-${1:-${HOME:-}}/.codex}"
}

# _review_codex_login_kind <auth-file>
# What the file can log codex in with: `api_key` (a non-empty OPENAI_API_KEY),
# `chatgpt` (the tokens `codex login` stores for a ChatGPT account), or
# `chatgpt_expired` when that access token's own `exp` has passed. Prints
# nothing for a file with neither, or one that cannot be read. An access token
# whose expiry cannot be read is `chatgpt`: codex decides.
_review_codex_login_kind() {
  jq -r --argjson now "$(date +%s)" '
    def expiry: (split(".")[1] // "") | gsub("-"; "+") | gsub("_"; "/")
      | (. + "===")[0:(length + ((4 - (length % 4)) % 4))]
      | (try (@base64d | fromjson | .exp) catch null);
    if (.OPENAI_API_KEY | type == "string" and length > 0) then "api_key"
    elif (.tokens.access_token? | type == "string" and length > 0) then
      (.tokens.access_token | expiry) as $exp
      | if ($exp | type) == "number" and $exp <= $now then "chatgpt_expired" else "chatgpt" end
    else empty end' "$1" 2>/dev/null || true
}

# The kind of the operator's own codex login, or nothing: the file must be a
# regular file this user owns, as _review_copy_auth_file requires.
_review_codex_operator_login_kind() {
  local source owner
  source="$(_review_codex_home "${1:-}")/auth.json"
  [[ -f "$source" && ! -L "$source" ]] || return 0
  owner=$(_review_file_owner_uid "$source") || return 0
  [[ "$owner" == "$(id -u)" ]] || return 0
  _review_codex_login_kind "$source"
}

_review_copy_auth_file() {
  local source="$1" target="$2" owner
  [[ -f "$source" && ! -L "$source" ]] || return 0
  owner=$(_review_file_owner_uid "$source") || return 0
  [[ "$owner" == "$(id -u)" ]] || return 0
  mkdir -p "$(dirname "$target")"
  cp "$source" "$target"
  chmod 600 "$target"
}

# The command that reads a Keychain item: the test seam, else macOS `security`.
_review_keychain_reader() {
  local reader="${MRA_SECURITY_KEYCHAIN_READER:-}"
  if [[ -z "$reader" ]] && command -v security >/dev/null 2>&1; then
    reader=security
  fi
  printf '%s' "$reader"
}

# The Keychain account the login is stored under: the OS user. Another item
# shares the service name with account "unknown" and holds only MCP tokens, so a
# lookup without -a can return it and the review then fails with "Not logged in".
_review_keychain_account() {
  printf '%s' "${USER:-$(id -un)}"
}

# _review_pinned_claude_config_dir <original-home>
# The claude config dir named by MRA_CLAUDE_CONFIG_DIR, as claude itself spells
# it (absolute, no trailing slash), or nothing when it is not set. `~` is
# expanded against the operator's real home, which is no longer $HOME by the
# time the review runs.
_review_pinned_claude_config_dir() {
  local original_home="$1" dir="${MRA_CLAUDE_CONFIG_DIR:-}"
  [[ -n "$dir" ]] || return 0
  # The value arrives from the environment, so a literal ~ is never expanded by
  # the shell and has to be matched here.
  # shellcheck disable=SC2088
  case "$dir" in
    "~") dir="$original_home" ;;
    "~/"*) dir="$original_home/${dir#\~/}" ;;
  esac
  while [[ "$dir" == */ && "$dir" != "/" ]]; do dir="${dir%/}"; done
  printf '%s' "$dir"
}

# _review_claude_keychain_service <config-dir> <original-home>
# claude stores a non-default login under "Claude Code-credentials-<h>", where h
# is the first 8 hex characters of sha256(<config dir path>). Checked on this
# machine against ~/.claude-pro and ~/.claude-max.
_review_claude_keychain_service() {
  local dir="$1" original_home="$2" sum
  # The default config dir keeps the plain name; only other dirs are suffixed.
  if [[ "$dir" == "$original_home/.claude" ]]; then
    printf 'Claude Code-credentials'
    return
  fi
  if command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$dir" | shasum -a 256)
  else
    sum=$(printf '%s' "$dir" | sha256sum)
  fi
  printf 'Claude Code-credentials-%s' "${sum:0:8}"
}

# _review_provision_pinned_claude_credential <config-dir> <dest> <original-home>
# Provision the login of ONE named config dir, from its credentials file or its
# Keychain item, and nothing else. A Keychain can hold several logins on
# different accounts; "first one that works" can send company diffs to a
# personal plan, so a pinned dir never falls back to the default file, the
# unsuffixed item, or ANTHROPIC_API_KEY. An item without claudeAiOauth (MCP
# tokens only) is not a login and is refused here instead of failing later with
# "Not logged in" on stdout.
_review_provision_pinned_claude_credential() {
  local dir="$1" dest="$2" original_home="$3" service reader
  _review_copy_auth_file "$dir/.credentials.json" "$dest"
  if [[ -s "$dest" ]] && jq -e '.claudeAiOauth' "$dest" >/dev/null 2>&1; then
    _review_isolate_claude_login "$dest"; return
  fi
  rm -f "$dest"

  service=$(_review_claude_keychain_service "$dir" "$original_home")
  reader=$(_review_keychain_reader)
  if [[ -n "$reader" && -x "$(command -v "$reader" 2>/dev/null || echo "$reader")" ]]; then
    mkdir -p "$(dirname "$dest")"
    "$reader" find-generic-password -s "$service" -a "$(_review_keychain_account)" -w > "$dest" 2>/dev/null || true
    chmod 600 "$dest" 2>/dev/null || true
    if [[ -s "$dest" ]] && jq -e '.claudeAiOauth' "$dest" >/dev/null 2>&1; then
      _review_isolate_claude_login "$dest"; return
    fi
    rm -f "$dest"
  fi

  log_error "no claude login for MRA_CLAUDE_CONFIG_DIR=$dir: neither $dir/.credentials.json nor the Keychain item '$service' holds a claudeAiOauth credential. Log in with CLAUDE_CONFIG_DIR=$dir claude, or unset MRA_CLAUDE_CONFIG_DIR." "review" >&2
  return 1
}

# _review_isolate_claude_login <copied credentials file>
# Make a copied login safe to hand to a run whose HOME is thrown away.
#
# The login is an access token that expires and a refresh token that renews it,
# and renewing replaces both. Measured: a review whose access token ran out
# renewed it inside its own HOME; the new pair was deleted with that HOME and
# the operator's Keychain kept a refresh token that had been used up. The next
# 55 reviews failed ("OAuth token revoked", then "OAuth session expired and
# could not be refreshed") and the operator had to log in again.
#
# So the copy carries no refresh token: the isolated run can use the login but
# cannot renew it, and only the operator's own claude ever does. A copy that has
# already expired cannot work at all and is refused here, with a reason, before
# a call that could only fail. A file with no claudeAiOauth is left as it is.
_review_isolate_claude_login() {
  local file="$1" expires now_ms tmp
  jq -e '.claudeAiOauth | type == "object"' "$file" >/dev/null 2>&1 || return 0
  expires=$(jq -r '.claudeAiOauth.expiresAt | if type == "number" then floor else empty end' "$file" 2>/dev/null) || expires=""
  now_ms=$(( $(date +%s) * 1000 ))
  if [[ "$expires" =~ ^[0-9]+$ && "$expires" -le "$now_ms" ]]; then
    rm -f "$file"
    log_error "the claude login has expired and an isolated review cannot renew it. Open claude once on this machine to renew it, or store a long-lived token (claude setup-token) for reviews." "review" >&2
    return 1
  fi
  tmp="$file.isolated"
  if ! ( umask 077; jq -c 'del(.claudeAiOauth.refreshToken)' "$file" > "$tmp" ) || ! mv "$tmp" "$file"; then
    rm -f "$tmp" "$file"
    log_error "could not prepare the claude login for an isolated review" "review" >&2
    return 1
  fi
  chmod 600 "$file" 2>/dev/null || true
}

# The Keychain item a long-lived token for reviews is stored under.
_review_claude_token_service() { printf 'mra-claude-oauth-token'; }

# _review_claude_long_lived_token: the token `claude setup-token` prints, from
# CLAUDE_CODE_OAUTH_TOKEN or from the Keychain item above; nothing when there is
# none. It does not rotate, so a run that is thrown away can use it without
# costing the operator their login. Returns 1 for a value that cannot be a
# token: falling back to the login then would hide a broken setup.
_review_claude_long_lived_token() {
  local token="${CLAUDE_CODE_OAUTH_TOKEN:-}" reader
  if [[ -z "$token" ]]; then
    reader=$(_review_keychain_reader)
    if [[ -n "$reader" && -x "$(command -v "$reader" 2>/dev/null || echo "$reader")" ]]; then
      token=$("$reader" find-generic-password -s "$(_review_claude_token_service)" -a "$(_review_keychain_account)" -w 2>/dev/null) || token=""
    fi
  fi
  [[ -n "$token" ]] || return 0
  if [[ ! "$token" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    log_error "the long-lived claude token (CLAUDE_CODE_OAUTH_TOKEN or the Keychain item '$(_review_claude_token_service)') is not a token: it holds whitespace or other characters. Store the single line claude setup-token prints." "review" >&2
    return 1
  fi
  printf '%s' "$token"
}

# Where _review_provision_claude_credential leaves a long-lived token for the
# caller to export; the caller deletes it before claude starts.
_review_claude_token_file() { printf '%s/.claude/.mra-oauth-token' "$1"; }

# _review_provision_claude_credential <original-home> <model-home>
# Put the one credential claude needs into the isolated HOME.
#
# ~/.claude/.credentials.json is the file form. On macOS the credential lives in
# the login Keychain instead, and redirecting HOME hides it — macOS resolves the
# login keychain through $HOME/Library/Keychains, so the isolated HOME has none
# and claude reports "Not logged in" on STDOUT. That is why the failure surfaced
# as `claude failed (ec=1) ... with no stderr`, and why it went unnoticed: claude
# is the secondary provider, so it only ran when codex had already failed, and
# then failed in a way that read as "claude is broken too".
#
# The single item is extracted rather than the keychain exposed. Symlinking
# $HOME/Library/Keychains into the model home does make claude work — and hands
# the model every secret the keychain holds, which is the opposite of what this
# isolation is for.
#
# Returns non-zero when no credential can be found anywhere, so the caller fails
# with a reason instead of making a call that cannot succeed.
_review_provision_claude_credential() {
  local original_home="$1" model_home="$2"
  local dest="$model_home/.claude/.credentials.json"

  local pinned
  pinned=$(_review_pinned_claude_config_dir "$original_home")
  if [[ -n "$pinned" ]]; then
    _review_provision_pinned_claude_credential "$pinned" "$dest" "$original_home"
    return
  fi

  # A long-lived token comes first: it is the only credential here that a
  # throwaway run can hold without being able to spend the operator's login.
  local token
  token=$(_review_claude_long_lived_token) || return 1
  if [[ -n "$token" ]]; then
    mkdir -p "$(dirname "$dest")"
    ( umask 077; printf '%s' "$token" > "$(_review_claude_token_file "$model_home")" ) || return 1
    return 0
  fi

  _review_copy_auth_file "$original_home/.claude/.credentials.json" "$dest"
  if [[ -s "$dest" ]]; then
    _review_isolate_claude_login "$dest"; return
  fi

  # An API key in the environment authenticates on its own; nothing to copy.
  [[ -n "${ANTHROPIC_API_KEY:-}" ]] && return 0

  local reader
  reader=$(_review_keychain_reader)
  if [[ -n "$reader" && -x "$(command -v "$reader" 2>/dev/null || echo "$reader")" ]]; then
    mkdir -p "$(dirname "$dest")"
    "$reader" find-generic-password -s "Claude Code-credentials" -a "$(_review_keychain_account)" -w > "$dest" 2>/dev/null || true
    chmod 600 "$dest" 2>/dev/null || true
    if [[ -s "$dest" ]] && jq empty "$dest" >/dev/null 2>&1; then
      _review_isolate_claude_login "$dest"; return
    fi
    rm -f "$dest"
  fi

  log_error "no claude credential available: neither ~/.claude/.credentials.json, nor the macOS Keychain item 'Claude Code-credentials', nor ANTHROPIC_API_KEY. Run claude and /login, or set ANTHROPIC_API_KEY." "review" >&2
  return 1
}

_review_create_sanitized_snapshot() {
  local project_dir="$1" snapshot
  snapshot=$(mktemp -d "${TMPDIR:-/tmp}/mra-review-snapshot.XXXXXX") || return 1
  chmod 700 "$snapshot"
  if ! git -C "$project_dir" archive --format=tar HEAD | tar -xf - -C "$snapshot"; then
    rm -rf "$snapshot"
    return 1
  fi
  # A tracked symlink can escape the snapshot even though the archive itself is
  # commit-bound. Protocol reviews do not need symlinks, so reject that channel
  # entirely instead of attempting target-by-target containment checks.
  find "$snapshot" -type l -delete
  find "$snapshot" -type d \( -name .claude -o -name .codex \) -prune -exec rm -rf {} +
  find "$snapshot" \( -name AGENTS.md -o -name CLAUDE.md -o -name .mcp.json \) -exec rm -rf {} +
  chmod -R a-w "$snapshot"
  printf '%s' "$snapshot"
}

# Building the snapshot is bound by file creation and takes about as long as
# assembling the prompt, so the single-pass review starts it first. The job has
# to be a child of the caller's shell for the take below to wait on it, which is
# why results come back through namerefs instead of $(...).
_review_snapshot_prefetch_start() {
  local -n _rsps_job="$1" _rsps_holder="$2"
  local project_dir="$3"
  _rsps_job=""
  _rsps_holder=$(mktemp -d "${TMPDIR:-/tmp}/mra-review-prefetch.XXXXXX") || { _rsps_holder=""; return 0; }
  # set +e: the provider runs this inside $(...), where bash clears errexit; an
  # async job would keep it and stop at the first failing find.
  ( set +e; _review_create_sanitized_snapshot "$project_dir" ) >"$_rsps_holder/path" 2>"$_rsps_holder/stderr" &
  _rsps_job=$!
}

# Waits for the prefetch and sets the out-var to the finished snapshot, or to ""
# when building it failed; the provider then builds its own as before. The
# provider removes a snapshot it is handed, like one it builds itself.
_review_snapshot_prefetch_take() {
  local -n _rspt_snapshot="$1"
  local job="$2" holder="$3"
  _rspt_snapshot=""
  [[ -n "$job" ]] || return 0
  if wait "$job"; then
    _rspt_snapshot=$(cat "$holder/path")
    cat "$holder/stderr" >&2
  fi
  rm -rf "$holder"
}

_review_toml_string_value() {
  local file="$1" section="$2" key="$3"
  [[ -f "$file" && ! -L "$file" ]] || return 0
  awk -v wanted="$section" -v key="$key" '
    BEGIN { active = (wanted == "") }
    /^[[:space:]]*\[/ {
      line=$0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", line)
      active=(line == wanted); next
    }
    active && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line=$0; sub(/^[^=]*=[[:space:]]*/, "", line); sub(/[[:space:]]*#.*/, "", line)
      gsub(/^\"|\"[[:space:]]*$/, "", line); print line; exit
    }
  ' "$file"
}

# Provider watchdog (issue #18): bound the codex invocation so a child that
# hangs (stdin wait, wedged transport, silent death of a grandchild) can never
# block the review forever. _mra_bounded_runner kills the child's process group
# after the budget and the shell sees rc 142.
#
# The budget (issue #104). Provisional: the scaling rests on one calibration
# pull request (about 2000 changed lines, reviewed in 860 s and 1116 s) and on
# the durations of 509 recorded reviews (p50 109 s, p99 366 s, max 899.9 s), so
# 900 s fits nearly every review and only large diffs need more. Without an
# explicit bound a review gets BASE seconds plus MS_PER_LINE for each changed
# line beyond FREE_LINES, up to MAX (2000 lines: 900 + 1500 x 0.6 = 1800 s).
_MRA_REVIEW_BUDGET_BASE_SECONDS=900
_MRA_REVIEW_BUDGET_FREE_LINES=500
_MRA_REVIEW_BUDGET_MS_PER_LINE=600
_MRA_REVIEW_BUDGET_MAX_SECONDS=2700
# A provider that wrote output this recently before the bound was still
# working: it ran out of time and did not hang (_review_activity_window_secs).
_MRA_REVIEW_ACTIVITY_WINDOW_SECONDS=120
# What an integration review's deadline allows outside its provider calls
# (_review_run_limit_seconds). The stages with a bound of their own add up to
# 180 s: three structural lookups at 30 s each (lib/structural.sh) and the
# history lookup at 90 s (MRA_REVIEW_WHY_MAX_SECONDS). The other 120 s is for
# the stages with none: building the sanitized snapshot, the diffs, the
# knowledge-base context and the result checks, which are local file and git
# work. Nothing enforces the allowance itself: preparation that takes longer
# leaves the provider calls less of the run.
_MRA_REVIEW_RUN_PREP_ALLOWANCE_SECONDS=300
# A provider call is not started with less than this left of the run: it could
# not finish, and would only push the run past its deadline.
_MRA_REVIEW_RUN_MIN_CALL_SECONDS=30

# _review_decimal <text>: prints <text> as a decimal count, or fails when it is
# not one. Every number this file takes from the environment and does arithmetic
# on comes through here: bash reads a leading 0 as octal, so 08 is an error
# inside $(( )) and 010 is 8. Up to nine significant digits, which bash
# arithmetic cannot overflow.
_review_decimal() {
  [[ "${1:-}" =~ ^0*([0-9]{1,9})$ ]] || return 1
  printf '%s' "$((10#${BASH_REMATCH[1]}))"
}

# _review_decimal_setting <name> <default> [<min>] [<fallback label>]: the
# environment setting <name> as a decimal count. Unset or empty is the default.
# Anything that is not a count of at least <min> (default 0) is the default too,
# with a warning that names the setting.
_review_decimal_setting() {
  local name="$1" default="$2" min="${3:-0}" label="${4:-$2}" value
  [[ -n "${!name:-}" ]] || { printf '%s' "$default"; return 0; }
  if value=$(_review_decimal "${!name}") && [[ "$value" -ge "$min" ]]; then
    printf '%s' "$value"
    return 0
  fi
  log_warn "invalid $name='${!name}' — using $label" "review" >&2
  printf '%s' "$default"
}

_review_time_budget_max_secs() {
  _review_decimal_setting MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS "$_MRA_REVIEW_BUDGET_MAX_SECONDS" 1
}

# MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS as a count of seconds, 0 for a disabled
# watchdog; nothing when it is unset or not a count.
_review_explicit_budget_secs() {
  _review_decimal_setting MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS "" 0 "the default budget"
}

# Prints "<seconds> <basis>" for one provider attempt. The basis says where the
# seconds came from: explicit (MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS, 0 disables
# the watchdog), base, scaled, or capped. The changed-line count is the one
# review_project exported; without it the budget is the base.
_review_time_budget() {
  local secs
  secs=$(_review_explicit_budget_secs)
  if [[ -n "$secs" ]]; then
    printf '%s explicit' "$secs"
    return 0
  fi
  local lines="${MRA_REVIEW_CHANGED_LINES:-}" max basis=base
  max=$(_review_time_budget_max_secs)
  secs=$_MRA_REVIEW_BUDGET_BASE_SECONDS
  # A count is at most 9 digits: bash arithmetic would read a leading 0 as octal
  # and overflow on anything longer.
  if [[ "$lines" =~ ^[1-9][0-9]{0,8}$ && "$lines" -gt "$_MRA_REVIEW_BUDGET_FREE_LINES" ]]; then
    local extra=$(( (lines - _MRA_REVIEW_BUDGET_FREE_LINES) * _MRA_REVIEW_BUDGET_MS_PER_LINE / 1000 ))
    if [[ "$extra" -gt 0 ]]; then secs=$((secs + extra)); basis=scaled; fi
  fi
  if [[ "$secs" -gt "$max" ]]; then secs=$max; basis=capped; fi
  printf '%s %s' "$secs" "$basis"
}

_review_codex_watchdog_secs() {
  local budget
  budget=$(_review_time_budget)
  printf '%s' "${budget%% *}"
}

_review_changed_lines_label() {
  if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
    printf '%s changed lines' "$1"
  else
    printf 'changed lines unknown'
  fi
}

# How recent an attempt's last output must be, in seconds, for an attempt
# killed at <bound> seconds to count as still working: the configured window,
# and never more than a quarter of the bound, so that what a provider printed
# as it started is not activity at the end of a short one. At least 1 s, the
# resolution of the timestamps compared.
_review_activity_window_secs() {
  local bound="$1" window
  window=$(_review_decimal_setting MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS "$_MRA_REVIEW_ACTIVITY_WINDOW_SECONDS")
  if [[ "$bound" =~ ^[1-9][0-9]*$ && $((bound / 4)) -lt "$window" ]]; then window=$((bound / 4)); fi
  [[ "$window" -ge 1 ]] || window=1
  printf '%s' "$window"
}

# Whether an attempt killed at its bound was still working: one of its output
# files holds something written within <window> seconds. A file's own creation
# is not output, so an empty file never counts.
#
# Recent output is a heuristic for progress, and it misreads two cases. A
# provider that prints and then hangs inside the window is read as out of time
# and is not retried, when a retry might have worked. A provider that works for
# longer than the window without printing (one long tool run) is read as hung
# and is retried once, when the retry may take as long.
_review_attempt_was_active() {
  local window="$1"
  shift
  perl -e '
    my $window = shift @ARGV;
    for my $file (@ARGV) {
      my @st = stat($file) or next;
      exit 0 if $st[7] > 0 && time - $st[9] <= $window;
    }
    exit 1;
  ' "$window" "$@"
}

# The time one integration review has for all of its provider calls, given the
# budget of one attempt: one budget for each model call a standard review makes
# (the main pass and the refutation, and exec-verify where MRA_REVIEW_EXEC_VERIFY
# enables it), so a review whose calls each fit their budget is never cut
# short, plus the allowance for the work around them. A hang's one retry is
# paid for out of the same time.
_review_run_limit_seconds() {
  local calls=2
  [[ "${MRA_REVIEW_EXEC_VERIFY:-0}" != "1" ]] || calls=3
  printf '%s' $(( $1 * calls + _MRA_REVIEW_RUN_PREP_ALLOWANCE_SECONDS ))
}

# The longest one integration review may take, in seconds, for a caller that
# bounds it (`mra integration describe`): the run limit at the largest
# per-attempt budget, with exec-verify as this environment sets it. Prints
# nothing when the watchdog is disabled, because then there is no bound to
# state.
_review_max_run_seconds() {
  local attempt
  attempt=$(_review_explicit_budget_secs)
  [[ "$attempt" != "0" ]] || return 0
  [[ -n "$attempt" ]] || attempt=$(_review_time_budget_max_secs)
  _review_run_limit_seconds "$attempt"
}

# One deadline for a whole `mra integration review` run (issue #104): the bound
# `mra integration describe` advertises to the caller. Each provider call has a
# budget and a retry loop of its own, so without it a review with a slow main
# pass and a slow refutation runs for the sum of both and past that bound.
#
# Only the integration path asks for it (MRA_REVIEW_RUN_BOUNDED, set by
# lib/review-protocol.sh). Every other review (`mra review`, dev, sync, any
# strategy) advertises no bound and has none: its calls each get their budget.
#
# Sets MRA_REVIEW_RUN_DEADLINE (epoch seconds) and MRA_REVIEW_RUN_LIMIT_SECONDS
# from this review's per-attempt budget, so call it once MRA_REVIEW_CHANGED_LINES
# is known. The caller declares both `local -x`: every provider call of the run
# inherits them. A deadline already set is kept. A disabled watchdog sets none.
_review_run_deadline_begin() {
  [[ ! "${MRA_REVIEW_RUN_DEADLINE:-}" =~ ^[1-9][0-9]*$ ]] || return 0
  local budget
  budget=$(_review_time_budget)
  budget="${budget%% *}"
  MRA_REVIEW_RUN_DEADLINE="" MRA_REVIEW_RUN_LIMIT_SECONDS=""
  [[ "$budget" != "0" ]] || return 0
  MRA_REVIEW_RUN_LIMIT_SECONDS=$(_review_run_limit_seconds "$budget")
  MRA_REVIEW_RUN_DEADLINE=$(( $(date +%s) + MRA_REVIEW_RUN_LIMIT_SECONDS ))
}

# Seconds left of the run's deadline, possibly negative. Fails when the run has
# no deadline.
_review_run_seconds_left() {
  [[ "${MRA_REVIEW_RUN_DEADLINE:-}" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s' $(( MRA_REVIEW_RUN_DEADLINE - $(date +%s) ))
}

_review_run_min_call_secs() {
  _review_decimal_setting MRA_REVIEW_RUN_MIN_CALL_SECONDS "$_MRA_REVIEW_RUN_MIN_CALL_SECONDS" 1
}

# Whether the run would have too little time left to start another provider
# call after waiting <seconds> (default 0). The wait is the retry delay, which
# sleep also takes as a fraction: anything but a whole count is no wait here,
# except a count too long to do arithmetic on, which is longer than any run.
_review_run_out_of_time() {
  local wait="${1:-0}" left
  left=$(_review_run_seconds_left) || return 1
  if ! wait=$(_review_decimal "$wait"); then
    [[ "${1:-0}" =~ ^[0-9]+$ ]] && return 0
    wait=0
  fi
  [[ $((left - wait)) -lt "$(_review_run_min_call_secs)" ]]
}

# The watchdog for the next provider attempt: its budget, or what is left of the
# run when that is less.
_review_attempt_watchdog_secs() {
  local budget="$1" left
  if [[ "$budget" != "0" ]] && left=$(_review_run_seconds_left) && [[ "$left" -lt "$budget" ]]; then
    [[ "$left" -ge 1 ]] || left=1
    budget=$left
  fi
  printf '%s' "$budget"
}

_review_run_limit_label() {
  if [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]; then
    printf "this review's %ss time limit" "$1"
  else
    printf "this review's time limit"
  fi
}

# Why a provider call ran out of time, in words a caller can show. Built from a
# fixed template and mra's own values only, so it can never carry diff text.
#   <reason> budget | stopped | not-started
#   <call> the call's tag, <watchdog> the bound the attempt ran under,
#   <budget> <basis> from _review_time_budget, <lines> changed lines or empty,
#   <limit> the run's limit or empty, <cap> the cap on the scaled budget
_review_out_of_time_message() {
  local reason="$1" call="$2" watchdog="$3" budget="$4" basis="$5" lines="$6" limit="$7" cap="$8"
  local lines_label hint
  lines_label=$(_review_changed_lines_label "$lines")
  hint="raise MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS (the cap on the scaled budget, now ${cap}s) or set MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS to a fixed budget"
  if [[ "$basis" == "explicit" ]]; then
    hint="raise MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS, or unset it for a budget scaled to the diff (up to MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS, now ${cap}s)"
  fi
  case "$reason" in
    not-started)
      printf 'codex ran out of time: the %s call was not started, because %s for all of its model calls had ended (%s, %ss per attempt, budget %s).' \
        "$call" "$(_review_run_limit_label "$limit")" "$lines_label" "$budget" "$basis" ;;
    stopped)
      printf 'codex ran out of time: the %s call was stopped after %ss, when %s for all of its model calls ended (%s, %ss per attempt, budget %s).' \
        "$call" "$watchdog" "$(_review_run_limit_label "$limit")" "$lines_label" "$budget" "$basis" ;;
    *)
      printf 'codex ran out of time: still working when its %ss budget ended (%s, budget %s), so it was not retried.' \
        "$watchdog" "$lines_label" "$basis" ;;
  esac
  printf ' For a longer review, %s.' "$hint"
}

# The record of one integration review: what mra's own stages say happened, one
# JSON object per line, for lib/review-protocol.sh to build its result from.
# stderr cannot serve: it carries the diff and every tool's output, so any line
# of it may be text the pull request wrote.
#
# The record is an unlinked file held open on two descriptors, so it has no
# path, and no model process inherits the descriptors
# (_review_run_records_detach): only mra's own code can write it. The stages run
# in subshells, which is why this is a file and not a variable.
#
# The descriptors are 7 and 8, fixed, because bash 3.2 cannot allocate one
# ({var}<file needs 4.1). Opening them replaces whatever the calling shell had
# on 7 and 8, and closing does not bring it back: a caller that sources this
# library with either one open loses it. bin/mra.sh opens neither.
_review_run_records_open() {
  local file
  file=$(mktemp "${TMPDIR:-/tmp}/mra-review-records.XXXXXX") || return 1
  if ! exec 7<"$file" 8>>"$file"; then rm -f "$file"; return 1; fi
  rm -f "$file"
}

_review_run_records_read() { cat <&7; }

_review_run_records_close() { exec 7<&- 8>&-; }

_review_run_records_detach() {
  [[ "${MRA_REVIEW_RUN_RECORDS:-}" != "1" ]] || exec 7<&- 8>&-
}

# _review_run_record <json>: nothing outside an integration review.
_review_run_record() {
  [[ "${MRA_REVIEW_RUN_RECORDS:-}" == "1" ]] || return 0
  printf '%s\n' "$1" 2>/dev/null >&8 || true
}

# --ignore-user-config drops every knob in ~/.codex/config.toml, not just the
# transport ones restored above. The runtime settings that shape a long review
# — how much context the model gets, and when it starts compacting away the
# findings it has accumulated — have to be forwarded explicitly or the review
# silently runs against the model catalog's defaults instead.
# Emits one `key=value` TOML override per line; unset or malformed values are
# skipped so codex keeps its own default rather than receiving a broken one.
# TOML integers may carry digit separators (`1_000_000`), which the raw text
# extraction preserves verbatim. Normalize them away before validating, or a
# perfectly valid config loses its override — the very failure this file exists
# to prevent. Separator placement follows TOML: between digits only, so the
# forms codex itself refuses to parse (`_1000`, `1000_`, `1__000`) are refused
# here too rather than being silently repaired into something codex never saw.
_review_toml_integer_value() {
  local raw="$1"
  [[ "$raw" =~ ^[0-9]+(_[0-9]+)*$ ]] || return 1
  printf '%s' "${raw//_/}"
}

_review_codex_runtime_overrides() {
  local config="$1" v
  v=$(_review_toml_string_value "$config" "" model_context_window)
  if v=$(_review_toml_integer_value "$v"); then printf 'model_context_window=%s\n' "$v"; fi
  v=$(_review_toml_string_value "$config" "" model_auto_compact_token_limit)
  if v=$(_review_toml_integer_value "$v"); then printf 'model_auto_compact_token_limit=%s\n' "$v"; fi
  v=$(_review_toml_string_value "$config" "" service_tier)
  if [[ "$v" =~ ^[A-Za-z0-9._-]+$ ]]; then printf 'service_tier="%s"\n' "$v"; fi
  v=$(_review_toml_string_value "$config" "" disable_response_storage)
  if [[ "$v" == "true" || "$v" == "false" ]]; then printf 'disable_response_storage=%s\n' "$v"; fi
  return 0
}

_review_provider_codex_prompt() {
  local prompt="$1" system_prompt_file="${2:-}"
  if [[ -n "$system_prompt_file" && -f "$system_prompt_file" && ! -L "$system_prompt_file" ]]; then
    printf '%s\n\n%s\n%s\n\n%s' \
      '## Trusted MRA Reviewer Policy' \
      "$(cat "$system_prompt_file")" \
      '## Review Request' \
      "$prompt"
  else
    printf '%s' "$prompt"
  fi
}

# _review_call_claude_sanitized <stream> <tag> <prompt> <model> <project_dir> <max_turns> <system_prompt_file> <prepared_snapshot>
# The claude call of an integration review. Its artifact says the model read a
# sanitized snapshot with no repository instructions, so claude gets what codex
# gets: an empty working directory, the snapshot as the only other tree it can
# read (HEAD only, symlinks, CLAUDE.md, AGENTS.md, .claude and .mcp.json
# removed), and nothing from the repository's own settings. A pull request can
# write any of those files, and one that steers the model would otherwise turn
# a clean verdict into an approval.
#
# --bare is not used: it skips the keychain read this login depends on.
_review_call_claude_sanitized() {
  local stream="$1" tag="$2" prompt="$3" model="$4" project_dir="$5" max_turns="${6:-6}" system_prompt_file="${7:-}" prepared_snapshot="${8:-}"
  local trusted_cwd snapshot claude_prompt_file="" claude_rc=0
  trusted_cwd=$(mktemp -d "${TMPDIR:-/tmp}/mra-review-trusted.XXXXXX") || {
    [[ -z "$prepared_snapshot" ]] || { chmod -R u+w "$prepared_snapshot" 2>/dev/null || true; rm -rf "$prepared_snapshot"; }
    return 1
  }
  chmod 700 "$trusted_cwd"
  snapshot="$prepared_snapshot"
  [[ -n "$snapshot" ]] || snapshot=$(_review_create_sanitized_snapshot "$project_dir") || { rm -rf "$trusted_cwd"; return 1; }
  claude_prompt_file=$(mktemp "${TMPDIR:-/tmp}/mra-claude-prompt.XXXXXX") || {
    chmod -R u+w "$snapshot" 2>/dev/null || true; rm -rf "$snapshot" "$trusted_cwd"; return 1
  }
  chmod 600 "$claude_prompt_file"
  printf '%s' "$prompt" > "$claude_prompt_file"
  [[ -n "$model" ]] || model=$(review_provider_effective_model claude "" false)
  local args=(-p --add-dir "$snapshot" --setting-sources user --strict-mcp-config
    --disable-slash-commands --no-session-persistence --tools "Read,Grep,Glob")
  [[ -n "$system_prompt_file" && -f "$system_prompt_file" ]] && args+=(--append-system-prompt-file "$system_prompt_file")
  [[ -n "$model" ]] && args+=(--model "$model")
  args+=(--max-turns "$max_turns" --disallowedTools "$MRA_CLAUDE_DISALLOWED_TOOLS")
  if [[ "$stream" == "true" ]]; then
    ( cd "$trusted_cwd" && _review_without_github_credentials claude_invoke --stream "$tag" "${args[@]}" <"$claude_prompt_file" ) || claude_rc=$?
  else
    local claude_out claude_reason
    claude_out=$( cd "$trusted_cwd" && _review_without_github_credentials claude_invoke "$tag" "${args[@]}" <"$claude_prompt_file" ) || claude_rc=$?
    if [[ "$claude_rc" -ne 0 ]]; then
      # Recorded here, in mra's own process: the model's process has no access to the record.
      claude_reason=$(_claude_failure_reason "$claude_out")
      [[ -z "$claude_reason" ]] || _review_run_record "$(jq -cn --arg call "$tag" --arg reason "claude_$claude_reason" \
        '{kind:"provider", call:$call, outcome:"failed", reason:$reason}')"
    fi
    printf '%s' "$claude_out"
  fi
  # The prompt holds the diff under review and the snapshot holds the code; both leave with the call.
  rm -f "$claude_prompt_file"
  chmod -R u+w "$snapshot" 2>/dev/null || true
  rm -rf "$snapshot" "$trusted_cwd"
  return "$claude_rc"
}

_review_call_one_provider() {
  local stream="$1" tag="$2" provider="$3" prompt="$4" model="$5" project_dir="$6"
  local add_dirs="$7" max_turns="${8:-6}" system_prompt_file="${9:-}" prepared_snapshot="${10:-}"
  [[ -n "$model" ]] || model=$(review_provider_effective_model "$provider" "" false)
  case "$provider" in
    claude)
      if [[ "${MRA_REVIEW_SANDBOXED_CONTEXT:-}" == "1" ]]; then
        _review_call_claude_sanitized "$stream" "$tag" "$prompt" "$model" "$project_dir" "$max_turns" "$system_prompt_file" "$prepared_snapshot"
        return
      fi
      local _ad=()
      expand_add_dir_string _ad "$add_dirs" || return 1
      # `-p` with no prompt argument makes claude read it from stdin. Same
      # reason as the codex path below: the prompt carries the whole diff and
      # argv is capped at ARG_MAX (1 MB on macOS, environment included), so a
      # large enough PR made execve fail with E2BIG instead of producing a
      # review.
      local claude_prompt_file
      claude_prompt_file=$(mktemp "${TMPDIR:-/tmp}/mra-claude-prompt.XXXXXX") || return 1
      chmod 600 "$claude_prompt_file"
      printf '%s' "$prompt" > "$claude_prompt_file"
      local args=(-p)
      args+=("${_ad[@]}")
      [[ -n "$system_prompt_file" && -f "$system_prompt_file" ]] && args+=(--append-system-prompt-file "$system_prompt_file")
      [[ -n "$model" ]] && args+=(--model "$model")
      args+=(--max-turns "$max_turns")
      args+=(--disallowedTools "$MRA_CLAUDE_DISALLOWED_TOOLS")
      local claude_rc=0
      if [[ "$stream" == "true" ]]; then
        _review_without_github_credentials claude_invoke --stream "$tag" "${args[@]}" <"$claude_prompt_file" || claude_rc=$?
      else
        _review_without_github_credentials claude_invoke "$tag" "${args[@]}" <"$claude_prompt_file" || claude_rc=$?
      fi
      # The prompt file holds the diff under review; it leaves with the call.
      rm -f "$claude_prompt_file"
      return "$claude_rc"
      ;;
    codex)
      local trusted_cwd snapshot rc=0 codex_config provider_name base_url wire_api requires_openai_auth codex_last codex_stdout
      prompt=$(_review_provider_codex_prompt "$prompt" "$system_prompt_file")
      trusted_cwd=$(mktemp -d "${TMPDIR:-/tmp}/mra-review-trusted.XXXXXX") || {
        [[ -z "$prepared_snapshot" ]] || { chmod -R u+w "$prepared_snapshot" 2>/dev/null || true; rm -rf "$prepared_snapshot"; }
        return 1
      }
      snapshot="$prepared_snapshot"
      [[ -n "$snapshot" ]] || snapshot=$(_review_create_sanitized_snapshot "$project_dir") || { rm -rf "$trusted_cwd"; return 1; }
      codex_last=$(mktemp "${TMPDIR:-/tmp}/mra-codex-last.XXXXXX") || { chmod -R u+w "$snapshot" 2>/dev/null || true; rm -rf "$snapshot" "$trusted_cwd"; return 1; }
      codex_stdout=$(mktemp "${TMPDIR:-/tmp}/mra-codex-stdout.XXXXXX") || { rm -f "$codex_last"; chmod -R u+w "$snapshot" 2>/dev/null || true; rm -rf "$snapshot" "$trusted_cwd"; return 1; }
      chmod 600 "$codex_last" "$codex_stdout"
      chmod 700 "$trusted_cwd"
      # Still needed after the transport overrides moved into a helper:
      # _review_codex_runtime_overrides below reads the same file for the knobs
      # --ignore-user-config would otherwise drop (#19).
      codex_config="${CODEX_HOME:-${HOME:-}/.codex}/config.toml"
      local -a _provider_overrides=()
      _review_codex_provider_overrides _provider_overrides
      # codex sandboxes each tool command by applying a deny-default seatbelt
      # profile, which macOS refuses inside an existing sandbox. Where mra
      # supplies that outer sandbox, codex must not try to nest its own — the
      # flag's own documentation is "intended solely for running in environments
      # that are externally sandboxed", which is exactly this. Without it every
      # command the model runs dies with `sandbox_apply: Operation not
      # permitted`, silently, and the review degrades to whatever is in the
      # prompt. Where sandbox-exec is unavailable there is no outer sandbox, so
      # codex keeps its own.
      local -a codex_sandbox_args=(--sandbox read-only)
      if command -v sandbox-exec >/dev/null 2>&1; then
        codex_sandbox_args=(--dangerously-bypass-approvals-and-sandbox)
      fi
      local args=(exec "${codex_sandbox_args[@]}" --cd "$trusted_cwd" --skip-git-repo-check --ephemeral --ignore-user-config --ignore-rules
        --output-last-message "$codex_last"
        -c shell_environment_policy.inherit=none
        -c 'shell_environment_policy.set.PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"'
        --add-dir "$snapshot")
      args+=("${_provider_overrides[@]}")
      local runtime_override
      while IFS= read -r runtime_override; do
        if [[ -n "$runtime_override" ]]; then args+=(-c "$runtime_override"); fi
      done < <(_review_codex_runtime_overrides "$codex_config")
      [[ -n "$model" ]] && args+=(--model "$model")
      local reasoning_effort
      reasoning_effort=$(review_provider_codex_reasoning_effort)
      [[ -n "$reasoning_effort" ]] && args+=(-c "model_reasoning_effort=\"$reasoning_effort\"")
      # With --json codex reports its own failures as events, apart from
      # anything the model or a tool wrote (lib/codex-events.sh). The transcript
      # it printed on stderr is rendered from the same events, under a header of
      # what mra asked for, which no event carries.
      local codex_mode=plain codex_provider_name codex_sandbox_label=read-only
      if _codex_json_supported; then
        codex_mode=json
        args+=(--json)
      fi
      codex_provider_name="${_provider_overrides[1]:-}"
      codex_provider_name="${codex_provider_name#model_provider=\"}"
      codex_provider_name="${codex_provider_name%\"}"
      [[ -n "$codex_provider_name" ]] || codex_provider_name="codex built-in"
      [[ "${codex_sandbox_args[0]}" == "--sandbox" ]] || codex_sandbox_label="mra sandbox-exec"
      # The prompt embeds the whole diff, and argv has a hard ceiling: ARG_MAX is
      # 1 MB on macOS and counts the environment too. acme/nest-monorepo-2.0#892
      # (578 files, pnpm-lock.yaml regenerated) produced a 1,009,880-byte diff —
      # 96% of the budget before a single flag or env var — and execve refused
      # the call with E2BIG. The review then surfaced as "invalid or mismatched
      # mra protocol artifact", naming nothing that would lead anyone here.
      #
      # `codex exec -` reads the prompt from stdin, which has no such ceiling.
      # The redirection happens in this shell, so fd 0 is already open on the
      # file before sandbox-exec runs and the sandbox has nothing to allow; the
      # perl watchdog fork/execs and never reads stdin itself. The `</dev/null`
      # this replaces existed so codex could not block waiting on an inherited
      # tty for "additional input" (#18) — a regular file gives EOF at the end,
      # so that hazard does not return.
      local codex_prompt_file
      codex_prompt_file=$(mktemp "${TMPDIR:-/tmp}/mra-codex-prompt.XXXXXX") || {
        rm -f "$codex_last" "$codex_stdout"; chmod -R u+w "$snapshot" 2>/dev/null || true
        rm -rf "$snapshot" "$trusted_cwd"; return 1
      }
      chmod 600 "$codex_prompt_file"
      printf '%s' "$prompt" > "$codex_prompt_file"
      args+=("-")
      local budget_secs watchdog_secs watchdog_basis
      read -r budget_secs watchdog_basis <<<"$(_review_time_budget)"
      if [[ "$watchdog_basis" == "scaled" || "$watchdog_basis" == "capped" ]]; then
        log_info "codex time budget ${budget_secs}s for $(_review_changed_lines_label "${MRA_REVIEW_CHANGED_LINES:-}"), $watchdog_basis from ${_MRA_REVIEW_BUDGET_BASE_SECONDS}s (cap $(_review_time_budget_max_secs)s)" "$tag" >&2
      fi
      local -a codex_cmd=()
      if [[ "$budget_secs" != "0" ]] && ! command -v perl >/dev/null 2>&1; then
        log_warn "perl not found — codex watchdog disabled, invocation is unbounded" "review" >&2
      fi
      # stdin carries the prompt (see the `-` argument above). #18's freeze was
      # codex blocking on an inherited tty whose EOF never came; a regular file
      # ends, so the read always terminates. Each retry re-opens the file, so a
      # second attempt gets the prompt from the start rather than an empty fd.
      # The outer profile is now the only write boundary, so it has to know
      # which roots codex legitimately writes to. Newline-separated: these are
      # mktemp paths, which never contain newlines.
      # Retry transient failures, as the claude path does. codex is the DEFAULT
      # provider and it talks to a single relay endpoint: one 503 there used to
      # lose the entire review, and escalate any `mra dev` loop depending on it.
      # Observed live — "unexpected status 503 Service Unavailable", five
      # codex-internal reconnects, then REVIEW_INCOMPLETE with no retry.
      #
      # What failed is codex's own report (_codex_failure_report): only a
      # provider that may answer next time is retried (_codex_reason_retried),
      # never an account, size or unrecognised failure.
      #
      # The watchdog's 142 is two different failures (issue #104). A provider
      # that was still writing output is out of time: the same bound would end
      # the same way, and three such attempts cost 45 minutes for no verdict, so
      # it is not retried. A provider that had gone silent hung, and a hang is
      # retried once. With --json only work counts as output: a provider that
      # can only report "Reconnecting..." is waiting, and that is a hang.
      #
      # In an integration review every attempt is also held to the run's
      # deadline: it gets what is left of the run when that is less than its
      # budget, and is not started when too little is left. Either way the
      # review is out of time. A retry's wait counts too: a failure whose
      # backoff would leave too little of the run is not retried, and is
      # reported as the failure it was.
      local codex_err codex_attempt=0 codex_hang_retried=false codex_out_of_time=false codex_run_ended=""
      local codex_report='{"reason":"unknown","said":null}' activity_window codex_refused
      local codex_max_retries="${MRA_CODEX_MAX_RETRIES:-${MRA_CLAUDE_MAX_RETRIES:-2}}"
      local codex_delay="${MRA_CLAUDE_RETRY_DELAY:-3}"
      codex_err=$(mktemp) || return 1
      while :; do
        if [[ "$budget_secs" != "0" ]] && _review_run_out_of_time; then
          codex_run_ended="not-started"; rc=142
          break
        fi
        if ! command -v "${MRA_CODEX_BIN:-codex}" >/dev/null 2>&1; then
          codex_report='{"reason":"not_found","said":null}'; rc=127
          break
        fi
        watchdog_secs=$(_review_attempt_watchdog_secs "$budget_secs")
        if [[ "$codex_mode" == "json" ]]; then
          _codex_throttle_runner codex_cmd "$watchdog_secs" "$codex_stdout" "$(_codex_throttle_min_secs)" "${MRA_CODEX_BIN:-codex}"
        else
          _mra_bounded_runner codex_cmd "$watchdog_secs" "${MRA_CODEX_BIN:-codex}"
        fi
        rc=0
        MRA_REVIEW_SANDBOX_WRITABLE_ROOTS="$trusted_cwd"$'\n'"$snapshot"$'\n'"$(dirname "$codex_last")" \
        MRA_REVIEW_AUTH_PROVIDER=codex _review_without_github_credentials "${codex_cmd[@]}" "${args[@]}" \
          >"$codex_stdout" 2>"$codex_err" <"$codex_prompt_file" || rc=$?
        if [[ "$rc" -eq 142 ]]; then
          activity_window=$(_review_activity_window_secs "$watchdog_secs")
          if [[ "$codex_mode" == "json" ]]; then
            if _codex_events_active "$activity_window" "$codex_stdout"; then codex_out_of_time=true; fi
          elif _review_attempt_was_active "$activity_window" "$codex_stdout" "$codex_err"; then
            codex_out_of_time=true
          fi
        fi
        if [[ "$codex_mode" == "json" ]]; then
          _codex_events_render "$codex_stdout" "$model" "$codex_provider_name" "$codex_sandbox_label" "$reasoning_effort" >&2 || true
        fi
        cat "$codex_err" >&2
        [[ "$rc" -eq 0 ]] && break
        # A setting forwarded from config.toml that this codex refuses on its
        # command line (_codex_refused_setting): the review does not depend on
        # it, so codex is run again without it. Not counted as a retry: codex
        # never reached the provider.
        if codex_refused=$(_codex_refused_setting "$codex_stdout" "$codex_err") && _codex_drop_setting args "$codex_refused"; then
          log_warn "codex refused the setting \`$codex_refused\` forwarded from config.toml; running without it" "$tag" >&2
          : > "$codex_stdout"; : > "$codex_last"; : > "$codex_err"
          continue
        fi
        codex_report=$(_codex_failure_report "$codex_mode" "$rc" "$codex_stdout" "$codex_err") \
          || codex_report='{"reason":"unknown","said":null}'
        # Stopped by the throttle watch (_codex_throttle_runner). The same
        # provider would answer the same way a few seconds later, so this is
        # not retried here: the caller may have another provider.
        if [[ "$rc" -eq "$_MRA_CODEX_THROTTLED_RC" && "$codex_mode" == "json" && "$(jq -r '.reason' <<<"$codex_report")" == "rate_limited" ]]; then
          codex_report=$(jq -c '.reason = "throttled"' <<<"$codex_report")
          break
        fi
        if [[ "$rc" -eq 142 && "$watchdog_secs" != "$budget_secs" ]]; then
          codex_run_ended="stopped"
          break
        fi
        if [[ "$rc" -eq 142 ]]; then
          [[ "$codex_out_of_time" == "false" && "$codex_hang_retried" == "false" ]] || break
          codex_hang_retried=true
        else
          _codex_reason_retried "$(jq -r '.reason' <<<"$codex_report")" || break
        fi
        [[ "$codex_attempt" -lt "$codex_max_retries" ]] || break
        if [[ "$budget_secs" != "0" ]] && _review_run_out_of_time "$codex_delay"; then
          log_warn "codex transient failure (ec=$rc) — not retried: after the ${codex_delay}s wait, less than the $(_review_run_min_call_secs)s a call needs would be left of $(_review_run_limit_label "${MRA_REVIEW_RUN_LIMIT_SECONDS:-}")" "$tag" >&2
          break
        fi
        codex_attempt=$((codex_attempt + 1))
        log_warn "codex transient failure (ec=$rc) — retry $codex_attempt/$codex_max_retries in ${codex_delay}s" "$tag" >&2
        sleep "$codex_delay"
        codex_delay=$((codex_delay * 2))
        # A partial run may have left both files half-written; a retry must not
        # inherit them.
        : > "$codex_stdout"; : > "$codex_last"; : > "$codex_err"
      done
      rm -f "$codex_err"
      if [[ -n "$codex_run_ended" || "$codex_out_of_time" == "true" ]]; then
        local out_of_time_reason="${codex_run_ended:-budget}" budget_cap changed_lines="${MRA_REVIEW_CHANGED_LINES:-}"
        budget_cap=$(_review_time_budget_max_secs)
        [[ "$changed_lines" =~ ^[0-9]+$ ]] || changed_lines=""
        log_error "$(_review_out_of_time_message "$out_of_time_reason" "$tag" "${watchdog_secs:-0}" "$budget_secs" "$watchdog_basis" \
          "$changed_lines" "${MRA_REVIEW_RUN_LIMIT_SECONDS:-}" "$budget_cap")" "review" >&2
        _review_run_record "$(jq -cn --arg call "$tag" --arg reason "$out_of_time_reason" \
          --arg watchdog "${watchdog_secs:-0}" --arg budget "$budget_secs" --arg basis "$watchdog_basis" \
          --arg lines "$changed_lines" --arg limit "${MRA_REVIEW_RUN_LIMIT_SECONDS:-}" --arg cap "$budget_cap" \
          '{kind:"provider", call:$call, outcome:"out_of_time", reason:$reason, watchdogSeconds:$watchdog,
            budgetSeconds:$budget, basis:$basis, changedLines:$lines, runLimitSeconds:$limit, budgetCapSeconds:$cap}')"
      elif [[ "$rc" -ne 0 ]]; then
        if [[ "$rc" -eq 142 ]]; then
          log_error "codex timed out after ${watchdog_secs}s with no recent output and was killed (tune MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS; 0 disables the watchdog)" "review" >&2
        fi
        # The log may quote codex's own report (a top-level event, never the
        # diff or a tool's output); the record holds only the reason, for
        # lib/review-protocol.sh to word from a fixed sentence.
        local codex_reason codex_said codex_failure
        codex_reason=$(jq -r '.reason' <<<"$codex_report")
        codex_said=$(jq -r '.said // empty' <<<"$codex_report")
        codex_failure=$(_codex_failure_json "$codex_reason")
        log_error "codex failed ($(jq -r '.code' <<<"$codex_failure")): $(jq -r '.message' <<<"$codex_failure")${codex_said:+ [codex: $codex_said]}" "review" >&2
        _review_run_record "$(jq -cn --arg call "$tag" --arg reason "$codex_reason" \
          '{kind:"provider", call:$call, outcome:"failed", reason:$reason}')"
      fi
      if [[ "$stream" == "true" ]]; then
        if [[ "$codex_mode" == "json" ]]; then
          _codex_events_last_message "$codex_stdout" >&2
        elif [[ -s "$codex_stdout" ]]; then
          cat "$codex_stdout" >&2
        fi
      fi
      if [[ "$rc" -eq 0 ]]; then
        if [[ -s "$codex_last" ]]; then
          cat "$codex_last"
        elif [[ "$codex_mode" == "json" ]]; then
          # Test doubles may not write --output-last-message; the events
          # carry the same message.
          _codex_events_last_message "$codex_stdout"
        elif [[ -s "$codex_stdout" ]]; then
          cat "$codex_stdout"
        fi
      fi
      # The prompt file holds the diff under review; it leaves with the rest.
      rm -f "$codex_last" "$codex_stdout" "$codex_prompt_file"
      chmod -R u+w "$snapshot" 2>/dev/null || true
      rm -rf "$snapshot" "$trusted_cwd"
      return "$rc"
      ;;
    *)
      log_error "unsupported review provider at invocation time: $provider" "$tag" >&2
      return 2
      ;;
  esac
}

review_call_model() {
  local stream=false
  if [[ "${1:-}" == "--stream" ]]; then stream=true; shift; fi
  local tag="$1" provider="$2" prompt="$3" model="$4" project_dir="$5"
  local add_dirs="$6" max_turns="${7:-6}" system_prompt_file="${8:-}" prepared_snapshot="${9:-}"

  case "$provider" in
    claude|codex)
      _review_call_one_provider "$stream" "$tag" "$provider" "$prompt" "$model" "$project_dir" "$add_dirs" "$max_turns" "$system_prompt_file" "$prepared_snapshot"
      ;;
    fallback)
      if [[ "$stream" == "true" ]]; then
        log_info "fallback captures provider output before rendering so a secondary can run safely" "$tag" >&2
        stream=false
      fi
      local primary secondary out rc
      primary=$(review_provider_primary)
      secondary=$(review_provider_secondary)
      if ! _review_provider_validate_backend "$primary" || ! _review_provider_validate_backend "$secondary"; then
        log_error "fallback provider requires primary/secondary to be claude or codex (got '$primary'/'$secondary')" "$tag" >&2
        return 2
      fi
      if out=$(_review_call_one_provider false "$tag" "$primary" "$prompt" "$model" "$project_dir" "$add_dirs" "$max_turns" "$system_prompt_file"); then
        rc=0
      else
        rc=$?
      fi
      if [[ "$rc" -eq 0 && -n "$out" ]] && _review_provider_output_complete "$out"; then
        printf '%s' "$out"
        return 0
      fi
      log_warn "review primary provider '$primary' failed or returned an incomplete review; trying '$secondary'" "$tag" >&2
      if out=$(_review_call_one_provider false "$tag" "$secondary" "$prompt" "$model" "$project_dir" "$add_dirs" "$max_turns" "$system_prompt_file"); then
        rc=0
      else
        rc=$?
      fi
      if [[ "$rc" -eq 0 && -n "$out" ]] && _review_provider_output_complete "$out"; then
        printf '%s' "$out"
        return 0
      fi
      log_error "review fallback provider '$secondary' also failed or returned an incomplete review" "$tag" >&2
      return 1
      ;;
    dual)
      local primary secondary primary_out secondary_out primary_rc=0 secondary_rc=0 merged status
      primary=$(review_provider_primary)
      secondary=$(review_provider_secondary)
      if ! _review_provider_validate_backend "$primary" || ! _review_provider_validate_backend "$secondary"; then
        log_error "dual provider requires primary/secondary to be claude or codex (got '$primary'/'$secondary')" "$tag" >&2
        return 2
      fi
      primary_out=$(_review_call_one_provider false "$tag" "$primary" "$prompt" "$model" "$project_dir" "$add_dirs" "$max_turns" "$system_prompt_file") || primary_rc=$?
      secondary_out=$(_review_call_one_provider false "$tag" "$secondary" "$prompt" "$model" "$project_dir" "$add_dirs" "$max_turns" "$system_prompt_file") || secondary_rc=$?
      if [[ "$primary_rc" -ne 0 ]]; then
        log_warn "dual primary provider '$primary' failed with rc=$primary_rc; merging whatever output is available" "$tag" >&2
      fi
      if [[ "$secondary_rc" -ne 0 ]]; then
        log_warn "dual secondary provider '$secondary' failed with rc=$secondary_rc; merging whatever output is available" "$tag" >&2
      fi
      if [[ -z "$primary_out" && -z "$secondary_out" ]]; then
        return 1
      fi
      merged=$(_review_provider_merge_dual_json "$primary" "$primary_out" "$secondary" "$secondary_out")
      printf '%s\n' "$merged"
      status=$(printf '%s' "$merged" | jq -r '.status // ""' 2>/dev/null || true)
      case "$status" in
        APPROVED|CHANGES_REQUESTED)
          printf '===%s: %s===\n' "$MRA_REVIEW_SENTINEL_TOKEN" "$status"
          ;;
      esac
      ;;
    *)
      log_error "unknown review provider: $provider" "$tag" >&2
      return 2
      ;;
  esac
}

# A provider's raw output is complete when it yields a validated review whose
# status matches its sentinel: exactly what _review_singlepass_body checks,
# by the sentinel rule in lib/review-verdict.sh.
_review_provider_output_complete() {
  ! review_is_incomplete "$(_review_singlepass_body "$1")"
}

_review_provider_merge_dual_json() {
  local primary="$1" primary_raw="$2" secondary="$3" secondary_raw="$4"
  local primary_json secondary_json policy
  primary_json=$(_review_singlepass_body "$primary_raw")
  secondary_json=$(_review_singlepass_body "$secondary_raw")
  policy=$(review_provider_dual_merge_policy)
  jq -cn \
    --arg primary "$primary" \
    --arg secondary "$secondary" \
    --arg policy "$policy" \
    --argjson a "$primary_json" \
    --argjson b "$secondary_json" "${MRA_REVIEW_OUTCOME_JQ}"'
      def incomplete($x): ($x | review_is_incomplete);
      def comments($x):
        (($x.comments // []) | map(select(type == "object")));
      def comment_key($x):
        [($x.path // ""), ($x.line // null), ($x.severity // "")];
      def has_blocker($cs):
        any($cs[]?; (.severity == "CRITICAL" or .severity == "HIGH"));
      def union_comments:
        ((comments($a) + comments($b)) | unique_by([.path, .line, .severity, .body]));
      def primary_comments:
        comments($a);
      def intersection_comments:
        (comments($a) as $ac | comments($b) as $bc
          | [$ac[] as $x | $bc[] | select(comment_key(.) == comment_key($x)) | $x]
          | unique_by([.path, .line, .severity, .body]));
      def selected_comments:
        if $policy == "primary" then primary_comments
        elif $policy == "intersection" then intersection_comments
        else union_comments
        end;
      def blocker_comments:
        (union_comments | map(select(.severity == "CRITICAL" or .severity == "HIGH")));
      def source_status($x; $cs):
        if incomplete($x) then "COMMENT"
        elif (($x.status // "") == "CHANGES_REQUESTED") then "CHANGES_REQUESTED"
        elif (($x.status // "") == "APPROVED") then
          if has_blocker($cs) then "CHANGES_REQUESTED" else "APPROVED" end
        else "COMMENT"
        end;
      def gate_status($blockers):
        if incomplete($a) or incomplete($b) then "COMMENT"
        elif ($blockers | length) > 0 then "CHANGES_REQUESTED"
        elif (($a.status // "") == "CHANGES_REQUESTED") or (($b.status // "") == "CHANGES_REQUESTED") then "CHANGES_REQUESTED"
        elif (($a.status // "") == "APPROVED") and (($b.status // "") == "APPROVED") then "APPROVED"
        else "COMMENT"
        end;
      selected_comments as $comments |
      blocker_comments as $blockers |
      {
        status: gate_status($blockers),
        summary: (
          "Dual-provider review (" + $primary + " + " + $secondary + ", merge policy: " + $policy + ").\n\n" +
          (if ($blockers | length) > 0 then "Approval gate includes " + (($blockers | length) | tostring) + " HIGH/CRITICAL blocker(s) across all providers.\n\n" else "" end) +
          $primary + ": " + ($a.summary // "no summary") + "\n\n" +
          $secondary + ": " + ($b.summary // "no summary")
        ),
        comments: $comments,
        blockerLedger: $blockers
      }'
}
