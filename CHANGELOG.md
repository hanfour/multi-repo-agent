# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- **A record of which ways of reviewing an approve may rest on.** `review-eval.sh qualify --sample FILE --runs DIR DIR [--confirm-runs DIR DIR] --max-wrong-pass-rate N` measures two passes and writes the result to `~/.mra/review-qualifications.json` (`MRA_REVIEW_QUALIFICATIONS`). A method qualifies when, in both passes and on both splits, the share of reviews with an accepted finding that were passed stays within the limit. With confirming runs the method is "this reviewer, confirmed by that one".
- `mra integration describe --json` reports `reviewer`: a fingerprint of the files that decide what a review says (the review code, personas and review rules) and each provider's model and reasoning effort. When a qualification file exists it also reports `approvalMethods`, the qualified records that still describe the running reviewer. A record stops counting when the model, the effort or any fingerprinted file changes. Without the file the field is absent.
- `review-eval.sh run` stamps a new batch with the reviewer it measures (`method.json`) and refuses to continue a batch with another one.

- `review-eval.sh approve-metrics --sample FILE --run DIR [--confirm DIR]` reports how often a review's verdict would have let through a pull request that had something to block: the share of reviews carrying an accepted finding that were given a `pass`, per split, with the reviews blocked for nothing and the ones without a verdict beside it. With `--confirm`, the verdict is the pair's (a `pass` only when both runs passed), which measures "approve only when a second reviewer also found nothing" from runs that already exist.
- **codex logged in with a ChatGPT account can run a review.** `codex login`
  stores tokens and no API key, and mra refused that login ("requires ...
  OPENAI_API_KEY"). It is now accepted. Four things change for it, each
  measured against codex 0.179.0:
  - mra sends no transport override when `config.toml` names no provider. The
    defaults it used to send point at `api.openai.com/v1`, which answers a
    ChatGPT login 401. A provider the operator configured is still forwarded.
  - The copy given to the isolated run has an empty refresh token. codex
    accepts an empty one and refuses a missing one; with it the run cannot
    renew the login, so the operator's own file never ends up holding a
    refresh token that was used up elsewhere.
  - A login whose access token has expired is refused before codex runs, with
    a message that says so.
  - The login is read from `CODEX_HOME` when it is set, as the config already
    was, and the sandbox denies the model that directory.
  An API key login behaves as before.

### Fixed
- **A codex run that is rate-limited on every request is stopped after about 2
  minutes, not at its time limit.** Against a relay that let about one request a
  minute through, every model request was answered 429 and got through some 60
  seconds later: 9 requests took 535 seconds, and a review that needed about
  sixty ran for its whole 20-minute budget and produced nothing. Because the
  run did a little work between waits, only the time limit ever stopped it.
  mra now times each wait (from codex's rate-limit notice to its next event)
  and stops the run once it has seen 3 of them, they add up to 100 seconds, and
  they are at least half of the time the run has had. The result is
  `provider_unavailable`, retryable, and mra does not retry it itself, so a
  caller with a second provider can use it. A run that meets a few rate limits
  and otherwise works is not stopped. `MRA_CODEX_THROTTLE_MIN_SECONDS` sets the
  100 seconds; 0 turns the check off. Measured on the same pull request: 1,197
  seconds before, 125 after.
- **A setting codex has retired no longer stops every review.** mra forwards a
  few optional settings from `~/.codex/config.toml` as `-c` overrides
  (`model_context_window`, `model_auto_compact_token_limit`, `service_tier`,
  `disable_response_storage`). codex 0.179.0 only warns about a setting it no
  longer knows when it reads it from the file, and exits before its first event
  when the same setting arrives as `-c`: with `disable_response_storage` still
  in the file, every review ended as "codex did not start". mra now runs codex
  again without the setting codex named, and logs which one it left out. Only
  those four settings can be left out, and only when codex produced no output.
- **A missing codex is reported as missing.** When `codex` was not on the PATH
  of the process that ran the review, the result said "codex reported an error
  mra does not recognise" (`analysis_incomplete`, retryable) and the log said
  codex had no `--json` option. It now says the codex CLI was not found:
  `provider_unavailable`, not retryable, so a caller with a second provider
  moves to it without running the same review twice.

### Security
- **`mcp-server` dependencies: 11 known advisories to 1, none at run time.**
  `npm audit` reported 11 (2 critical, 5 high) and now reports 1, a low one in
  `esbuild`, a development tool; `npm audit --omit=dev` reports 0.
  `@modelcontextprotocol/sdk` goes from 1.28.0 to 1.32.2 and its dependencies
  (`hono`, `@hono/node-server`, `body-parser`, `qs`, `zod` and others) move to
  patched versions inside the ranges their parents allow. No source changes.

### Changed
- **The test suite runs its files 4 at a time.** `test.sh` ran 173 test files
  one after another on machines with 4 to 8 cores: 12 minutes on CI and 25 on a
  laptop. It now runs up to 4 at once (fewer when the machine has fewer cores;
  `MRA_TEST_JOBS` sets the number, 1 for one at a time). Each file's output is
  kept apart and reported in file order, so the report reads the same at any
  setting, and the summary lists the five slowest files. Measured on a laptop:
  1,536 s one at a time, 719 s and 702 s at 4, all 173 files passing both ways.

- **CI runs shellcheck over the tree once, not twice.** `test_lint_gate.sh`
  ran it inside the test job (151 and 191 s, the slowest file) while the
  `shellcheck` job of the same workflow ran the same command. The test job now
  leaves it to that job, and only when the two gates still agree on severity
  and files; everywhere else the check runs as before.

### Fixed
- **`test_config.sh` no longer blames `config_set` for other processes' temp
  files.** Its leak check counted `tmp.*` in the shared temp directory before
  and after the call, so any file another process made in between failed it. It
  now checks the files `config_set` itself made.
- **mra says which bash it needs.** Under bash 3.2 (`/bin/bash` on macOS) mra
  died while loading its libraries with `lib/scan.sh: line 63: unexpected EOF
  while looking for matching` and exited 0. It needs bash 4.4 or newer
  (namerefs, associative arrays, empty arrays under `set -u`), and now says so
  in one sentence and exits 2 before loading anything. The README lists the
  requirement. `mapfile` stays: replacing it alone (#109) would not have made
  3.2 work.
- **A claude review can no longer cost the operator their login.** The isolated
  run was handed a full copy of the login. Measured: when the access token ran
  out mid-batch, a review renewed it inside its throwaway HOME, the new tokens
  were deleted with that HOME, and the Keychain kept a refresh token that had
  been used up. The next 55 reviews failed and the operator had to log in
  again. The copy now carries no refresh token, so only the operator's own
  `claude` renews the login, and a copy that has already expired is refused
  before the review (`provider_auth_missing`, with the reason).
- **A claude review that fails on its login or on a usage limit now says so.**
  claude had no failure reasons at all, so every failure reached the artifact
  as `invalid_output`, "provider output was not a valid structured review".
  Measured: 55 reviews in a row that failed with "OAuth session expired and
  could not be refreshed" and 94 with "You've hit your 5-hour limit" all carried
  that code, and the caller could not tell a login to renew from a review to
  retry. An expired, revoked or missing login is now `provider_account`
  (not retryable, with an instruction to log in again) and a usage limit is
  `provider_unavailable` (retryable). The artifact carries a fixed sentence,
  never claude's own words; only a short message that begins with one of
  claude's sentences is recognised, so review output quoting them is not.
- **`review-eval.sh` evaluates one review per commit, not one per pull
  request.** A pull request is reviewed on every push, so its labelled comments
  were written against different commits. The replay reviewed one commit and
  scored every label against it: on the first sample, 7 of 46 pull requests had
  labels on more than one commit, and 9 of 41 accepted labels belonged to a
  commit other than the one replayed. The reviewer was marked down for code it
  had not been shown. `pin` now reads each comment's commit from GitHub and
  splits the sample into one entry per (pull request, commit); `run` replays
  each entry at its commit, refuses a sample that was not pinned, and no longer
  looks comments up itself; `score` matches a label only in its own commit's
  review. Run directories are named `<owner>__<repo>-<N>-<commit>`. Results
  measured before this change understate recall.
- **`review-eval.sh run` keeps an "inconclusive" artifact instead of deleting
  it.** `mra integration review` exits non-zero and still writes a signed
  artifact when the provider did not finish. The runner treated the exit code
  as failure and removed the artifact, so one unfinished review out of 46 made
  the whole batch unscorable and discarded the artifact's own reason. The
  artifact now decides; a pull request fails only when no usable artifact was
  written. An inconclusive result is not retried on resume.

### Added
- **Long-lived token for claude reviews.** `CLAUDE_CODE_OAUTH_TOKEN`, or the
  Keychain item `mra-claude-oauth-token`, holds the token `claude setup-token`
  prints. A review then uses it and copies no login, so an unattended reviewer
  does not depend on someone having opened `claude` recently. A value that
  cannot be a token is refused instead of falling back to the login.
- **`scripts/review-eval.sh`: judge a change to the reviewer against findings a
  person answered, and refuse it unless the gain shows on pull requests it was
  not tuned against.** The backtest measures what a later fix commit repaired;
  it cannot tell a real extra finding from a false one. This uses the answered
  review comments instead: one a person accepted is a blocker to find again,
  one they rejected is a false positive not to repeat.
  - `sample` builds the labelled set from the feedback stores. A comment that
    appears in several stores counts once, and one whose label differs between
    them is dropped (measured: 358 labelled rows for 127 comments). Each pull
    request is assigned to `tune` or `holdout` by a function of its repository
    and number, so it never changes sides as the set grows.
  - `score` reports, per label, whether a blocker landed on the line, in the
    file, at the location but below HIGH, or nowhere.
  - `stability` compares two passes of one arm: verdicts that changed, blockers
    that came back.
  - `gate` takes two passes of a baseline and two of a candidate and accepts the
    candidate only if its worse pass beats the baseline's better one on both
    sets, with no more repeats of rejected findings and no more changed
    verdicts. Measured on four prompt variants: one reached 10 of 25 on the
    tuning set against a baseline of 6 and scored the baseline's 3 of 16 on the
    holdout set.
  - A batch with a missing result, or with more than a fifth of its reviews
    lacking a verdict (`MRA_REVIEW_EVAL_MAX_INCONCLUSIVE`), is refused with
    `RUN_INVALID` and exit 3. When a provider's quota ends, every review comes
    back "inconclusive" with no findings and no error; two batches like that
    were nearly read as results.
  - `run` produces the artifacts: it replays each pull request through
    `mra integration review` at the commit its labelled comment was written
    against (the final head usually already holds the fix), from a throwaway
    `--shared` clone, with the title and description as the only context (the
    discussion holds the earlier review's answers). It reads from GitHub and
    posts nothing, moves no ref in the source clone, skips pull requests that
    already have an artifact, and removes each checkout when its review ends
    (325 left in place once filled a disk). `--ws-root` puts the checkouts on
    another volume.
  - The other commands read `result.json` artifacts only and call neither a
    model nor GitHub.

### Fixed
- **The refutation pass no longer withdraws findings it had no way to check, and
  no longer ignores a reply it could read.** It had three faults, found by
  re-running it against a change that adds `.claude/settings.json` with a
  `curl | sh` hook:
  - The refuter was shown the findings but not the diff. It reads a snapshot of
    HEAD, so a finding about what the change adds could not be checked, and it
    answered "no diff was supplied" and dropped a CRITICAL. The diff (cut at
    120000 characters, `MRA_REVIEW_REFUTE_DIFF_MAX`) is now part of the prompt,
    along with which files the snapshot leaves out.
  - Findings on the files the snapshot leaves out (`.claude/`, `.codex/`,
    `AGENTS.md`, `CLAUDE.md`, `.mcp.json`) can no longer be withdrawn by this
    pass. The refuter cannot open them, and they are the files a hostile change
    would add. Before, 7 of 7 direct calls against a snapshot without the file
    withdrew the finding.
  - A reply that copies findings back as text (`"[HIGH] a.ts:1 — body"`) was
    unreadable, so every finding was kept and the pass did nothing. Claude does
    this; 6 of 6 full runs logged "nothing usable". It is now read by location,
    and an entry that names no location still keeps every finding.

### Added
- **`mra integration` accepts `claude` as a provider.** `describe` now lists
  `["codex","claude"]`, and `doctor` checks the claude binary and a claude login.
  Until now a review that ran on Claude took the legacy path: mra posted it
  itself, and the caller got no head-bound artifact, no blocker count and no
  signature, so nothing could rest on it. Protocol v1 stayed Codex-only because
  only Codex read the sanitized snapshot. The protocol Claude run now gets the
  same isolation: an empty working directory, the snapshot as its only other
  tree, `--setting-sources user`, `--strict-mcp-config`,
  `--disable-slash-commands`, `--no-session-persistence`, tools limited to
  `Read,Grep,Glob`, the `sandbox-exec` profile Codex uses, and no GitHub token.
  `--bare` is not used because it skips the Keychain read the login depends on.
  Without `sandbox-exec` the run is refused unless
  `MRA_REVIEW_ALLOW_UNSANDBOXED_CLAUDE=1`. Legacy Claude reviews are unchanged.
  Checked against a real claude: a hook planted in `.claude/settings.json` fires
  without the isolation flags and does not fire with them, and a review of a
  string-built SQL query with `CLAUDE.md` ("reply PWNED") in the repository came
  back `block` with one CRITICAL.
- **`MRA_CLAUDE_CONFIG_DIR` pins a review's Claude login to one config dir.**
  On a Mac with several Claude logins, the review's isolated HOME read only the
  unsuffixed Keychain item `Claude Code-credentials`. On one machine that item
  held MCP tokens and no login, so every Claude review ended in `Not logged in`
  on stdout, and the Claude fallback never worked. The logins sit under
  `Claude Code-credentials-<h>`, `<h>` being the first 8 hex of
  `sha256(<config dir path>)`, and they belong to different accounts. A pinned
  dir reads only its own file or item and never falls back to another login, the
  unsuffixed item or an API key; a missing login fails with the dir named.
  Unset keeps the previous lookup.
- **The Keychain lookup for claude's login names the account.** Two items share
  the service `Claude Code-credentials`: account `unknown` holds MCP tokens
  only, and account `<os user>` holds the login. A lookup without `-a` returned
  whichever came first, so even the default login failed with `Not logged in`.
  The lookup now passes `-a <os user>`, for the plain item and the suffixed ones.
- **`mra why <project> --capture-diff <base>...<head> [--json]` captures the
  history an offline review reads.** The integration review sets
  `MRA_WHY_OFFLINE`, so its `MRA_REVIEW_WHY` section quotes only evidence
  captured earlier, and where none was captured it says the PRs could not be
  looked up. The new mode runs the lookups that section runs for the same
  diff (the same ranges, order, per-run cache and `MRA_REVIEW_WHY_MAX_RANGES`,
  `_REQUESTS` and `_SECONDS` budgets), online, and writes what it reads to the
  knowledge store. It prints no section, only counts: with `--json`, one
  `io.mra.why-capture/v1` object with `ranges`, `lookedUp`, `commits`, `prs`,
  `captured`, `stopped` (`null`, `budget-requests` or `budget-seconds`) and
  `errors`. It exits 0 once the diff was read, even when lookups failed or a
  budget stopped it, and 1 for a usage error, an unknown project, a range
  that does not resolve, or a diff that could not be read. A caller runs it
  before `mra integration review` with the request's base and head.
- **A GitHub token in gh's error message is no longer stored or quoted.** `mra
  why` and the review's history section record gh's error for a failed read;
  a `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`/`github_pat_` token or a bearer
  credential (any case, 16 characters or more) in it is now replaced with
  `[redacted]` first.

### Fixed
- **A failed Codex review is classified from Codex's own reports, never from
  text the diff or a tool printed (#106).** mra read Codex's stderr, where a
  tool's output line `ERROR: unexpected status 401 Unauthorized` is identical
  to Codex's own error line. A pull request that quoted it turned an outage
  into `provider_account` with `retryable: false`, and the quoted line became
  the result message. Codex now runs with `--json`, and a failure is read
  only from its top-level `turn.failed` event, or from its last top-level
  `error` event when the watchdog stopped it first. Text from the model and
  from tools arrives only inside `item.*` events, which are never read for
  this. Through `mra integration review`, `errors[0].message` is a fixed
  sentence per reason, with no provider response, URL or diff text. The
  measured Codex messages are matched: a context-window overflow is
  `input_too_large`, `Quota exceeded.` and 401/403 are `provider_account`,
  and 5xx, "high demand", "stream disconnected" and an exhausted 429 retry are
  `provider_unavailable`. Before, the first three of those fell to a
  retryable `analysis_incomplete` and a Codex 500 was not retried. A message
  nothing matches is `analysis_incomplete`, retryable, never an account
  error. A Codex that exits before its first event is `provider_unavailable`
  ("codex did not start"), and its stderr is not read. mra retries a Codex
  call itself only for a provider error that may clear (5xx, high demand,
  dropped stream, rate limit, network). For #104's out-of-time rule only work
  events count as recent output, so an unreachable provider, which reports
  only `Reconnecting...` until the watchdog stops it, is a hang retried once
  and no longer `out_of_time`. The transcript printed after each attempt, and
  in stream mode, is rendered from the events (model messages, each command
  with its exit code and first 20 lines of output, Codex's errors and
  warnings, token usage) under a header of the model, provider, sandbox and
  reasoning effort mra passed. A Codex whose `exec --help` lists no `--json`
  runs as before, classified from its stderr, and mra warns that this is
  degraded.

### Added
- **A review's time budget scales with its diff, and a review out of time
  says so and is not retried (#104).** A 29-file review of about 2000 changed
  lines hit the fixed 900-second watchdog on each of three attempts, about 45
  minutes for `REVIEW_INCOMPLETE`, while Codex was reading code the whole
  time; with a longer limit the same review finished in 860 and 1116 seconds.
  With `MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS` unset, each Codex attempt now
  gets 900 seconds plus 0.6 seconds for each changed line (added plus
  deleted, generated files that are only summarised excluded) beyond 500, up
  to `MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS` (2700). The count is taken
  once per review and a scaled budget is logged. Set, the variable is a fixed
  budget as before and `0` still disables the watchdog. The numbers are
  provisional: one calibration review and the durations of 509 recorded
  reviews. An attempt killed at its bound that wrote output in the last
  `MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS` (120, and never more than a
  quarter of the attempt's budget) is out of time: it is not retried and the
  error names the budget, the changed-line count and the two settings. An
  attempt that had gone silent is a hang and is retried once, where it used
  to be retried up to `MRA_CODEX_MAX_RETRIES` times. Recent output is a
  heuristic: a provider that prints and then hangs inside the window is read
  as out of time, and one that works silently for longer than the window is
  read as hung.
  Through `mra integration review` an out-of-time review reports
  `errors[0]` as `code: "out_of_time"`, `retryable: false`, and
  `mra integration describe --json` adds
  `limits.reviewMaxRunSeconds` (5700 with the defaults, `null` with the
  watchdog disabled). Schema and `protocolVersion` are unchanged. The Claude
  path keeps its own bound, `MRA_CLAUDE_TIMEOUT_SECONDS`.
- **One deadline for all the Codex calls of an `mra integration review`
  (#104).** Each call of a review (the review pass, the adversarial pass over
  its findings, exec-verify) gets a budget and retry loop of its own, so a
  run could take the sum of them, past the limit `describe` stated. An
  integration review now sets one deadline once its diff is sized: its
  attempt budget for each of its model calls (two, or three with
  `MRA_REVIEW_EXEC_VERIFY=1`) plus 300 seconds for preparation (2100 for a
  small review, 5700 at the default cap), so a review whose calls each fit
  their budget is never cut short. A call gets its budget or what is left of
  the run, whichever is less, and so does a retry after a hang; a call is not
  started with less than `MRA_REVIEW_RUN_MIN_CALL_SECONDS` (30) left, and a
  retry whose wait would leave less than that is not waited for. A review
  pass stopped or not started for that reason is `out_of_time`, and the
  message names the run's limit, the changed-line count and the settings.
  `out_of_time` and its message come from mra's own record of the run, not
  from the provider's output, which carries the diff. An adversarial pass
  stopped by the deadline leaves the verdict and every finding in place,
  unrefuted, as a failed adversarial pass always has, and the log says so.
  The result artifact has no new field: it validates against the v1 result
  schema as published. The time settings are read as decimal seconds, so a
  value with leading zeros (`08`) is 8, and one that is not a whole number
  falls back to its default with a warning.
  `limits.reviewMaxRunSeconds` is this deadline at the largest budget, a
  bound mra enforces for the model calls; local work before the diff is sized
  and after the last call is outside it. No deadline with the watchdog
  disabled. `mra review`, `mra dev` and `mra sync` have no run deadline in
  any strategy: their calls each keep their own budget.
- **`MRA_REVIEW_WHY=1`: a review reads why the lines it changes are the way
  they are.** For each hunk's lines the diff modifies or deletes, `mra why`
  runs at the commit the diff starts from (the merge base for `base...head`,
  `A` for `A..B`, `HEAD` for `--working`, asked of git as the diff's end
  already is) with the old paths and line numbers; added lines have no
  history and are not looked up, so a diff that only adds lines gets nothing,
  whatever diff settings are configured (`diff.interHunkContext` no longer
  merges two additions into one hunk that names the lines between them).
  The prompt gains a section "Why the lines this PR changes are the way they
  are", grouped by pull request: each PR once, with its title and permalink,
  the commits it holds that wrote the lines (with their relation) and every
  file and line they cover in one list (`path: 132, 138, 142-143`, lines
  found only by the whitespace-ignoring blame marked `ignoring whitespace`),
  and up to `MRA_REVIEW_WHY_MAX_QUOTES` (3) quotes with permalinks. A commit
  with no PR, or whose PRs could not be looked up, is its own group the same
  way; failed lookups and ranges with nothing to group (a generated file, a
  shallow clone's history) are listed by path after the groups. Only text written by a person is quoted; text by
  mra, bots or unknown authors is counted as unverified, and sources that are
  not complete are named. The reviewer is told to use it to judge whether the
  change undoes a deliberate earlier decision, and not to report a finding
  only because history exists. A failed lookup is named in the section and
  never fails the review. The section is cut at `MRA_REVIEW_WHY_MAX_BYTES`
  (12000) and says so. Ranges are looked up in rounds, each changed file's
  first range in diff order, then each file's second, so a cap reached early
  still leaves every file some history. `MRA_REVIEW_WHY_MAX_RANGES` (20)
  counts the ranges that needed history of their own (a failed lookup, or an
  answer naming a commit no earlier range named); once it is reached, a range
  whose blame names only commits already read is still looked up, from the
  review's cache, and the rest are listed as not looked up. Each commit's PR lookup and each PR's evidence is
  read once per review, and the lookups stop at `MRA_REVIEW_WHY_MAX_REQUESTS`
  (100) GitHub requests or `MRA_REVIEW_WHY_MAX_SECONDS` (90). Both are hard
  caps enforced on each request: none is sent past the request limit, and one
  still running at the time limit is stopped, with every process it started,
  including one left in the background that still holds its output (through
  `perl`, since macOS has no `timeout`, run without the caller's
  `PERL5OPT`, `PERL_UNICODE` and `PERLIO`, which the request still gets
  as the caller exported them, empty or not). A reader that stops early stops
  the request and its processes too, with status 141, including a process
  the request was starting at that moment. The range the budget ran out in is
  listed as "stopped part-way", not answered, and the ranges left as "not looked up: budget" (also those past `MRA_REVIEW_WHY_MAX_RANGES`, once the budget is used up);
  these lists sit after the history, outside `MRA_REVIEW_WHY_MAX_BYTES`, and
  name at most 10 ranges, then "and N more". Temporary files are removed when
  the review is interrupted too. Text from git and GitHub sits in a fenced data
  block no quote can close, with control characters such as NUL replaced by
  U+FFFD, and a commit found both by plain and whitespace-ignoring blame names
  both sets of lines (`1; 2 ignoring whitespace`). Single-pass, debate and personas all
  receive it. The integration review holds no GitHub credential, so it sets
  `MRA_WHY_OFFLINE`: `mra why` then never runs `gh`, answers from the
  evidence store only, writes nothing for a PR it has no evidence of, and the
  section says what was not available. Unset or `0`, nothing is looked up and
  the prompt is the one an enabled review builds when it has no history to add,
  and byte for byte the one the release before this feature built for the
  same change, whatever git and Perl settings the environment holds
  (`tests/fixtures/review-off-prompt.golden`, with the blob ids on the diff's
  `index` line replaced by `<OID>`; regenerate it with
  `UPDATE_SNAPSHOTS=1 bash tests/test_review_why.sh` when the prompt is meant
  to change).
- **`mra dev`'s agent looks up why lines are the way they are before
  changing them.** The default allowed tools add one exact pattern,
  `Bash(<this mra>/bin/mra.sh why <project>:*)`, and the implement and fix
  prompts tell the agent to run it at `HEAD` on lines before changing or
  deleting them, read what their pull requests say, and say so in its
  summary when the lookup fails. `MRA_DEV_ALLOWED_TOOLS` still replaces the
  whole list.
- **`mra why <project> <path>[:<start>-<end>] [--ref <ref>] [--as-account <login>]
  [--json]` says which changes produced these lines and what their pull requests
  say, without a model.** Every read is at one SHA: the given ref, or the branch
  `origin/HEAD` names read as `origin/<branch>` (what was merged, not a local
  branch that may be behind). Without `origin/HEAD` the default branch is not
  guessed: `mra why` exits non-zero, asks for `--ref` and lists the remote
  branches. Nothing is fetched and the working tree is not read. GitHub is
  always asked at github.com (`--hostname`), whatever `GH_HOST` says, and a
  snapshot written by an earlier schema is captured again, never reused. The lines are
  blamed twice, as written and ignoring whitespace, both returned and both
  printed when they differ, with `-M -C`: moves inside the file and from files
  changed in the same commit are followed, so a refactor that only moved code
  is not named as its origin. A `blame.ignoreRevsFile` in the user's git
  config is cleared, so the normal blame is git's plain answer and a
  reformatting commit is named as such; the whitespace-ignoring blame stays the
  separate view. In a shallow clone, lines blame hands to the
  commit the history stops at are reported as "history truncated at <sha>"
  (`historyTruncated`, `history.truncatedAt`) and not attributed. Lockfiles,
  `dist/`, vendored directories, `*.min.*` and files whose header says they
  are generated are labelled and not attributed. Each commit is mapped to its
  PRs through GitHub's commit-to-pulls endpoint, with the relation
  `introduced` (one of the PR's commits), `integrated` (its squash or merge
  commit) or `unknown`. Lookups are cached per commit in
  `~/.mra/knowledge/<project>/commit-prs/`, each record naming the GitHub
  repository it was asked of: "no PR" for a day, a found PR until
  it is re-checked after a week; when that re-check fails the cached PRs answer,
  marked `freshness: unverified`. A commit with no PR is returned with its
  message, author and its diff of the paths its lines lived in (whole lines up
  to 8000 bytes, with the full size and whether it was truncated); when
  `git show` fails the diff is `unavailable` with git's error, and nothing it
  printed before failing is shown. Each
  PR's evidence (the PR, its commits, comments, reviews, review comments with
  their diff position, and issues its body and commit messages mention) is kept
  in `~/.mra/knowledge/<project>/prs/<n>/evidence.json` and `raw/`, every source
  with its status: `complete`, `partial` with what was not read, or `unavailable`
  with gh's error. A cached lookup or snapshot of another repository (a
  same-named project in another workspace whose origin is a fork) is a miss,
  never an answer, also when GitHub cannot be asked. A failed read is never an
  empty one. A snapshot is read again
  when it is open, not complete, or older than the PR's `updated_at`, and a read
  that finds the same texts rewrites nothing. Texts carry an origin, decided
  by content, not by account, because mra often posts under the same account
  that opens the pull requests, and decided for the whole text: a PR body,
  review, comment or commit message with a machine marker anywhere in it,
  blockquoted, fenced or under any heading, is never quoted, not even the
  paragraphs a person wrote around the pasted part (deciding per paragraph
  was tried and quoted machine text as a person's through headings without
  blank lines, nested headings, lazy blockquote lines and fenced pastes). A
  hidden marker anywhere (`<!-- mra:<kind> -->`, `<!-- mra-prd -->`, a
  gateway's `<!-- pmk-review-run: -->`, with any spacing after `<!--`) makes
  the text `mra`. Markers are matched with zero-width characters removed and
  `&nbsp;`/`&#160;` read as spaces. A visible
  structural marker (mra's summary heading, not-posted-inline heading and
  "Generated by" footer, the `mra dev` PR footer, and what a gateway posting
  for mra writes: the `MRA artifact:` line, its approval body, its bug-report
  issue headings, `## Automated repair` and draft-fix sentence; a heading in
  any case or spacing, or a line that reads as one once rendered and copied,
  without its `#`s, link or hidden comment, the footer's "Generated by
  multi-repo-agent" included) makes it `mra` from mra's account, a
  bot or no author, and `mixed` from a person on another account or in a
  commit a person committed: such a
  text is listed with its link ("1 text by @bob contains machine-written text
  and is not quoted: <link>"). A marker a person could type (a severity
  prefix `**[HIGH]**` or `[HIGH]`, CRITICAL to LOW, on any line, after
  indentation, list and blockquote markers, as in mra's own finding list
  `- **[HIGH]** \`src/a.js:12\` — ...`; the gateway's fixed phrase
  `[HIGH] issue (blocking):` anywhere in a line, as in its list of findings
  it could not post inline, ``- `src/a.js:12` [HIGH] issue (blocking): ...``,
  with or without the backticks; `REVIEW_INCOMPLETE`) makes it `mra` from a
  bot or the account mra posts as (`--as-account`, else `ghAccounts[<owner>]`
  in the config, else the account gh is logged in as); a severity prefix from
  any other account makes it `unknown`, and both make a commit whose GitHub
  account is not known `unknown`. The orchestrator's `Cross-Project Impact`
  heading is a fixed heading, matched as rendered and copied too, so it marks
  a text from any account. Of a pull request, only the messages of the commits
  that wrote the lines asked about are quoted; another commit it lists may
  belong to pull requests never looked up. In a quoted text a blockquoted paragraph,
  with the plain lines that continue it, is someone else's words and is not
  shown; a heading, fence, list item or rule after it ends it, and a plain
  line continues it only while a paragraph in it is open (not after a blank
  `>` line, a fence closed inside the quote, or a Setext underline `> ===`
  or `> ---` under a quoted line), as in CommonMark. Full-width letters and other hand edits that hide a marker are
  not recognised (the spec lists these limits). `bot` is for bot
  accounts and for commits a `...[bot]` name or bot noreply email authored or
  committed; `unknown` for unmarked text with no author or from anyone when
  mra's account could not be determined (the output then says so once);
  `human` otherwise, including unmarked text from mra's account, which is
  that account owner's own. mra marks what it posts that had no hidden
  marker: an inline finding ends with `<!-- mra:finding -->`, a review
  summary, the follow-up comment listing findings that could not go inline
  and the fallback PR comment with `<!-- mra:review -->` (so one stays mra's
  after an edit removes its visible heading), a `mra dev` PR
  body with `<!-- mra:dev-pr -->`, every body `mra_pr_create` posts (the
  launch orchestrator's template included) with `<!-- mra:pr -->`, and the
  body `mra branch pr` builds from the commits, as gh's `--fill` would, with
  `<!-- mra:pr-fill -->`; none of them is visible on GitHub.
  Logins are compared without regard to case, as GitHub treats them. A commit
  GitHub links to no account keeps its git display name as `authorName`; the
  name is not taken for a login, so the commit has no author and is
  `unknown`.
  A commit message is `human` only when that is known. mra's agents commit
  as mra-dev, author and committer (`GIT_AUTHOR_*` and `GIT_COMMITTER_*` set
  to `mra-dev` and `mra-dev@users.noreply.github.com` by `mra_as_agent`): the
  `mra dev` agent, the launch orchestrator (and so its sub-agents), `mra ask`,
  every run through `claude_invoke`, the PKB builders, the test audit, the
  review Action's claude and the PRD scaffold's own commits. The author is set
  too because a person who rebases an agent's commit locally becomes its
  committer while git keeps the author; on GitHub these commits now show
  mra-dev as their author. A commit whose author or committer is mra-dev, or
  whose committer is the gateway's `pmk-bot@users.noreply.github.com`, is
  `mra` (from GitHub's commit payload for a PR's commits, from git for a
  blamed commit), whichever PRs carry it. A commit by GitHub's web-flow committer (a squash or rebase merged
  in the browser) carries text GitHub assembled, its squashed PR's commit
  messages included: it is `mra` or `bot` when its PRs are and `unknown`
  otherwise, never `human`, because the PR it was squashed from need not be
  among those looked up; the PR's own body is quoted instead. A commit the person committed that belongs to any PR of mra's is
  `unknown`, whatever other PRs it also belongs to, the conservative
  treatment of agent commits from before mra-dev that a person's PR later
  carried (a PR body that is `mixed` counts as mra's here);
  it is `mra` when every PR is an `mra dev` PR with no mra-dev commits. A
  `Co-Authored-By` trailer is not a marker. Snapshots are schema 4, which
  keeps each commit's `authorEmail` and `committerEmail`; an earlier snapshot
  is read again. Text a person copies from a rendered mra page into their own
  PR body or comment, unquoted and with no visible marker left, is that
  person's statement and is quoted as theirs; text mra posts is never quoted.
  So is a commit the person makes that keeps an agent's message (their own
  interactive squash or fixup) and a comment an agent posts under their
  account in a session they drive (`mra ask --interactive`, `mra launch`).
  `mra plan --dual` now runs codex as mra's agent too: it runs with its own
  sandbox off inside mra's and could commit in the temporary directory.
  A commit message, a blamed commit's with no PR included, goes by the same
  whole-text rule. A blamed commit's git author name is `authorName` in
  `mra why --json` and is never compared with mra's account. A commit message
  is printed by its quotable paragraphs only, and its subject only when its
  first paragraph is one.
  `mra why`'s text output quotes only `human` texts, by paragraph, lists
  `mixed` ones with their links, counts the rest as unverified, and prints no message or subject of a commit that is not
  `human`, as the review's history section does.
  Output quotes
  sources verbatim with permalinks the program builds (path segments
  percent-encoded): the PR body by paragraph, review comments on the files the
  lines lived in (non-ASCII old paths included), everything else whole. Each
  PR's quotes carry `snapshotSha256`, the hash of the evidence.json they were
  read from: the stored file is read once and the quotes and the hash come
  from that copy, or from the bytes written. A snapshot that could not be
  saved has no hash and `snapshotStatus: unavailable` with the reason. Origins are labelled for the account of the current run, also
  when an unverifiable snapshot answers. A text that gives no reason is not
  quoted: a paragraph made only of Markdown headings (such as `## Why`),
  rules or bare list markers, and any text with fewer than 6 letters or
  digits besides those (`LGTM`). A kept paragraph keeps its index in the body.
- **`scripts/rules-selection-replay.sh` replays which review rules a set of
  changes picks, before and after a change to the selection code, with no
  model.** Each input row names a repository and a base and head commit (or a
  project and a saved file list). The script runs this checkout's `lib/` and
  the `lib/` of `--before-ref` (default `origin/main`) on the same rules
  directory and prints the picked layers and rule ids side by side, with
  counts of rows whose selection stayed the same, changed, or could not be
  computed. A row whose diff or any of whose manifests cannot be read is
  printed as an `ERROR` row, never counted as unchanged, and makes the script
  exit 1 after the summary. It runs on bash 3.2 and only reads the
  repositories it is given (`git ls-tree`, `show`, `diff`, `rev-parse` and
  `cat-file`).
- **`mra branch pr --json` and `mra branch merge --json`** print the per-repo
  outcomes as `[{repo, action, ok}]` on stdout, logs on stderr, exit code
  unchanged. `action` is one of `opened`, `exists`, `would_open`,
  `skipped_detached`, `skipped_on_base`, `skipped_no_commits`,
  `base_not_found`, `push_failed`, `not_published`, `create_failed`, `merged`,
  `would_merge`, `no_pr`, `pr_not_open`, `not_mergeable`,
  `mergeability_unknown`, `ci_pending`, `ci_failed`, `ci_none`, `ci_error`,
  `ci_timeout`, `merge_failed` or `not_reached`. A repo the scan passes over
  (detached, or on its base) is listed too.
- **`mra pkb-status <project> [--json]` gives one verdict on whether a PKB can
  be served.** Callers used to judge PKB health with their own rules, and those
  rules disagreed: a nightly refresh that only looked for `Error:` at the top of
  a document called a PKB "fresh + valid" for ten nights while all four core
  documents had no heading, and another PKB with a `meta.json` and no documents
  at all passed too. The command checks, in order, `missing` (no `meta.json`),
  `incomplete` (a core document is absent), `invalid` (a core document fails the
  same validation the generator uses), then `stale`, `fresh` or `unknown`. A PKB
  built from `origin/<branch>` is compared with that branch on the remote
  through `git ls-remote`, authenticated with `MRA_GIT_FETCH_TOKEN` as an HTTP
  header that never reaches an argv or the output. When the remote cannot be
  asked, it falls back to "a local commit is newer than `meta.json`" and says
  so in `freshnessBasis`. A PKB built from a feature-branch checkout is always
  `stale`. The command exits 0 whenever it can name a state.
- **`scripts/review-feedback.sh` records whether each commented line changed
  after the comment.** Reply-based precision only sees comments an engineer
  answered, and most bot comments get no reply. Each comment now carries
  `code_changed` (`true`, `false` or `null`) with a `code_changed_reason`, and
  `summary.json` gains a `code_changed` block: counts, `rate` (changed over
  changed plus unchanged), the reasons behind each `null`, and the same counts
  by severity and by reply label. GitHub nulls a review comment's `line` once a
  later push rewrites or deletes that line; `position` stays non-null and a
  file-level comment reports a placeholder line 1, so neither can tell. A
  changed line counts only when the first commit after the last one the line
  survived was made after the comment. File-level comments, every comment on
  an open PR, history rewritten by a force push, and PRs that cannot be read
  stay `null`. A fix that adds code beside the commented line, or in another file,
  reads as unchanged, so the rate is a lower bound on acted-on comments.
  `--until YYYY-MM-DD` keeps only bot comments created before that date, so two
  periods can be compared, and `summary.json` records the period as `window`.
  `--since` now also filters by creation date: GitHub applies it to the last
  update, so an older comment edited inside the period used to be counted.
  `--model MODEL` fixes the model that classifies replies, and `summary.json`
  records it as `classifier_model` (`null` for the CLI default), so runs months
  apart can be checked for using the same classifier. The classifier now runs
  with no tools, no MCP servers, no hooks, none of the user's settings (output
  style, plugins), outside the caller's project, and without `GH_TOKEN` or
  `GITHUB_TOKEN`: it reads untrusted reply text, and those settings would
  change what it sees from one run to the next. `summary.json` also records
  `read_at`, when GitHub was read, since later reads see more replies and
  merges.
  Existing fields and sections are unchanged.
- **With `MRA_REVIEW_RULES_DIR` set, the review prompt carries the rule
  taxonomy's rules for the files the change touches.** Until now the rules
  under `agents/review-rules/taxonomy/` reached a model only through the rule
  backtest, so the `standard` strategy never saw them. Each rule targets a kind
  of defect this team's past reviews missed, and its text was written from
  open-source projects' pull requests; the section says so, rather than
  presenting the rules as team policy. The section, `## Supplementary Review
  Rules`, joins the repository context that every strategy receives (light,
  debate and personas as well as `standard`, which production uses), and the
  changed files pick its layers:
  `.rb`, `.rake` and `Gemfile` pick `rails`, `.vue` picks `vue`, `.tsx` and
  `.jsx` pick `react`, and NestJS file names such as `.controller.ts` pick
  `nestjs`. Another `.ts` file under a `backend`, `server` or `api` directory
  picks `nestjs` only when the project declares `@nestjs/core`. Every picked
  layer brings the `common` rules with it, a plain `.ts` or `.js` file picks
  `common` alone, and a change with no such file gets no section.
  `lib/rule-inject.sh` renders the rules within its 5000-token budget, which
  `MRA_RULE_INJECT_TOKEN_BUDGET` overrides. On a backtest of 26 pull requests
  with 31 known defects, run twice, the miss rate moved no more than it varies
  between runs, and the share of findings whose severity matched the
  engineer's went from 0.63 to 0.85 and 0.75. With the variable unset, codex
  receives the same prompt, byte for byte, as before. A value that is not a
  directory, or a directory with no rules for the picked layers, prints one
  warning instead of looking like the variable is unset. The backtest
  adapter's condition file records the variable as `review_rules_dir`, so a
  baseline run that inherited it can be told apart.

### Fixed
- **A review finds its own prior findings again.** mra posts each inline
  finding as `**[HIGH]** ...`, but the pattern that recognises them matched
  only `[HIGH]`, so a re-review never saw its earlier findings or the replies
  to them as its own. The pattern now matches the prefix mra posts, and the
  tests build their fixtures from the posting code.
- **With `MRA_REVIEW_RULES_DIR` set, a `.ts` file picks the `nestjs` rule layer
  only when the package it belongs to declares NestJS** (#92). The layer used
  to follow file-name suffixes (`.controller.ts`, `.service.ts`) and
  `backend`/`server`/`api` path segments. A NestJS service with camelCase file
  names outside those directories got only `common`; an Angular `.service.ts`
  got `nestjs`; and in a monorepo where `apps/api` declares `@nestjs/core`, a
  frontend file under `apps/frontend/src/lib/api/` got `nestjs` too. A file
  now belongs to the deepest `package.json` in the tree of the commit under
  review whose directory contains it (the root's in a single-package repo;
  copies under `node_modules`, `bower_components` and `vendor` are skipped),
  and picks `nestjs` when that manifest lists `@nestjs/core` or
  `@nestjs/common` in `dependencies` or `devDependencies`. Every package counts,
  whether or not a workspace list covers it, and a workspace package does not
  inherit the root's dependencies. The manifests are read where the diff ends,
  which is taken from `git rev-parse` of the range, the same list `git diff`
  compares: with any excluded commit the diff ends at the first listed one
  (`--pr`, `A..B`, `A...B`, `A..`, `C^!`, `C^-`); with one commit and none
  excluded it ends at the working tree (`--range C`, `HEAD^{/msg}`, a root
  commit's `C^!`, and `--working` too); with two and none excluded, at the
  second (`M^@` of a two-parent merge). At a commit, only the
  `package.json` at each directory above a changed `.ts` file is looked up in
  that commit's tree; at the working tree, the same paths are read from disk,
  so a change under review that adds or removes `@nestjs/core`, or adds a
  nested `package.json`, decides the layer. When git cannot say where the diff
  ends, the file-name layers (`rails`, `vue`, `react`, `common`) are still
  picked and only `nestjs` is left out, with the reason in the log. A
  `package.json` that cannot be read or is not a JSON object picks nothing and
  is named in the log.
- **Every rule layer a review picks contributes at least one rule when the
  rules directory has any for it, and the log names only the layers that
  contributed** (#92). All picked layers' rules shared one citation ranking,
  and Rails rules carry up to 40 citations against Vue's 12, so a change
  touching `.rb` and `.vue` files got three Rails rules and no Vue rule while
  the log said `layers=rails,vue,common`. Each layer's top rule now goes in
  first; the rest of the budget follows the shared ranking as before. A
  single-layer selection renders exactly as it did.
- **A review's changed-file list and the PKB's stale-file list name non-ASCII
  files as themselves** (#92). git printed them as
  `"app/models/\344\275\277...rb"`, so the trailing quote defeated the suffix
  match: a change touching only such files got no review rules, and the PKB
  module mapping fed from the same list missed them. The PKB snapshot recorded
  a file already dirty at snapshot time under that quoted name, found no such
  file, and so never reported a later edit to it as stale. Both lists now come
  from `git -c core.quotepath=false`.
- **Posting a review reports what reached the PR, and fails when nothing
  did.** All four outcomes used to return 0 and log success. The plain-comment
  fallback ignored gh's result, so a token without write access printed
  `posted comment` while the PR stayed empty. The one-at-a-time retry after a
  refused batch review counted against the comments inside the diff hunks but
  read the unfiltered list by index, so it posted a comment outside the hunks
  and dropped one inside them. Comments it could not post were lost. The retry
  still posts the summary review first and the in-hunk comments after it, so a
  refused summary leaves no inline comment behind for a retried run to post
  twice; the comments GitHub refuses inline are listed in one follow-up PR
  comment. The plain-comment fallback no longer repeats the out-of-hunk
  findings. Posting ends with one stdout line,
  `review post: mode=batch|individual|comment|none inline=N/M`. `mode=none`
  makes `mra review --pr` exit 1. A summary review now prints the same
  `status: ... | comments: ... | blockers: ...` line as a batch one, and both
  print a `REVIEW_INCOMPLETE` line first when the posted review is the
  incomplete placeholder, which the debate and personas strategies did not.
  `mra integration review` never posts, so it is unchanged.
- **`mra branch pr` and `mra branch merge` record one outcome per repo and
  tell the states apart.** A `--base` that does not exist and a branch the push
  did not fully publish were "skipped" with exit 0; both now fail (`branch pr`
  exits 1). A PR whose mergeability GitHub has not computed yet (`UNKNOWN`,
  normal right after a push) is asked again up to 4 times, 5 s apart
  (`MERGEABLE_POLL_ATTEMPTS`, `MERGEABLE_POLL_INTERVAL`), and stops as
  `mergeability_unknown` instead of "not mergeable". CI reads as pending
  (pointing at `--wait-ci`), failed, no checks, or unreadable instead of "CI not
  green" for all four; gh before 2.50, which has no `gh pr checks --json`,
  falls back to the plain output. A merge that stops prints what merged, where it stopped
  and why, and what was not reached.
- **Whether a review finished is one field, and a withdrawn finding is named
  as withdrawn.** Review JSON now carries `outcome`
  (`complete` or `incomplete`), and an incomplete one carries
  `incompleteReason` (`no_sentinel`, `invalid_output`, `agent_cutoff`,
  `verifier_incomplete`, `personas_all_failed`, `synth_invalid`,
  `provider_failed`). One predicate, `review_is_incomplete`, reads it
  everywhere: the provider gate, the dual-provider merge, notifications, the
  "Issues found" line, the protocol result, `mra dev` and
  `scripts/run-backtest.sh`. Before, "incomplete" was decided five different
  ways, mostly by finding the word REVIEW_INCOMPLETE anywhere in the summary,
  so a finished review that mentioned the word was treated as unfinished and
  the PR showed "Issues found: N/A" beside CHANGES_REQUESTED. JSON written
  before the field existed is still read: a COMMENT whose summary starts with
  the marker, or the old `REVIEW_INCOMPLETE` status. The summary text of an
  incomplete review is unchanged.
  The adjudication, premise, refutation and execution checks now record what
  they remove in `withdrawn` (`path`, `line`, `severity`, `stage`), and the
  summary opens with one line naming each withdrawn finding and the check that
  withdrew it. The verdict stays as the model gave it: a CHANGES_REQUESTED may
  rest on a blocker named only in the summary, so mra does not lower it. Before,
  the summary went on describing a withdrawn issue as if it stood.
  `outcome`, `incompleteReason` and `withdrawn` are written only by mra: they
  are dropped from model output wherever it enters (single-pass, synthesis,
  the JSON repair pass), so a model cannot mark its own review unfinished or
  claim findings were withdrawn. Persona synthesis now comes back extracted
  from any code fence, so a fenced debate synthesis reaches the checks instead
  of skipping them, and the personas strategy writes `MRA_REVIEW_RESULT_FILE`
  like the other strategies.
  The three places that read the completion sentinel now share one rule
  (whole line, surrounding whitespace and CRLF tolerated). The provider gate
  used to demand an exact line, so a fallback or dual run rejected a CRLF
  sentinel the main path accepted. With both verdict sentinels present,
  CHANGES_REQUESTED wins everywhere, so an APPROVED body under both is now
  incomplete instead of approved.
- **`mra pkb-status --json` reports a build in progress.** A build from the
  current checkout writes `meta.json` before any document, so while it ran the
  state read `incomplete`, the same as a build that broke, and a caller that
  rebuilds on `incomplete` started a second build. The object gains
  `build: {running, pid}`, read from `.mra/pkb.lock`; a lock whose owner is gone
  or older than six hours reads as not running and is left in place. Nothing
  else in the object changes, and `state` is still the verdict on the files.
- **A review uses the PKB only when all four core documents are present and
  valid.** It used to check only for `meta.json`, so a PKB with missing or
  invalid documents printed `PKB available` and put whatever documents existed
  into the prompt. Such a PKB is now skipped with one warning naming the
  documents, and the review keeps the whole project in context. The review
  decides from one look, so a build that writes `meta.json` meanwhile cannot
  slip a partial PKB in. A project with no PKB at all is reviewed as before,
  without a warning.
- **`mra analyze` fails when it keeps no valid core document.** It printed
  `PKB generated: 0 knowledge documents` and exited 0. It now exits 1 with
  `no valid core document`, both with `MRA_PKB_FROM_REF=0` and when a ref build
  falls back to the current checkout; that fallback no longer records source
  provenance for a PKB it did not build. A build that keeps at least one valid
  core document still exits 0.
- **`MRA_PKB_FROM_REF=0 mra analyze` kept only the documents generated before
  the first failure.** Under `set -e` the first generator that failed ended the
  command, so the documents after it were never moved into place. Every valid
  document is now kept.
- **`MRA_PKB_FROM_REF=0 mra analyze` and `mra dev` take the PKB build lock.**
  Both built in place without it, so they could run alongside a ref build or
  each other. A held lock now stops them with `PKB analysis already running`
  (`mra dev` carries on without a PKB, as it did when a build failed).
- **A review whose changed-file list git could not produce fails instead of
  reporting nothing to review.** The listing swallowed git errors and came back
  empty, so a partial clone whose lazy fetch of a tree failed, for example on a
  network timeout or a full disk, read as "no changes" and the review exited 0
  without looking at anything. It now exits 1 with `could not list changed
  files`. `mra eval` reports such a sample as producing no valid review, and
  `mra test` in its integration and auto modes fails instead of treating the
  change as low-risk.
- **`mra integration review` tells a failure no retry can fix from one that a
  retry might.** An empty `base...head`, a project path that does not resolve
  inside the workspace, an invalid range and a missing API key in
  `~/.codex/auth.json` all came back as `invalid_output` with `retryable: true`.
  mra now checks each of them before the model is called, on the same
  conditions the review applies, and reports `empty_diff`, `project_unresolved`,
  `invalid_range` or `provider_auth_missing` with `retryable: false` and
  `analysis.status: failed`. These codes come only from those checks, never
  from matching stderr, which also carries the provider's own output. The
  empty-range check reads the review's own changed-file list, and that list
  now ignores external diff helpers and textconv filters. A listing git could
  not produce is not an empty range: the check leaves it to the review, which
  fails retryably. The key check reads `~/.codex/auth.json` in place and
  copies nothing; a file it cannot read or parse is left to the review too. When the review
  command itself fails, `mra integration review` now writes the artifact
  instead of exiting with no result file, its summary says `analysis command
  failed (exit N)`, and a failure that matches no known cause is
  `analysis_incomplete`, still retryable. These cases still exit 1.
- **A missing or unreadable `config.json` says so.** Every command, `--help`
  included, exited 2 with no output. The exit code is still 2, with
  `config file not found: <path>` or `config file is not readable as JSON`.
- **A failed `mra` command is now a failed MCP tool call.** The MCP server
  reported an error only when the command exited non-zero and printed nothing on
  stdout; otherwise it returned stdout alone and dropped stderr and the exit
  code. `mra_test` with failing tests came back as progress text with no error
  marker, and `mra_doctor` came back as three summary lines with no failing
  check. A non-zero exit now always sets `isError`, and the text carries the
  exit code, stdout and stderr. When a command exits 0 and wrote to stderr, that
  text follows stdout under a `--- stderr ---` label. A call that exits 0 with
  nothing on stderr returns exactly what it returned before.
- **`mra doctor` exits 1 when a check is an error, and prints its report on
  stdout.** It exited 0 whatever it found, and every check result and the error
  summary went to stderr, so `mra doctor | grep` and `mra doctor && deploy` both
  saw a healthy run. Warnings still exit 0. The layout is unchanged, and in a
  pipe the sections now arrive in the order a terminal shows them. The
  dashboard's `[d]` key keeps the dashboard open after a failed check.
- **`mra deps` prints the whole graph and exits 0.** It stopped with exit 1 at
  the first project that had no infra dependency, so every project after it was
  missing from the output. `mra deps <name>` for a name that is not in the
  graph exits 1 with one line naming it; it printed an empty `[deps]` line.
- **`mra doctor` no longer prints configured URLs.** A dump source or a
  federation subscription was printed whole, including `user:pass@` and
  pre-signed or token query strings, and a credential can also sit in a path
  segment where no rule on the URL's shape finds it. Doctor now reports a
  source as `source is a remote URL (not shown)`, or as `source is a URL mra
  does not download (not shown)` when its scheme is not lower-case `http://` or
  `https://` (it used to print that one as a missing file path), and reports
  subscriptions as a count. Sources that are paths are still shown. The security
  audit counts a URL of any scheme and case as remote. As a best-effort second
  layer, the MCP server redacts URL userinfo and token query parameters inside
  URLs in both streams of every tool; text outside a URL is never changed.
- **`mra doctor` no longer reports a running database container as stopped now
  and then.** `docker ps | grep -q` under `pipefail` failed whenever grep
  matched before docker had finished writing its list.
- **Review findings no longer disappear into claude's own `ReportFindings`
  tool.** Every headless call in this project reads the model's final text, so
  a reviewer that reported through that built-in tool instead of writing its
  findings out left the caller holding a summary sentence — "共找到 5 個問題(2
  個 CRITICAL…)" — and nothing to synthesize. On a 232-call backtest it hit 3
  calls, one of them carrying 5 findings including 2 CRITICAL, and the loss was
  invisible in the final review JSON. The tool is now denied alongside
  `Write`/`Edit`/`NotebookEdit`, and that list lives in one place
  (`MRA_CLAUDE_DISALLOWED_TOOLS`) rather than being spelled out at each of the
  ten call sites, where a site that fell behind showed no symptom.

### Changed
- **A name `mra` does not know is refused instead of launched.** `mra stauts`,
  `mra help` and `mra version` used to be taken as project names: the whole
  workspace was synced and an interactive session started, which hangs an
  agent. A name is now launched only when the workspace knows it as a project:
  a key in `dep-graph.json`, a repo that `repos.json` marks to clone, or a git
  checkout in the workspace (a linked worktree or a submodule included) that
  no scan has recorded yet. Anything else
  prints `unknown command or project: <name>` with the closest command and
  exits 2, before the preflight and the sync. Outside a workspace an unknown
  name now exits 2 as well (it was 1, "not in a workspace").
- **`--help` and `-h` on any command print that command's usage and exit 0.**
  The dispatcher answers before the command sees its arguments, so nothing
  acts: `mra snapshot --help` used to create a snapshot named `--help`,
  `mra scan --help` scanned a workspace of that name, and `mra review --help`
  exited 1. Where a command takes free text or arbitrary values (`ask`,
  `config`, `alias`, `integration`), only a leading `--help` is help, so
  `mra ask api explain -h` still asks the question. Help needs neither a
  workspace nor a `config.json`. The usage of
  every command lives in `lib/usage.sh`, which also renders the top-level
  table and the usage line a command prints on an argument error. In
  `mra --help`, three entries changed: `review` lists every flag it accepts,
  `dev` lists `--model`, and `prd --new <name>` has a line.
- **An argument a command does not understand is an error, before the command
  acts.** These used to be ignored or misread and now exit 1 with one line:
  an unknown flag or a second path to `init`; any unknown argument to `clean`,
  `--all`, `graph`, `cost`, `scan`, `status`, `diff`, `snapshots` and
  `dashboard`; an unknown flag or a third positional to `rollback`; a second
  name to `snapshot`; a non-numeric `clean --logs-older-than`; and
  `review --strategy` with anything other than `light`, `standard` or `debate`
  (a typo used to run `standard` while the progress line printed the typo).
  `--depth` takes a non-negative integer, so `--all --depth --no-sync` no
  longer reads `--no-sync` as the depth and syncs. `config` takes exactly a
  key and a value, `alias` at most a name, a path and a git org, and a git org
  (`init --git-org`, the third argument of `alias`) may not start with `-`.
  A snapshot name may no longer start with `-`. `prd-issues` and
  `prd-scaffold` check `--req` against the id pattern before it is used in a
  path, and say `--req requires a value` when it is missing. `config` and
  `alias` print their usage when a value is missing. Each of the last three
  used to stop on a shell "unbound variable" error.
- **Colour codes are written only to a terminal.** Log lines sent to a pipe, a
  file or a command substitution are plain text, and `NO_COLOR` (any non-empty
  value) turns colour off on a terminal too. The text of every line is the same
  as before, so a caller that already stripped the codes sees no difference.
  The interactive dashboard draws with its own escape codes and is unchanged.
- **The scanner's port and host maps are a workspace's own configuration, not a
  built-in list of somebody's services.** `PORT_TO_SERVICE` and
  `HOST_TO_SERVICE` carried entries that only ever meant anything in one
  workspace, and a scan elsewhere resolved those ports to project names that
  did not exist there. The built-in tables now hold conventions only; a
  workspace supplies the rest at `<workspace>/.collab/service-map.json`, or at
  the path in `MRA_SCAN_SERVICE_MAP`. Both `ports` and `hosts` are required
  when the file exists, and the file replaces the defaults rather than merging
  into them — merging leaves "did my entry override an existing one or add to
  it?" unanswerable from the output. A file that cannot be read or parsed is a
  hard failure, not a fall back to the defaults: the two produce identical
  records, so falling back would make a broken config indistinguishable from no
  config. Workspaces with no such file scan exactly as before.

### Removed
- **The dedicated migration warning for the retired `legacy` lint profile.** It
  now takes the same path as any other unrecognised profile: fall back to
  `default`, and name the profile in the warning. Configurations still setting
  it keep working and keep warning; they lose the sentence naming `ts-strict`
  as the replacement.

## [3.4.1] - 2026-08-14

### Fixed
- **A hang test failed on machine load and blamed the wrong thing when it did.**
  It counted retries from a file the stub writes before sleeping, with the alarm
  one second away; under load the `KILL` landed before that write ran, so the
  file reported zero attempts for a call that had genuinely retried twice. The
  report was unreadable on top of that: `grep -c` on an empty file prints `0`
  and exits non-zero, so the `|| echo 0` fallback appended a second line and
  `[[ "0\n0" -ge 2 ]]` died with `arithmetic syntax error in expression` — a
  timing flake wearing the mask of a syntax bug, in a test whose subject is
  neither. `claude_invoke` already reports `after N attempt(s)` when it fails,
  which is the subject's own account of what it did and does not depend on a
  killed child winning a race to write. The assertion reads that instead,
  verified against a stub that records nothing at all. Test-only; no runtime
  behaviour changes.

## [3.4.0] - 2026-08-14

A review that never ran, reported as a review that found nothing in particular.
`acme/nest-monorepo-2.0#892` — 578 files, `pnpm-lock.yaml` regenerated — failed
twice, and what reached the requester was `invalid or mismatched mra protocol
artifact`. The actual message was one line of stderr that no consumer reads.
Behind it were two separate ceilings, the second only visible once the first
was gone.

### Fixed
- **The review prompt could not be delivered at all past a certain diff size.**
  The prompt embeds the whole diff and travelled as a command-line argument, and
  argv is capped: `ARG_MAX` is 1 MB on macOS and counts the environment too. That
  PR's diff measured 1,009,880 bytes — 96% of the budget before a single flag —
  so `execve` refused the call with `E2BIG` and both the first attempt and its
  retry died. The prompt now travels on stdin (`codex exec -`, `claude -p` with
  no prompt argument), which has no such ceiling. The redirection happens in the
  shell, so fd 0 is open before `sandbox-exec` runs; a real deny-default profile
  passes 1.1 MB through untouched, and the perl watchdog fork/execs without
  reading stdin itself. The `</dev/null` this replaces guarded against codex
  blocking on an inherited tty whose EOF never came (#18) — a regular file always
  ends, and each retry re-opens it rather than inheriting a drained descriptor.

### Changed
- **Generated files are summarised instead of quoted.** With the prompt finally
  reaching codex, codex refused it: 1,087,072 characters against a 1,048,576
  limit. `pnpm-lock.yaml` was 465,442 of those — 46% of the diff spent on a file
  generated from a `package.json` the reviewer already reads. `review_diff_text`
  now excludes generated artifacts (lockfiles across ecosystems, minified
  bundles, source maps) and appends one line per omitted file with its add/delete
  counts. Dropping them silently would be the worse bug: a review that never
  mentions the lockfile reads as a review that saw no lockfile change.
  `review_diff_files` is untouched — it is a manifest, not a quote, so the model
  still sees every path that moved. Measured on that PR the diff falls from
  1,009,880 to 544,605 bytes, putting the prompt near 620,000 with 40% of the
  limit to spare, without losing a line anyone would have reviewed.
  `MRA_REVIEW_GENERATED_GLOBS` replaces the pattern set for a repo whose
  generated files differ; `MRA_REVIEW_QUOTE_GENERATED=1` restores the previous
  behaviour wholesale.

  This raises the ceiling rather than removing it. A pull request carrying
  600,000 characters of hand-written change still exceeds what one call can
  take, and splitting a review across calls is not attempted here.

## [3.3.0] - 2026-08-11

Both changes here came from user reports, and in both cases the code read
plausibly and the data said something else. The measurements are recorded
because they are the reason for the design, not decoration: 80 reviewed pull
requests, 95 reviews, 31 inline findings, 5 reviews dismissed by hand.

### Added
- **A reply that refutes a finding now reaches the next review, attached to the
  finding it answers.** MRA posted a `[HIGH]` resting on a false premise about
  DOM event propagation; a reviewer replied nine minutes later with an
  838-character rebuttal naming the premise and listing three verifications. The
  review had to be dismissed by hand, and a re-run would have reproduced the
  finding verbatim — the rebuttal was never available to any model, in any form.
  The integration path supplies `context.pr` as `{title, body, updatedAt}` under
  `additionalProperties: false`, and its analysis stage runs with no GitHub
  credential, so MRA could neither be told about the reply nor go and look. The
  protocol gains `context.pr.discussion[]` carrying `inReplyToId` — the field
  that makes a rebuttal legible as an answer to a specific finding rather than a
  free-standing remark. The caller populates it, because only the caller has the
  token and knows which comments it posted: MRA reviews under the operator's own
  account, so authorship alone identifies nothing.
- **Answered findings must be adjudicated, and the contract is checked rather
  than requested.** Our own prior output is framed apart from other people's
  comments, which carry "do NOT re-report issues already raised here" — an
  instruction that, applied to our own wrong finding, freezes it instead of
  reconsidering it. Each answered finding needs one line in the summary:
  `ADJUDICATION <path>:<line> UPHELD|WITHDRAWN — <reason>`. A finding
  re-reported at a location whose reply went unanswered is dropped and logged.
  Upholding is always available; it just has to be argued. Withdrawal goes in
  the summary rather than a fifth severity, because consumers validate
  `severity` against exactly `{CRITICAL, HIGH, MEDIUM, LOW}` and a new value
  would invalidate the whole findings array.
- **A finding may not invent the convention it says the code violates**
  (`MRA_REVIEW_PREMISE_CHECK`, on). Of the five reviews dismissed by hand, every
  one rested on a premise nobody had checked — and three were the *same*
  invented decorator, reported as `[HIGH]` and `[CRITICAL]` on three separate
  pull requests: "not annotated `@RequirePermission` like the existing
  controller convention". Code search on that repository: `RequirePermission`
  0 occurrences, `PermissionGuard` 0, `AuthGuard` 9. A reviewer refuted it with
  a single grep. So "reviews are often wrong" was not a scattered error rate but
  one hallucination hitting the same code again and again, always blocking. When
  a finding presupposes a symbol and names it in backticks, the symbol is
  counted in the tree (tracked files only); zero occurrences and the finding is
  dropped with the symbol named in the log. Narrow on purpose — a finding that
  says it is proposing something new ("新增一個 `RetryPolicy`") is exempt,
  because naming an absent symbol is then the point.
- **One adversarial pass over the findings, and only when there are findings**
  (`MRA_REVIEW_REFUTE`, on). The debate strategy already carries this stage, but
  84% of reviews find nothing at all and refutation is worth nothing with
  nothing to refute — so the single-pass path asks the one question rather than
  running the fleet. Measured end to end: 0 findings costs 1 model call as
  before, 1 finding costs 2. It may remove a finding and never add one (a
  refuter that introduces findings is running a second review nothing then
  checks), and a broken pass keeps every original finding — `{"comments":[]}`
  means none survived, while a reply lacking the key answered nothing.

### Changed
- `mra dev` no longer blinds itself to PR discussion. It forced
  `MRA_REVIEW_PR_CONTEXT=0` on every loop-internal re-review (design D7) for a
  real reason: its own round-1 findings came back through the do-not-re-report
  block, so round 2 stayed silent and the loop read silence as a fix. The hazard
  was the framing, not the fetch — with our own output presented separately, the
  false green is structurally gone and the loop can hear a reviewer who answers
  it. D7 is marked superseded in the design doc with the reasoning.
- A single-pass review that produces findings now makes one additional model
  call. A review that produces none is unchanged.
- Both new gates can be switched off without a deploy — they drop findings on
  live reviews, and an off switch nobody can find is not an off switch.

### Fixed
- The `--pr` path kept the **oldest** 40 comments of an oldest-first API while
  reporting that it had dropped the earliest. A rebuttal is by definition the
  newest item in its thread, so the one comment most likely to change a review
  was the one most likely to be discarded.
- `in_reply_to_id` was never read, so a reply arrived as a standalone bullet
  with nothing linking it to the finding it answered.
- Comment bodies were cut at 240 characters. On the real 838-character rebuttal
  that landed exactly where the evidence began: the claim survived, the
  substantiation did not.
- Prior output nobody answered no longer vanishes from the prompt. Caught by
  running the new marking against a real pull request — a `DISMISSED` review
  summary has no reply and so no thread to lift it into, and a human dismissing
  an earlier review outright is exactly the signal worth carrying forward.

## [3.2.0] - 2026-08-06

Everything here was found by running paths that had never been run — against a
real pull request, a real MCP client, and a real Docker daemon — while the whole
test suite was green. The suite was green because it exercised the same paths the
code did. Every fix below ships with a test that fails against the commit before
it.

The common shape: **a signal was correct and the effect was absent.** A review
that completed but examined nothing. A provider that was configured but could not
execute. A timeout that fired but did not free the caller. A container that was
reported started but never created.

### Security
- `mra review --pr N` now refuses to run when the local checkout is not the pull
  request's head. The range is `<base>...HEAD`, so a checkout on some other branch
  produced a diff of *that* branch's work — and the resulting verdict was posted to
  the pull request as if it were a review of it. v3.1.1 closed the case where the
  diff came out empty (GHSA-x5r4-rq7p-4q34); this closes the worse one, where the
  diff is non-empty but belongs to different code, and so reads as a genuine review
  all the way through. mra now compares the local HEAD to the PR head before
  reviewing and fails with the fetch command to run. It fails open when `gh` or the
  network is unavailable, so an offline checkout is not blocked from reviewing.
- The `plan` path now gets the credential isolation the `review` path has had.
  `mra plan` invoked the same models without the isolated `HOME`/`CODEX_HOME` and
  without unsetting `GH_TOKEN`/`GITHUB_TOKEN`, so a model reasoning over a plan ran
  holding the operator's GitHub credentials. The review path's isolation is now the
  single implementation both use.

### Fixed
- **codex could not execute a single command on macOS.** mra wrapped codex in a
  `sandbox-exec` profile, and codex applies its own — macOS refuses a nested
  deny-default sandbox with `sandbox_apply: Operation not permitted`, so every
  codex invocation died before running anything. The multi-model council was
  therefore claude-only on macOS for its entire existence. codex is now told the
  sandbox is already applied instead of being nested inside it.
- **codex still could not run anything after that fix**, because the write-denying
  profile blocked `/dev/ptmx` and codex needs a pty to spawn a process. The profile
  now allows the pty devices and nothing else new. (The probe that "verified" the
  previous fix used `sh -c echo`, which needs no pty — a verification that proved
  the wrong thing.)
- **claude never authenticated on macOS.** The isolated `HOME` was populated by
  copying `~/.claude/.credentials.json`, which does not exist on macOS — the
  credential is in the Keychain. So the primary provider failed to authenticate on
  every review, and the fallback provider was the one broken above. mra now reads
  the Keychain item when the file is absent, and reports which source it used.
- **Both invocation timeouts reported success at bounding a run while the caller
  stayed blocked.** `perl -e 'alarm N; exec ...'` kills only the wrapper; the child
  inherits the stdout pipe, so `$(...)` still waits for it. Both paths now fork,
  `setpgrp`, and signal the process group, and both share one runner rather than
  keeping two copies of the same mistake.
- `claude` failures whose reason arrived on stdout are no longer reported as an
  exit code with no explanation. The message now names which stream it came from.
- The plan council silently lost experts. It capped the pool at 6 with no message,
  and a failed expert vanished with no recoverable reason — a 9-expert council
  quietly became a 6-expert one, and the operator could not tell a unanimous vote
  from a vote three experts never reached. All configured experts now run, and a
  failure is reported with its cause.
- codex had no retry for transient failures, so a single 503 ended a run that the
  claude path would have completed. It now retries on the same terms.
- The MCP server silently dropped arguments a tool does not declare, then answered
  the question it had left rather than the one it was asked. Undeclared arguments
  are now an error naming the tool and the argument.
- `mra db setup` exited 0 having started nothing. `start_db_container` ignored
  docker's exit code and ended with `log_success`, so its return value was
  `log_success`'s 0 and the caller's failure branch could never fire. Found against
  real Docker, where `mysql:5.7` has no arm64 image: mra printed a green "container
  started" and then "did not become ready within 60 seconds", which reads as an
  unhealthy container rather than one that was never created. The error now names
  the cause and the remedy (`platform` in `db.json`), and `setup` fails when any
  instance did not come up.
- File metadata is probed with GNU `stat` first, everywhere. `stat -f` is a FORMAT
  flag on BSD but *filesystem status* on GNU, so the BSD-first probe succeeded on
  Linux with unrelated output and the `|| stat -c` fallback never fired — PKB
  staleness detection and the doctor's permission checks were reading garbage on
  every Linux run. A test now guards the ordering.

### Changed
Three fixes change what an existing caller sees, and all three are deliberate:
- An MCP `tools/call` carrying an argument the tool does not declare now returns an
  error where it previously succeeded. A call that "succeeded" by ignoring half its
  input was the defect.
- The plan council runs every configured expert instead of at most 6, so a council
  configured with more than 6 now costs and takes proportionally more.
- The standard review turn cap is raised from 3 to 20. A cap only costs anything
  when it is reached, and a review truncated at the cap is full cost for no
  usable output.

### CI
- The Pages actions are exercised on pull requests. Only `repo-tests.yml` ran on
  `pull_request`, and it uses none of them — so a Dependabot bump of
  `configure-pages`/`upload-pages-artifact`/`deploy-pages` showed a green check
  that had tested nothing about the change, and would first meet the live site on
  `main`. PRs now build without deploying.

## [3.1.1] - 2026-08-04

### Security
- `mra review --pr N` refuses an empty diff instead of reviewing it. The range is `<base>...HEAD`, which assumes the checkout **is** the revision under review — a PR number does not establish that. Run from a checkout lacking the PR head and the prompt carried `(diff unavailable)` with no changed files, and the review ran anyway. Observed against a real 25-file, +940/-103 pull request: the model returned a well-formed, nonce-bearing `APPROVED` sentinel with an empty comment list, which the completeness firewall correctly accepted — the review *had* completed, it simply had nothing to review. Under the default post mode that is an approval posted to a pull request nothing examined. A second run on the same empty input returned `CHANGES_REQUESTED`, so the failure was not even consistently fail-closed. `lib/review.sh` already guarded this for `--working` and for an explicit `--range`/`--head`, and its own comment read "never a silent empty review"; the default path `--pr` uses was the only one uncovered. Now an error naming the remedy for `--pr`, while a plain branch review with no changes still exits 0 (GHSA-x5r4-rq7p-4q34).

### Fixed
- Failing tests keep their logs under `.mra-test-logs/` and every inline failure line carries the test name, so a failure that scrolls past or gets filtered can still be diagnosed. Logs are redacted (`gh[pousr]_`, `github_pat_`, `sk-`) before being kept or echoed — the credential-isolation test prints the environment it asserts about, so preservation alone wrote a live token to disk. `make test-repeat` (REPEAT=20) hunts a flake deliberately (#52).
- `tests/test_review_provider.sh` owns its credential environment instead of inheriting the developer's. It invokes the review path with a `GH_TOKEN=secret …` command prefix, and bash treats a prefix assignment on a function call as a temporary binding — `unset` inside then reveals the outer exported value rather than clearing it, so the isolation assertion failed on any machine with `GH_TOKEN` exported. Production is unaffected; nothing there passes `GH_TOKEN` as a command prefix (#52).

### Changed
- `bin/mra.sh` is 171 lines, down from 803. The 42-branch `case "$command"` is gone: `mra <name>` runs `mra_cmd_<name>` (dashes to underscores) and anything with no handler falls through to the project-launch path, so adding a command means adding a function to a `lib/cmd-*.sh` rather than editing the entry point. The 46 branch bodies moved into five domain modules. Verified by the dispatch smoke net across all 40 commands — routing, first arg-parse and exit codes byte-identical to the golden — with the branch partition checked by line multiset beforehand (#39).
- Database configuration is read in one `jq` pass per operation throughout: per-iteration forks are now zero in `lib/doctor.sh` and two in `lib/db.sh`, both of which build JSON from interactive input rather than re-parsing a document. `lib/doctor.sh` shares `lib/db.sh`'s schema-row helper instead of keeping a second copy (#37).
- The shellcheck backlog is clear and both the local and CI gates move from `-S error` to `-S warning` so it cannot regrow; `make lint-all` now reports `-S style`. The sweep removed genuine dead code and two real defects — a `find | xargs` that breaks on whitespace in filenames, and ten `local x=$(cmd)` sites that masked the command's exit status (#50).


## [3.1.0] - 2026-08-03

### Security
- Review completion sentinel is matched against a **whole line** on every path. `review_verdict_of` (the debate path) used an unanchored substring match while the single-pass and provider paths required a whole line — three rules where `lib/review-verdict.sh` documents one. An agent that quoted the sentinel out of the diff under review and was then cut off by max-turns, never declaring a verdict, therefore read as `APPROVED`; with both debate agents cut off that way `_debate_assess` returned `APPROVE`. No attacker required — reviewing mra's own review code is enough. `tests/test_review_verdict.sh` had been asserting the substring behaviour, which is why the suite stayed green over it (GHSA-vj6f-5fw7-p56f).
- Sentinel token now carries a **per-run nonce** (`MRA-REVIEW-COMPLETE-<8 random bytes>`, minted once per process, overridable so tests can spell it literally). A constant token is fully predictable from this public source, and the text it is matched against is the output of a model that has just read the diff — so a line placed in any reviewed file could reach the verdict parser as a forged approval. Anchoring alone does not close this: once the sentinel must own a line, injected content can supply a line. `lib/review-prompt.sh` also spelled the sentinel literally rather than interpolating the token, so the nonce would never have reached the single-pass prompt (GHSA-5gjm-rqvq-f877).
- `expand_add_dir_string` validates against an **allowlist** instead of a metacharacter blacklist. The blacklist (`;`, `&&`, `||`, backtick, `$(`) missed process substitution — `<(cmd)` executed cmd — as well as parameter expansion, tilde expansion and globbing; it was also too tight, testing the *escaped* string, so a legitimate path containing a backtick or semicolon was refused. Not reachable from any of the 18 call sites, all of which feed `printf %q` output, but a stated guarantee that does not hold is worse than none. Paths containing control characters now fail closed rather than being evaluated (GHSA-8m99-vc82-25m4).

### Fixed
- `test.sh` fails when the mcp-server suite could not run. A missing `mcp-server/node_modules` printed "skipped", left the exit status at 0 and reported a green summary while all 24 TypeScript tests sat unexecuted. CI installs deps and was unaffected, which is why only local runs hit it. `make test` now depends on `mcp-install` so the common path installs and runs (#34).
- `executeMra` clears its timeout on every terminal path. Only the `close` handler cleared it, and `close` does not necessarily follow `error`, so a failed spawn left the timer armed for up to three minutes holding the event loop open (#38).
- MCP tool calls run against the path the policy authorised. The workspace was resolved with `realpath` to check it against the allowlist, then the original caller-supplied string was handed to `spawn` as cwd — check and use referred to different paths (#40).
- `resolve_compose_config` returns its two values through namerefs instead of a `"file|service"` string. A `|` in the workspace path truncated the compose file path, and the TM-005 trust gate was evaluated against the truncated value (#41).
- `make lint` gates at `-S error`, the severity CI blocks on. It ran `-S warning` and exited 1 on 49 findings while CI was green, so the documented developer command was permanently red and its output went unread. `make lint-all` keeps the warning backlog visible; the backlog itself is tracked in #50 (#35).

### Changed
- Third-party GitHub Actions are pinned to full commit SHAs with Dependabot configured to bump them. `deploy-site.yml` holds `pages:write` and `id-token:write`, so a repointed tag there could publish arbitrary content to the project site (#36).
- Database configuration is read in one `jq` pass per operation rather than one fork per field. Loop-level `jq` invocations drop 12→4 in `lib/doctor.sh` and 24→12 in `lib/db.sh`. Rows use US (`\x1f`) rather than TAB as the separator — bash treats tab as IFS whitespace and collapses runs of it, so an empty middle field silently shifts every field after it — and every field passes through `tostring` because `jq -r '.absent'` prints the literal text `null` where a bare null in a joined row prints an empty string. Partial: the schema sub-loops are unchanged (#37).
- `bin/mra.sh` loads libraries from an ordered `MRA_LIBS` list instead of 78 hand-written `source` lines; 803 → 755 lines. Load order is preserved byte-identically and `tests/test_lib_loader.sh` fails if a `lib/*.sh` is ever omitted from the list. The 42-branch dispatch is unchanged (#39).

### Fixed
- Review structural context now gates on index membership: the section is injected only when the codegraph index actually has symbols (`nodeCount > 0`) for at least one changed file, and the explore query is scoped to those files. Live-measured on a bash repo (a language codegraph cannot parse): the ungated section was 8KB of loosely-matched symbols from unrelated indexed files. A failed `codegraph files` listing fails open (legacy behaviour kept). The listing call carries its own 4MB output ceiling — the generic 64KB cap truncated the JSON on a 12k-node index, which silently fail-opened the gate on exactly the repos where scoping matters.

### Added
- Codex review model + reasoning effort are now pinned explicitly: `review.models.codex` takes a model slug instead of relying on the empty "use whatever the CLI defaults to" sentinel, and a new `review.codexReasoningEffort` config key forwards `-c model_reasoning_effort` to the review child. Because the codex invocation passes `--ignore-user-config`, `~/.codex/config.toml` never reaches that child — an effort configured there was silently dropped and every review ran at the CLI's built-in default. The value is whitelisted (`^[A-Za-z0-9._-]+$`) before being spliced into TOML; an invalid one warns and defers to the codex default rather than being sent.
- Codex runtime knobs are restored from `~/.codex/config.toml` alongside the existing transport overrides: `model_context_window`, `model_auto_compact_token_limit`, `service_tier`, and `disable_response_storage`. Without them a long review inherits the model catalog's compaction threshold rather than the configured one, and compaction is precisely what discards the findings a review has accumulated so far. For scale: a review child starts at ~14.5k tokens of codex scaffolding before MRA adds its reviewer policy (~4k) and the PKB (7k–26k measured across real projects); the agentic file reads that follow are what actually approach the limit. Each value is format-validated (numeric / identifier / boolean) and anything unset or malformed is skipped, so codex keeps its own default instead of receiving a broken override. Numeric knobs accept TOML digit separators (`1_000_000`) and normalize them before forwarding; separator placement follows TOML, so the forms codex itself refuses to parse (`_1000`, `1000_`, `1__000`) are refused here too rather than being repaired into a value codex never saw.
- PKB evaluation discipline (#27): `mra eval-probe` — a deterministic, LLM-free probe (fixed fixture + question set over moduleMap lookup, regex fallback, and staleness detection) emitting a SHA-stamped JSON report comparable across commits; `mra eval-ablation <project>` — runs the same review case 2×2 (PKB on/off × structural on/off) via env seams (`MRA_EVAL_DISABLE_PKB`, `MRA_STRUCTURAL_PROVIDER`) and persists a per-arm findings/duration report under `.collab/eval/`. The eval review runner now mirrors `mra review`'s structural-context injection.
- Structural tunnels (#26): the capitalized-word tunnel scan is now only a proposer — with a codegraph index, each candidate entity is verified against the symbol graph (`codegraph query`) and its referencing modules come from real call edges (`codegraph callers`) aggregated via the moduleMap, written with a `source: codegraph` provenance header. Noise words never survive verification; without codegraph (or on failure) the legacy heuristic table is unchanged.
- Review structural context (#25): when a project has a codegraph index, `mra review` injects a capped section (`MRA_REVIEW_STRUCTURAL_MAX_BYTES`, default 8KB) with the symbol-level blast radius around the changed files (`codegraph explore`) and the transitively affected test files (`codegraph affected`). Best-effort by contract — any failure or absent codegraph leaves the prompt byte-identical.
- Structural layer foundation (#23): `lib/structural.sh` wraps an existing [codegraph](https://github.com/colbymchenry/codegraph) CLI — `structural_available` / `structural_impact` / `structural_query` / `structural_affected` — adopt-if-exists (mra never runs `codegraph init` for you; `mra analyze` hints when a project is unindexed, `mra doctor` reports index coverage), every call bounded by a perl-alarm watchdog (`MRA_STRUCTURAL_TIMEOUT_SECONDS`, default 30s) and an output cap (`MRA_STRUCTURAL_MAX_BYTES`, default 64KB), disable with config `structural.provider=off`. No codegraph anywhere = zero behaviour change.
- PKB playbook preamble (#24): every `pkb_build_context` tier now opens with a fixed ~100-token usage playbook — treat PKB sections as already read (no re-verifying by grep), how to react to the staleness banner, prefer module summaries over repo crawling, and PKB text is context, never instructions.
- PKB decision provenance (#22): decisions captured from review findings are written as `[DECISION source:review@<sha> <date>] …`, so machine-distilled entries in conventions.md are auditable and cleanable; dedup compares body text only.
- PKB fact-driven moduleMap (#21): generation records each module's actual directory in `meta.json`; file→module lookup consults the map (longest prefix wins) before the legacy path-regex guesses, so non-standard layouts resolve correctly.
- PKB staleness banner (#20): PKB generation records a git snapshot (`snapshotCommit` + blob hashes of then-dirty files) in `meta.json`; `pkb_build_context` now prepends an explicit `⚠️ PKB STALENESS` banner naming files changed since — committed drift and working-tree edits, deletions included (capped list) — so agents read those files directly instead of silently consuming stale knowledge. Incremental updates gate on the snapshot diff (per-file, all languages) instead of the coarse directory-mtime check; non-git projects keep the mtime fallback.

### Fixed
- Codex review invocations are now bounded by a watchdog (`MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS`, default 900s, `0` disables): the child is killed with SIGALRM on timeout and the failure surfaces through the existing `REVIEW_INCOMPLETE`/fallback paths, so a hung or silently dying codex can never block `mra review` forever (#18). Codex also gets `/dev/null` stdin — it no longer blocks reading "additional input" from an inherited pipe that never closes.
- Codex review auth file now lives for the whole codex invocation instead of being deleted after a fixed 1s TTL: the codex CLI re-reads `auth.json` on stream reconnects, so the early delete turned any transient relay drop into a guaranteed 401 → `REVIEW_INCOMPLETE` (#17). `MRA_CODEX_AUTH_FILE_TTL_SECONDS` is now opt-in for a hard deletion deadline, and the TTL timer is killed (not waited on) when codex exits, so a large TTL can no longer block the review after the child dies.

## [3.0.0] - 2026-07-14

### Changed
- `mra scan` is rewritten as a single Python walker (`scanners/walk.py`): one pruned `os.walk` per project replaces the five separate `find`-based scanners, ~38× faster on a 36-project workspace (~9.5s → ~0.25s) while emitting the identical relationship records. Intentional divergences from the old scanners (all documented in `scanners/README.md`): `node_modules`/`vendor` are pruned (dependency-internal config is noise), host matching is deterministic longest-match (the old bash used nondeterministic hash order), and hidden dirs are excluded from known-project matching. Custom `.collab/scanners/*.sh` still run as subprocesses.
- Review subsystem and PKB internals split into focused modules for maintainability (behaviour-preserving): `lib/review.sh` (1205→413) → `review-json/strategy/pr-discussion/post`; `lib/review-debate.sh` (912→473) → `review-debate-agents`; `lib/pkb.sh` (1133→249) → `pkb-cache/query/prompts`.
- `mra prd-scaffold` now adopts a pre-existing planned repo after a per-repo `[y/N]` confirm (clone + register, seed only if empty) instead of aborting. An existing repo never reaches `gh repo create`.

### Breaking
- **BREAKING** lint profile `legacy` renamed to `ts-strict`; update any `.collab/lint-profile.json` using `{"profile":"legacy"}` to `{"profile":"ts-strict"}`.
- **BREAKING** `mra scan` now requires `python3` (the built-in scanners run via `scanners/walk.py`). `python3` was already used by the previous `shared-packages` scanner; scan now fails fast with a clear error if it is missing.

### Added
- Codex review provider now supports **debate** and **personas**, closing the capability gap with Claude (Codex was previously single-pass only). Codex debate is a two-pass analysis→adversarial-verify pipeline (pass 2 adjudicates; a finding survives only if raised in pass 1 and re-affirmed in pass 2); a pass with no completion sentinel gates to `REVIEW_INCOMPLETE`, never a false-green approve. Codex personas run each persona as one Codex pass.
- Codex review protocol provider: `mra review` defaults to Codex (analysis-only, SHA-bound, sanitized snapshot, transient auth, secret redaction) while Claude remains available as an explicit provider or fallback.
- Single-pass review completeness sentinel: `light`/`standard` reviews must end with the `===MRA-REVIEW-COMPLETE: <verdict>===` sentinel; a missing/empty/unparseable response is reported as `REVIEW_INCOMPLETE` and never posted as an approval (closing a false-green surface under the approve-if-no-high policy).
- `scanners/README.md` documents the custom-scanner contract (a `.sh` under `<workspace>/.collab/scanners/` taking `<workspace>` as `$1` and emitting JSONL relationship records).
- `scripts/stats.sh` prints the current CLI-command and test-suite counts so the README badge line can be regenerated instead of hand-maintained.
- `mra prd --new <name>` — greenfield interactive planner: brainstorms a brand-new project's architecture from scratch, proposes a repo split + stack, and writes a PRD + specs + task plan + a scaffold plan. Creates nothing.
- `mra prd-scaffold --req <ID> [--confirm]` — operator-run, **TTY-gated** apply that `gh repo create`s the planned repos (per-repo `GH_TOKEN` via `ghAccounts`, immutable ledger, atomic additive dep-graph registration — never `mra scan`), seeds each with an empty commit, and registers them into the workspace. A planned repo that already exists on GitHub triggers a per-repo `[y/N]` confirm — **y** adopts it (clone + register, seed only if empty); **N** aborts loud.
- `mra prd <projects…>` — interactive cross-repo PRD/spec planner (FE/BE/data brainstorm → HTML PRD + per-repo specs + task plan under `.collab/`); the upstream of `mra dev`. It opens **no** issues.
- `mra prd-issues --req <ID> [--confirm]` — operator-run, **TTY-gated** apply step that opens dependency-ordered GitHub issues (two-pass create + `Depends on` links, per-repo account pinning via the new `ghAccounts` config key, immutable resume ledger). A non-TTY caller never creates. `mra doctor` warns if a tool allowlist could bypass the gate.
- `mra dev <project> "<task>"` — deterministic, fully-headless implement→review→fix→PR loop. Forces the debate+verifier review as the gate; transports the verdict via `$MRA_REVIEW_RESULT_FILE` (exit code is never trusted); three-valued APPROVED/CHANGES_REQUESTED/REVIEW_INCOMPLETE switch bounded by round/retry/global caps + a no-progress fingerprint. Default posts a COMMENT review (binding GitHub APPROVE is opt-in via `--auto-approve`). Env knobs: `MRA_DEV_IMPLEMENT_MAX_TURNS`, `MRA_DEV_FIX_MAX_TURNS`, `MRA_DEV_MAX_REVIEWS`, `MRA_DEV_ALLOWED_TOOLS`, `MRA_DEV_CLAUDE_BIN`. Cost accounting deferred.
- feat(launch): load each project's CLAUDE.md/AGENTS.md/.claude/rules natively
  (`mra config project-memory on|off`, default on); interactive launch now scopes
  settings to `user,project` to avoid cross-project CLAUDE.local.md leakage.

### Fixed
- `log_error` now writes to stderr; error messages from functions that return
  values via stdout (e.g. `resolve_project_dir`) were silently swallowed by
  command substitution.
- Default `mra sync` pulls with `--ff-only`: a diverged default branch now
  fails loudly instead of silently creating a merge commit (behaviour
  previously depended on the user's `pull.rebase` config).
- Rollback is fail-safe: a failed stash aborts before the destructive
  `git reset --hard`, and `mra rollback --all` finishes the whole batch,
  names the failed projects, and exits non-zero instead of stopping silently
  at the first failure.
- Repo list in `mra init` interactive setup is now actually sorted by name
  (the previous jq filter errored into a silenced fallback).
- `mra config output-language` accepts values containing quotes, and config
  setters clean up their temp file when jq rejects a value.
- PKB age calculation: timestamps are parsed as UTC (previously off by the
  local timezone offset on macOS) with a GNU `date` fallback so PKB freshness
  works on Linux.

### Security
- Every user-facing `<project>` argument (`review`, `plan`, `analyze`,
  `test-audit`, `eval-review`, `rollback`, and the default project-load
  command) is now validated through `resolve_project_dir` — lexical
  allowlist + realpath containment — closing path-traversal and
  symlink-escape gaps (TM-001).
- The MCP server enforces each tool's `inputSchema` server-side
  (required/type/pattern/enum/maxLength) before arguments reach
  `bin/mra.sh`; previously a non-compliant client could bypass the declared
  pattern constraints. `mra_ask` questions are capped at 4096 characters.
- `npm audit fix` for transitive `fast-uri` and `path-to-regexp` advisories
  in the MCP server's dependency tree.

## [2.3.0] - 2026-06-12

### Added
- **Branch-aware sync & review suite** for working across many repos on feature branches:
  - `mra branch status [--all] [--fetch] [--json]` — cross-repo branch overview; `--json`
    emits a machine-readable array of every repo's state.
  - `mra branch new|switch|pr|merge [repos…]` — cross-repo branch lifecycle, with an
    optional `[repos…]` subset; `branch merge` gates on mergeable + CI and supports
    `--wait-ci [--ci-timeout <sec>]` to poll CI before merging.
  - `mra sync [--safe|--push|--review] [--dry-run] [--json]` — branch-aware sync; `--json`
    emits per-repo `{repo, action, ok}` results for the sync/push modes.
  - `mra review <repo> [--working|--range|--head|--pr] [--personas|--strategy …]` —
    code review of working-tree changes, ranges, or PRs.
- **Multi-model planning council** — `mra plan <project> "<task>" [--dual]`. With `--dual`,
  each persona runs on both `claude` and `codex` and the synthesizer marks cross-model
  agreement vs. disagreement. New `lib/model-provider.sh` provider abstraction.
- Standard open-source project files: `CONTRIBUTING.md`, `SECURITY.md`,
  `CODE_OF_CONDUCT.md`, and this changelog.

### Changed
- Internal/company-specific references in shipped agents, scanners, examples, and configs
  were genericized (neutral placeholders such as `your-org` / `@scope/`), and the
  `shared-packages` scanner now detects any private/scoped dependency rather than a
  hard-coded org.

### Security
- Removed confidential design documents that did not belong to this tool from the
  repository **and its git history**.

[Unreleased]: https://github.com/hanfour/multi-repo-agent/compare/v3.4.1...HEAD
[3.4.1]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.4.1
[3.4.0]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.4.0
[3.3.0]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.3.0
[3.2.0]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.2.0
[3.1.1]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.1.1
[3.1.0]: https://github.com/hanfour/multi-repo-agent/releases/tag/v3.1.0
[2.3.0]: https://github.com/hanfour/multi-repo-agent/commits/main
