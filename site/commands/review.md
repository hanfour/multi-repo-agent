# mra review

Context-aware code review that auto-selects strategy based on diff size.

## Strategies

| Strategy | When | How |
|----------|------|-----|
| **Light** | < 50 lines, ≤ 3 files | Single pass, 2 turns (~15s) |
| **Standard** | < 300 lines | Single pass, 3 turns (~30s) |
| **Debate** | Large diffs or API changes | 2 analysts + mailbox voting (~3 min) |

```bash
mra review my-api                     # Codex by default
mra review my-api --pr 123            # post inline comments
mra review my-api --provider claude --strategy debate   # force Claude debate mode
mra review my-api --base development  # compare against a specific branch
```

## Providers

Review defaults to Codex. Admins can switch the default:

```bash
mra config review.providerMode codex
mra config review.providerMode claude
mra config review.providerMode fallback
mra config review.providerMode dual
```

CLI `--provider` overrides are blocked unless `review.allowUserOverride` is enabled or `MRA_REVIEW_ADMIN_OVERRIDE=1` is set. `fallback` tries primary then secondary; `dual` runs both providers and merges their standard single-pass findings. In this phase Codex uses single-pass review; debate and personas remain Claude-only.

New installations use Codex plus the standard strategy. Unversioned legacy
configs preserve Claude behavior until explicitly migrated. Codex runs from a
trusted MRA cwd against a sanitized read-only snapshot; repository AGENTS,
Claude rules, and skills are supplied only as untrusted review context.

For machine integrations, use `mra integration describe|doctor|review`. Protocol
v1 is analysis-only, emits a SHA-bound JSON artifact, and never receives GitHub
credentials or approval intent.
Protocol v1 advertises only Codex because it is the provider with enforced
sanitized execution. Claude, fallback, and dual remain available for ordinary
reviews, but their output is not approval-eligible evidence.

### Time budget

Each Codex attempt has a time budget. At the bound the attempt and every
process it started are killed.

| Setting | Default | Effect |
|---------|---------|--------|
| `MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS` | unset | A fixed budget in seconds. `0` disables the watchdog. |
| `MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS` | `2700` | The cap on the scaled budget. |
| `MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS` | `120` | How recent an attempt's last output must be for it to count as still working. Never more than a quarter of the attempt's budget. |
| `MRA_REVIEW_RUN_MIN_CALL_SECONDS` | `30` | `mra integration review` only: the least time left of the run for another Codex call to be started. |

With no fixed budget, the budget scales with the diff under review: 900
seconds, plus 0.6 seconds for each changed line (added plus deleted) beyond
500, up to the cap. A 2000-line diff gets 1800 seconds and the budget reaches
the cap at 3500 lines. Lines of generated files that the prompt summarises
are not counted. A scaled budget is logged once per provider call. These
numbers are provisional: they rest on one large calibration review (about 2000
changed lines, finished in 860 and 1116 seconds) and on the durations of 509
recorded reviews, of which the slowest took 899.9 seconds.

What happens at the bound depends on whether the provider was still working:

- It wrote output within the activity window. The review is **out of time**.
  The attempt is not retried, because the same budget would end the same way,
  and the error names the budget, the changed-line count and the two settings
  that raise it.
- It wrote nothing in that window. The attempt **hung**. It is retried once.

Output means work: Codex's events for the turn and for the commands and
messages in it. A provider Codex cannot reach reports only `Reconnecting...`
until the watchdog stops it, and that is a hang, not work.

The window is `MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS`, and never more
than a quarter of the attempt's budget, so what a provider printed as it
started does not count at the end of a short budget. Recent output is a
heuristic for progress, and it misreads two cases:

- A provider that prints and then hangs inside the window is read as out of
  time. It is not retried, when a retry might have worked.
- A provider that works for longer than the window without printing, such as
  one long tool run, is read as hung. It is retried once, and the retry may
  take as long.

A review that ends either way is `REVIEW_INCOMPLETE`, never an approval.

Every Codex call of a review gets this budget for itself: the review pass, the
adversarial pass over its findings (`MRA_REVIEW_REFUTE`), exec-verify, each
debate pass and each persona. `mra review`, `mra dev` and `mra sync` put no
limit on the calls together, so a review whose calls each fit their budget
completes however long they take in all.

#### One deadline for an `mra integration review` run

`mra integration review` tells its caller how long a run may take
(`limits.reviewMaxRunSeconds` in `mra integration describe --json`), so it is
the one path that holds a run to a deadline. The deadline is set once the diff
has been sized: this review's attempt budget for each model call a review
makes, which is two (the review pass and the adversarial pass) or three with
`MRA_REVIEW_EXEC_VERIFY=1`, plus 300 seconds. A small review has
2 x 900 + 300 = 2100 seconds, a 2000-line one 3900. A review whose calls each
fit their budget therefore always fits the deadline. A hang's one retry is
paid for out of the same time.

- A call gets its budget, or what is left of the run when that is less. A
  retry after a hang also gets only what is left.
- A call is not started with less than `MRA_REVIEW_RUN_MIN_CALL_SECONDS` left.
- A failed attempt is not retried when the wait before the retry would leave
  less than that. mra does not wait past the deadline. The failure is reported
  as what it was: a hang stays a hang.
- A review pass that the deadline stops, or that could not start, is out of
  time, as above. The error names the run's time limit, the changed-line count
  and the settings that raise it, which are the same two as for the budget.
- When the deadline stops the adversarial pass, the review keeps its verdict
  and every finding, unrefuted. The log says so. The result artifact does
  not: it has the v1 fields only. That is what a failed adversarial pass has
  always done.

The 300 seconds are an allowance for preparing the snapshot, the diffs and the
context. They are part of the deadline and nothing enforces them separately:
preparation that takes longer leaves the Codex calls less time. What mra does
before the diff is sized and after the last call ends is local work outside
the deadline. There is no deadline when the watchdog is disabled.

For a caller of `mra integration review`:

- `mra integration describe --json` includes
  `"limits": {"reviewMaxRunSeconds": N}`: the deadline at the largest budget
  (the cap, or the fixed budget when one is set). With the defaults that is
  2 x 2700 + 300 = 5700, and 3 x 2700 + 300 = 8400 where the mra that answers
  has `MRA_REVIEW_EXEC_VERIFY=1`. It is `null` when the watchdog is disabled.
  Allow a margin on top for the local work outside the deadline.
- A review out of time has `errors[0].code` `"out_of_time"` with
  `retryable: false` and a `message` to show. mra decides this from its own
  record of the run and words the message from its own numbers, never from
  the provider's output, which contains the diff. A hang stays
  `"provider_unavailable"` with `retryable: true`.
- Any other failure is the reason Codex reported in its own `--json` events
  (`turn.failed`, or the last top-level `error` when the watchdog stopped it).
  What the model said and what its tools printed is in other events and is
  never read for this, so a diff that quotes an error cannot change the
  code. Each code has a fixed `message`:

  | Codex reported | `code` | `retryable` |
  |---|---|---|
  | its context window is full, or the input exceeds the maximum length | `input_too_large` | `false` |
  | 401 or 403, `Quota exceeded.`, or a relay account code | `provider_account` | `false` |
  | a 5xx status, high demand, a stream that disconnected, an exhausted 429 retry, or no network | `provider_unavailable` | `true` |
  | nothing before it exited (it did not start), or it stopped making progress | `provider_unavailable` | `true` |
  | anything else | `analysis_incomplete` | `true` |

  mra retries a call itself only for the provider errors in the third row.
  A Codex whose `exec --help` lists no `--json` runs as before and is
  classified from its stderr, which carries tool output too; mra warns once
  that the classification is degraded.
- The result artifact is unchanged: it validates against the v1 result
  schema, which allows no other field. `limits` is the one addition to the
  `describe` output, whose v1 schema allows additional fields.

## --personas (opt-in)

Swap the two generic debate agents for 5 named domain experts:

```bash
mra review my-api --personas
```

| Persona | Focus |
|---------|-------|
| `security-auditor` | Secrets, injection, auth (Troy Hunt) |
| `api-contract-guardian` | Cross-repo signature drift |
| `performance-hawk` | N+1, hot-path I/O, bundle bloat |
| `refactoring-sage` | Code smells, naming, cohesion (Fowler) |
| `test-architect` | Kent Beck 11 principles |

See [Personas](/features/personas) for the full design.

## History of the changed lines (opt-in)

With `MRA_REVIEW_WHY=1`, the review looks up why the lines the diff modifies
or deletes are the way they are, with `mra why`, before the model runs. Each
hunk's old-side lines are read at the commit the diff starts from (the merge
base for `base...head`, `A` for `A..B`, `HEAD` for `--working`), with the old
paths and line numbers. Added lines have no history and are not looked up; a
diff that only adds lines gets no section.

The prompt then carries a section titled "Why the lines this PR changes are
the way they are", grouped by pull request. Each PR appears once: its title
and permalink, the commits it holds that wrote the changed lines with their
relation (`introduced`, `integrated`), every file and line they cover in one
list, and up to `MRA_REVIEW_WHY_MAX_QUOTES` quotes, each with its permalink:

```
### PR #16 "Build reports from definitions" https://github.com/acme/app/pull/16
- commit d44c44a, introduced by this PR:
  - api/metric-store.ts: 132, 138, 142-143
  - web/metric-manager.tsx: 4; 6 ignoring whitespace
- @alice wrote in the PR body: "..." https://github.com/acme/app/pull/16
```

A commit with no PR, or whose PRs could not be looked up, heads its own
group with its subject. Failed lookups and ranges with nothing to group (a
generated file, lines a shallow clone cannot attribute) are listed by path
under "Other changed ranges". Only
text written by a person is quoted; text by mra, bots or unknown authors is
counted as unverified. Origin is decided for the whole text: a PR body,
review, comment or commit message with machine-written text anywhere in it,
blockquoted, fenced or not, is never quoted, not even the paragraphs around
the pasted part. When a person on another account than mra's pasted it, the
text is listed with its link ("1 text by @bob contains machine-written text
and is not quoted: ...") so you can open it. A text that is quoted is quoted
by paragraph, and a blockquoted paragraph in it is not shown; a heading or
list item right after the quote is the person's again. A commit subject is
shown only when the message's first paragraph is not a quote. A paragraph
that gives no reason is never a quote: one that is only a Markdown heading
(`## Why`, or a Setext `Why` underlined with `---` or `===`), a rule or a bare
list marker, or one with fewer than 6 letters or digits (`LGTM`). Quotes are
verbatim; nothing is paraphrased. What mra and a gateway posting for it write
to GitHub is recognised by its content, not its account. A hidden
`<!-- mra:<kind> -->` comment anywhere makes the text mra's. A visible
marker (the review summary heading, the "Generated by" footer and the others
listed in `lib/why-evidence.sh`, also as they read when copied from the
rendered page) makes it mra's from mra's account and
`mixed` from a person's; a finding's severity prefix, also in mra's own list
form `- **[HIGH]** ...`, makes it mra's from mra's account and unknown from
any other. A commit read from git names no GitHub account, so a marker a person
could type makes its message unknown, and a commit a bot authored or committed
is a bot's. So when mra posts under the same account that opens
the pull requests, that account's unmarked text, such as its PR bodies and
replies, is quoted as the person's. A commit message is a person's only when
that is known: mra's agents (including `mra ask` and every agent run that
could reach `git`) commit as `mra-dev`, author and committer, so a commit
authored or committed by `mra-dev` is mra's, even after a person rebased it
and became its committer, and so is one by the gateway's committer;
a commit message with machine-written text in it is never a person's; a commit squashed in GitHub's web interface takes its PR's origin and is
unknown when the PR cannot be read; a commit the person committed into PRs
that are all mra's is unknown, since older agent commits carried the person's
committer. Such commits head their group without their subject. A
`Co-Authored-By` trailer does not make a commit mra's. Text a person copies
from a rendered mra page into their own PR body or comment, unquoted and with
no visible marker left, is their statement and is quoted as theirs; text mra
posts itself is never quoted. Sources that are not
complete are named. The reviewer
is told to use it to judge whether the change undoes a deliberate earlier
decision, and not to report a finding only because history exists.

Everything the section takes from git or GitHub (paths, commit subjects, PR
titles, quotes, error texts) sits inside one fenced block whose fence is
longer than any run of backticks inside it, so no quoted text can end the
block or add a heading to the prompt; the text above the block says it is
data, not instructions. The fence is counted over the whole text, whatever
bytes it holds, and control characters other than tab and newline (NUL among
them) are replaced with U+FFFD before anything is written. A commit's lines
found only by the whitespace-ignoring blame are marked `ignoring whitespace`;
a commit found both ways names both, as in `src/fmt.js: 1; 2 ignoring
whitespace`.

A lookup that fails is named in the section, never dropped, and never fails
the review; so is a file whose diff header cannot be read. The history is cut
at `MRA_REVIEW_WHY_MAX_BYTES` bytes before it is fenced, and the section says
so. The ranges not looked up are listed after the history, not inside the
limit, so the cut never hides them; each list names at most 10 ranges and
then "and N more". Single-pass, debate and personas all receive it.

Ranges are looked up in rounds: every changed file's first range, in diff
order, then every file's second, and so on. A cap reached early still leaves
each file some history instead of spending it on many small ranges of one
file.

Within one review each commit's PR lookup, each PR's evidence and the account
mra posts as are read from GitHub once and reused for every range (a cache
in a temporary directory, removed when the section is built, and also when
the review is interrupted with INT or TERM). The lookups stop at
`MRA_REVIEW_WHY_MAX_REQUESTS` GitHub requests or `MRA_REVIEW_WHY_MAX_SECONDS`
seconds, whichever comes first. Both are hard caps: no request is sent past
the request limit, and a request still running at the time limit is stopped
(with `perl`, since macOS has no `timeout`). The range the budget ran out in
is listed as "stopped part-way", never shown as answered, and the ranges left
are listed as "not looked up: budget".

The integration review (`mra integration review`) holds no GitHub credential,
so there the section is built only from evidence an earlier `mra why` or
review captured under `~/.mra/knowledge/<project>/`, and says when evidence
was not available. A CLI review reads GitHub as `mra why` does.

To give that review the history, its caller captures it first, online and
outside the analysis:

```bash
mra why <project> --capture-diff <base>...<head> [--json]
```

This runs the lookups the section would run for that diff (the same ranges,
the same round-robin order, the same `MRA_REVIEW_WHY_MAX_RANGES`,
`MRA_REVIEW_WHY_MAX_REQUESTS` and `MRA_REVIEW_WHY_MAX_SECONDS` budgets and the
same per-run cache) and writes what it reads to the knowledge store as an
online `mra why` does. It prints no section. Give it the base and head the
review is asked for: the integration review diffs `<baseSha>...<headSha>`.
With `--json` it prints one object:

```json
{"schema":"io.mra.why-capture/v1","ranges":2,"lookedUp":2,"commits":3,"prs":2,"captured":2,"stopped":null,"errors":0}
```

| Field | Meaning |
|---|---|
| `ranges` | Ranges of the diff that modify or delete existing lines. |
| `lookedUp` | Ranges whose lookup ran, answered or failed. A range past `MRA_REVIEW_WHY_MAX_RANGES` or past a budget is not counted. |
| `commits` | Distinct commits that wrote those lines. |
| `prs` | Distinct pull requests linked to those commits. |
| `captured` | Of those, PRs whose evidence is now in the store with the PR itself read. |
| `stopped` | `null`, or `"budget-requests"` / `"budget-seconds"` when a budget ran out before every range was looked up. |
| `errors` | Ranges that failed or could not be read, plus commits whose PRs could not be looked up, plus PRs not captured. |

Without `--json` it prints the same counts as one line. It exits 0 once the
diff was read, even when lookups failed or a budget stopped it, and 1 for a
usage error, an unknown project, or a range that does not resolve to two
commits, or when the diff could not be read or the lookups could not run. The
budgets apply per capture as they do per review. `MRA_REVIEW_WHY_MAX_SECONDS`
(90 by default) bounds what is asked of GitHub: no request is sent after it,
and a request still running then is stopped. Local work (reading the diff,
`git blame`) is not bounded by it and can carry a lookup past the deadline,
so a caller that needs a hard limit on the whole command sets its own
timeout. `stopped` names a budget when a range was left unlooked-up for it
or a request was refused or stopped for it; a last lookup that finishes past
the deadline without sending a request then leaves `stopped` null.

| Variable | Default | Effect |
|---|---|---|
| `MRA_REVIEW_WHY` | unset | `1` adds the section. Unset, the prompt is unchanged. |
| `MRA_REVIEW_WHY_MAX_BYTES` | `12000` | Size limit of the history inside the section's data block. |
| `MRA_REVIEW_WHY_MAX_RANGES` | `20` | Ranges that need history of their own (a commit no earlier range named, or a failed lookup). Past it, a range whose commits were all read already is still looked up; the rest are listed as not looked up. |
| `MRA_REVIEW_WHY_MAX_QUOTES` | `3` | Quotes by people shown per PR. |
| `MRA_REVIEW_WHY_MAX_REQUESTS` | `100` | GitHub requests the lookups may send per review; ranges left when they are used up are listed as not looked up. |
| `MRA_REVIEW_WHY_MAX_SECONDS` | `90` | Seconds the lookups may take per review; ranges left when they are used up are listed as not looked up. |
| `MRA_WHY_OFFLINE` | unset | Set by the integration review. Any value makes `mra why` read only its store, never GitHub. |

## Read-only guarantee

All review agents run with `--disallowedTools "Write,Edit,NotebookEdit"`. They cannot modify files — only read and report.
