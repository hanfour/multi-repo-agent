# Change knowledge: why the code is the way it is, answerable later

## Goal

A developer, a reviewing agent or a user who asks about a project's code gets an answer like one from a senior engineer on that project: what the code does now, why it was written that way, and where that is written down. Correct for the code at a named commit. When the reason was never written down, or could not be read, the answer says exactly that instead of guessing.

## The premise

A first draft generated a "what and why" summary per pull request at review time and answered from those summaries. Review showed why that cannot be trusted: a summary can cite real sources and still say the opposite of them; a PR body can describe a first version that was later rewritten; a reason given for a change that was later reverted, redone or reformatted is not the reason for the code today; and a file touched most recently is often not where the reason lives.

A senior engineer answers "why is this like this" differently: read the code, `git blame` the lines in question, open the pull request that produced them, read what its author and reviewers wrote. This design does that. **Store the evidence, not conclusions; find the change from the current code; quote the evidence when answering.**

## What exists today (corrected)

- The gateway's protocol request already carries the full PR body; the CLI scope formatter cuts it at 4,000 characters. General discussion is cut to the last 40 entries of 240 characters; mra's own prior findings and the replies to them are read in full and adjudicated at the next review (`lib/review.sh`, `lib/review-pr-threads.sh`). Linked issues and commit messages are not fetched.
- Protocol artifacts are temporary; the review stays on GitHub; `scripts/review-feedback.sh` keeps bot bodies and human replies for the scorecard. Nothing keeps a per-PR evidence snapshot or an index from code to PR.
- Discussion fetching does not merge pages (`gh api --paginate` output is parsed as one document in PMK `adapters/github.ts`), so later pages can be lost silently; a failed fetch reads as an empty discussion.
- `mra ask` asks the model for file and line citations and prints its answer unchecked; the gateway's grounding check keeps evidence ids internal.
- Atoms have a scope, a date and a Slack source, but no commit or file anchor.

## 1. Evidence store (deterministic, no model)

Per project, outside every repository:

```
~/.mra/knowledge/<project>/prs/<number>/evidence.json   the snapshot
~/.mra/knowledge/<project>/prs/<number>/raw/            original texts, one file per source
~/.mra/knowledge/<project>/commits.jsonl                 commit sha -> PR number (for blame lookups)
~/.mra/knowledge/<project>/cursor.json                   sync state
```

`evidence.json` holds, each source with its URL, author, timestamps, a content hash and a **status** (`complete`, `partial` with what is missing, `unavailable` with the error, `not-linked`):

- PR: title, body, author, state, base and head SHAs, merge commit SHA and method (merge, squash, rebase), merged-at, labels.
- Commits in the PR: full SHA, author, message (subject and body).
- Linked issues: issues referenced in the body or in commit messages (`#n`, `owner/repo#n`, closing keywords), fetched with their body; cross-repository and inaccessible links recorded as such.
- Discussion: every issue comment, review and review comment, all pages merged, each with author, created and edited times, reply-to, and `origin` (see Origins below).
- Relations: `reverts` (from `This reverts commit <sha>` and revert PR titles), `revertedBy`, and the base branch at merge.
- Files and hunk headers (function and symbol context) from the merged patch.

Written at three moments by `mra knowledge capture <project> <pr>`: after a review (the PR is open; snapshot is marked `open`), at merge (re-captured in full, so edits and later replies are kept), and on demand when an answer needs a PR that has no snapshot. Capture is idempotent: an unchanged content hash rewrites nothing. A capture that fails part-way writes what it read with each failed source marked `unavailable`.

The gateway captures for the protocol path (it holds GitHub credentials; the review stage keeps running without them) and passes the snapshot path in the request; `mra review --pr` captures with its own `gh`. GitHub reads use REST only, with an explicitly chosen token, and report per repository whether listing and reading worked.

## 2. Sync

`mra knowledge sync [<project>...]` runs on its own schedule (not tied to whether a PKB needs a rebuild) over the projects listed in the workspace's repo list. Per project: list PRs updated since the cursor (merged and closed), capture merged ones, mark closed-unmerged snapshots `closed`, and add each merged PR's commits (and the squash or merge commit) to `commits.jsonl`. The cursor is a timestamp with overlap, advanced only past PRs whose capture completed; failures go to a retry list. `--since <date>` backfills.

## 3. Answering: from the code to the evidence

`mra why <project> <path>[:<start>-<end>] [--ref <sha>] [--json]`, also an MCP tool:

1. Resolve the ref to a full SHA (the project's default branch unless given) and read the lines.
2. `git blame` the lines at that SHA, ignoring whitespace-only changes, and follow moves; for each distinct commit, map it to its PR through `commits.jsonl`, falling back to GitHub's commit-to-pulls endpoint, then capture the PR if there is no snapshot.
3. For each PR, return the evidence relevant to those lines: the PR body and linked issues, commit messages, and the discussion on those files, each with its status, plus `reverts`/`revertedBy`.
4. Output facts only: which PR produced which lines, when, and what its sources say, quoted with permalinks built by the program. No model call.

Questions in natural language (`mra ask`, the gateway) add a locating step before it: the model finds the files and lines that implement the behaviour asked about (as `mra ask` does today), then calls `mra why` on them, then writes the answer under these rules, checked by a validator:

- What the code does now is answered from the code at the named SHA, with `file:line` at that SHA.
- A reason is stated only as a quote or close paraphrase of a source, attributed: "the author wrote in PR #x: …", "the issue it closes says …". The validator rejects a reason sentence whose cited source does not contain the quoted text, and a reason attributed to a source whose `origin` is `mra` (machine output never proves a reason).
- A proposal in discussion is reported as a proposal ("X suggested …"), not as a decision, unless the merged change shows it was done.
- If the lines come from a PR whose sources were read completely and give no reason: "PR #x does not say why." If sources are `partial` or `unavailable`: say which and that the reason may be there. If no PR could be found for the lines: "I could not find the change that introduced this", never "no reason was recorded".
- Every answer names the ref it is about. Citations (PR, comment, commit permalinks, `file:line`) are generated from the evidence the validator accepted, not written by the model.

The gateway adds `why-evidence` as a source kind with its own budget, separate from code excerpts, so history never crowds out the code that answers "what does it do now".

## 4. Development and review use it

- `mra why` is an MCP tool and a CLI command, listed in the instructions `mra dev` gives the coding agent: before changing lines, look up why they are the way they are.
- A review adds, for the lines a PR modifies or deletes, the PRs that produced them and their stated reasons (from `mra why`, bounded by a size budget), so it can say "this undoes the fix from PR #x, whose author wrote …".

## 5. Evaluation (gate for rollout)

On two pilot projects, with questions written by the people who ask them, in Traditional Chinese, without PR numbers or file names: behaviour questions ("為什麼 … 會 …"), history questions, and questions whose reason was never written. Someone who knows each project labels, for a fixed SHA, the current behaviour, the written reason with its source, or "not written". The set includes changes with outdated PR bodies, force pushes, squash merges, stacked PRs, a revert and re-implementation, a later correction in discussion, and a missing discussion page.

Scored separately: locating recall (found the right lines), attribution (right PR), quote fidelity (the quote supports the sentence), current behaviour correct, reason applicable to the code now, and confident wording when wrong. Rollout needs zero confidently-wrong reasons and stated thresholds on the rest, on a held-out set re-run monthly.

## First version: the contract

Review of the design showed which parts carry the goal and which can wait. The first version keeps a whole path working for two pilot projects and leaves the rest out.

**Kept (the goal depends on them):**

- **One SHA per answer.** The ref is resolved to a full SHA first; locating, reading, blame and every `file:line` use that SHA.
- **Per-source status.** Every source is `complete`, `partial` (what is missing), `unavailable` (the error) or, for issues, `mentioned-in-text` with the search scope. A negative answer names what was read: "the PR body, discussion and issues mentioned in them that were read do not explain this", never "no reason was recorded". Evidence the answer budget dropped counts as not read.
- **Attribution is assembled by the program.** The answer carries structured items (`sourceId`, snapshot hash, quote with its position and the surrounding paragraph, author, origin) and the program writes the attribution sentence and the permalink. The model may explain what the quoted text says, in a separate part of the answer, but never paraphrases a reason as fact. "What the source says was intended" and "what the code at this SHA does" are printed as two separate parts; nothing joins them with "therefore" unless the code shows the stated change.
- **Origins, by content, not by account, for the whole text.** mra often posts under a person's own account (a solo repository, or a gateway whose review identity is the person who opens the PRs), so the account cannot tell mra's text from that person's. Every text mra or the gateway posts carries a marker instead, and the marker decides. Origin belongs to a whole text (a PR body, a review, a review comment, an issue comment, a commit message), never to part of one: a text with a machine marker anywhere in it, in a blockquote, in a code fence or under any heading, is never quoted, and neither are the paragraphs a person wrote around the pasted part.
  Why not per paragraph: an earlier design decided origin per paragraph, with marked headings scoping sections, the first and last paragraph standing for the whole, and blockquotes set aside. Two independent reviews reproduced machine text quoted as a person's reason through it: a heading with no blank line before it, nested heading levels, a blockquote's lazy continuation line, a summary pasted in a code fence, a finding from before hidden markers whose later paragraphs were unmarked, and a commit message printed whole. Where pasted machine text starts and stops cannot be read reliably from Markdown, and quoting machine text as a person's is the one error this must not make; leaving a person's text unquoted is acceptable. Paragraphs are still used to pick what to show from a text that is quoted, never to decide origin.
  - Markers are matched on the text with zero-width characters (U+200B to U+200D, U+2060, U+FEFF) removed and `&nbsp;`, `&#160;` and U+00A0 read as spaces.
  - A hidden marker anywhere (`<!-- mra:<kind> -->`, `<!-- mra-prd ... -->`, `<!-- pmk-review-run: <id> -->`, with any white space or line breaks after `<!--`) makes the text `mra` from any account: only machines write them, and GitHub does not render them, so nobody copies one by hand.
  - A visible structural marker (the review summary heading, the heading of the comment listing findings GitHub refused inline, the "Generated by multi-repo-agent" footer, the gateway's `MRA artifact:` line and "PMK approval for MRA artifact" body, the `mra dev` pull request footer, the gateway's bug-report issue headings and draft-fix sentence) makes the text `mra` from the account mra posts as, from a bot, from no author, or when that account could not be determined. A heading marker counts in any case and spacing, split over lines or not. Copied from the rendered page a marker loses its `#`s, its hidden comment and its link, so a line that reads as one of the fixed headings or as the footer's text ("Generated by multi-repo-agent"), ignoring leading `#`s and `>`s, emphasis, surrounding space and case, is a structural marker too; the headings come from one list in `lib/why-evidence.sh`. From a person on another account, or in a commit a person committed, it is `mixed`: they pasted machine text. A `mixed` text is not quoted; it is named with its author and permalink ("1 text by @bob contains machine-written text and is not quoted: <link>") so the reader can open it.
  - A marker a person could also type (a finding's severity prefix on any line, after indentation, list markers and blockquote markers, as `_review_findings_markdown` lists findings: `- **[HIGH]** \`src/a.js:12\` — ...`; the gateway's fixed phrase `[HIGH] issue (blocking):` anywhere in a line, a severity, one word and `(blocking)` or `(non-blocking)` and a colon, as it lists the findings it could not post inline after each one's location: ``- `src/a.js:12` [HIGH] issue (blocking): ...``, backticks or not; `REVIEW_INCOMPLETE`) makes the text `mra` from the account mra posts as or a bot. From another account a severity prefix makes it `unknown`, and `REVIEW_INCOMPLETE` marks nothing. Where the account cannot be known (a commit git names no GitHub account for) both make it `unknown`. The launch orchestrator's `Cross-Project Impact` heading is a fixed heading like the review summary's: its body rendered and copied whole keeps only that text, so it marks the text from any account (`mixed` from a person on another account), a person's own such heading included.
  - With no marker: `unknown` when the account mra posts as could not be determined, or for a text with no author. `bot`: an account GitHub marks as a bot, a login ending in `[bot]`, or a commit whose author or committer is named `...[bot]` or has a bot's noreply email (`...[bot]@users.noreply.github.com`). `human`: everything else, including unmarked text from the account mra posts as, which is that account owner's own statement and is attributed to its login.
  Only `human` texts support a reason, quoted by paragraph; a blockquoted paragraph in one, with the plain lines that continue it, is someone else's words and is not shown. As in CommonMark, a heading, fence, list item, rule or blank line ends the blockquote, so a person's heading and reason right after a quote are shown; and a plain line continues it only while a paragraph in it is open, so a line after a blank quoted line (`>` alone), after a fence closed inside the quote, or after a Setext underline (`> ===` or `> ---` under a quoted paragraph line, which makes that line a heading and closes the paragraph) is the person's own paragraph. `mra`, `bot` and `unknown` are counted as unverified, in `mra why`'s text output as in the review's history section, `mixed` texts are listed with their links, and a commit message that is not `human` is not printed. A proposal is reported as "X suggested", never as "the team decided".
  Each place mra writes to GitHub is listed by a test (`tests/test_why.sh`), so a new one fails until it carries a recognised marker. `mra_pr_create` appends `<!-- mra:pr -->` to any body it posts that has no mra marker, and `mra branch pr` builds the body gh's `--fill` would write and marks it `<!-- mra:pr-fill -->`.
  Commit messages are classified by the same whole-text rule, a blamed commit with no PR included, and a commit is `human` only when that is known:
  - mra starts every agent that can commit (the `mra dev` agent, the launch orchestrator and the sub-agents it starts, `mra ask`, and every run through `claude_invoke`, the PKB builders and the test audit, whose Write and Edit are blocked but whose Bash settings may allow) with `GIT_AUTHOR_NAME` and `GIT_COMMITTER_NAME` set to `mra-dev` and `GIT_AUTHOR_EMAIL` and `GIT_COMMITTER_EMAIL` set to `mra-dev@users.noreply.github.com` in its environment (`mra_as_agent`, `lib/agent-identity.sh`), and makes its own commits (the PRD scaffold's) the same way. mra-dev is the author as well as the committer. A person who rebases, amends or cherry-picks an agent's commit locally becomes its committer, and git keeps the author; with only the committer set, the rewritten commit read as the person's. An independent review reproduced that. The cost, accepted: on GitHub these commits show mra-dev as their author, not the person who ran the agent. Nothing depends on the agent following an instruction, and no commit is rewritten.
  - A commit whose author or committer email is a machine identity (mra-dev, or the gateway's automated-repair committer `pmk-bot@users.noreply.github.com`) is `mra`, whoever holds the other role: read from GitHub's commit payload (`commit.author.email`, `commit.committer.email`) for a PR's commits, and from git (`%ae`, `%ce`) for a blamed commit. A commit mra-dev authored and a person committed is what a local rebase leaves; it is `mra` whichever PRs carry it.
  - A commit by GitHub's web-flow committer (`noreply@github.com`: a squash or rebase merged in the browser) carries text GitHub assembled: the PR's title and body, or the squashed PR's commit messages. It is `mra` or `bot` when its PRs are, and otherwise `unknown`, never `human`: the PR it was squashed from need not be among the PRs looked up (a person's release PR can carry it next to the commit asked about), so nothing shows a person wrote every message in it. The PR's own body is quoted instead. (Two earlier rules decided it from the PRs found: first their bodies, then also their commit lists. Independent reviews reproduced an mra-dev commit's message quoted as a person's through each, the second by asking about a neighbouring commit of the release PR.)
  - A commit the person committed that belongs to any machine-written PR (its body is `mra` or `mixed`: an `mra dev` PR, the orchestrator's `<!-- mra:pr -->`, any marker) is `unknown`, whatever other PRs it also belongs to: before mra's agents committed as mra-dev their commits carried the person's committer, so it may be the agent's, and a person's integration or release PR that later carries it does not show a person wrote its message. This is the conservative treatment of old orchestrator and agent commits. (An earlier rule required every PR to be machine-written and kept a commit also linked to a person's PR `human`; an independent review reproduced an old agent commit quoted as a person's through it.) It is `mra` when every PR is an `mra dev` PR none of whose commits names mra-dev as author or committer. A blamed commit belongs to the PRs GitHub links it to; when that lookup did not answer the commit keeps the label its author and committer give it. Any other commit belongs to the PRs that list it.
  - A blamed commit is read from git, which names no GitHub account: its author's display name is kept as `authorName` and is never compared with the account mra posts as. A commit with no PR is `bot` when a bot authored or committed it, and `human` only when its message carries no marker; a commit message that is printed is printed by its quotable paragraphs only, and its subject only when its first paragraph is one.
  - A `Co-Authored-By` trailer is not a marker: a person who commits in an interactive session with an assistant is still the author of the reason.
  - Evidence snapshots carry each commit's `authorEmail` and `committerEmail` from schema 4; a snapshot of an earlier schema is a cache miss and is captured again (schema 3 has no `authorEmail`, schema 2 no `committerEmail`).
  Known limits. Markers are matched as mra and the gateway write them and as copying the rendered page leaves them; text edited by hand to hide a marker is not recognised, and the rules stop there rather than chase each edit:
  - Full-width letters (`ＭＲＡ`) and other look-alike characters, HTML entities other than the non-breaking space (`&#77;RA`), and invisible characters other than those listed above (a soft hyphen, bidirectional marks).
  - A copied heading split over two lines with no `#` left (`MRA Code Review` then `Summary`), or sharing its line with other text (`Pasted: MRA Code Review Summary`).
  - A severity prefix in another case (`[high]`) or with other decoration around it.
  - Machine text with every marker removed, such as a finding's text pasted without its severity prefix: nothing in it says a machine wrote it.
  - A person's paragraph right after a blockquote that Markdown ends in a way the lines here do not follow (a `> --` underline of one or two dashes, an indented code block inside the quote) is taken as part of the quote and not quoted. This only leaves a person's text out; it never quotes machine text.
  The other way, a person's own heading that starts like a fixed one (`## Automated repair notes`) marks their text, and it is not quoted: the error this accepts.
  Re-publication boundary. A text belongs to whoever published it. When a person copies text mra produced from the rendered page, where its hidden marker is gone, into their own PR body or comment, does not blockquote it, and no visible marker survives the copy, the text is that person's statement: "@bob wrote in the PR body" is literally true, because bob published those words under his name as his account of the change. This is a stated boundary, not a known limit to fix. Nothing in such a text says where its words came from, and treating every unmarked text as possibly copied would leave nothing a person wrote quotable. Example: `mra branch pr` builds a body from the branch's commit messages and marks it `<!-- mra:pr-fill -->`; a person who copies that body as rendered into the description of their own PR has written that description, and it is quoted as theirs. The boundary covers only what a person re-publishes. Text mra itself posts is never quoted: it carries its marker, a copy that keeps a visible marker is still `mixed`, and a blockquoted copy is someone else's words and is not shown.
  The same holds for two other acts by the person: a commit they make themselves that keeps an agent commit's message (an interactive `squash` or `fixup` the person runs, which gives the result their own author and committer), and a comment an agent posts under their account during an interactive session the person is driving (`mra ask --interactive`, `mra launch`), where the person directs what is published. Agent commits mra starts are told apart by identity instead (author and committer mra-dev), which a rebase, cherry-pick or amend keeps.
- **Candidates, not a single cause.** Blame (normal and whitespace-ignoring, both shown when they differ) yields candidate commits; each is mapped to zero or more PRs with the relation `introduced`, `integrated` (a squash of several, a merge with conflict resolution) or `ported` (cherry-pick). A commit with no PR is still returned with its message and diff ("commit found, no PR"). Of a PR, only the messages of the candidate commits are quoted: another commit the PR lists may belong to PRs that were never looked up (an older agent commit merged into a person's release PR from its own mra dev PR), so its origin is not known. An independent review reproduced such a neighbour's machine reason quoted as a person's. Generated and vendored files are labelled as such and not attributed. When the candidates cannot be narrowed, the answer lists them and does not name one cause.
- **Removed behaviour.** When the behaviour asked about comes from something deleted, blame of the current lines cannot find it; `git log -S/-G` over the located area is tried, and otherwise the answer says the cause was not located.
- **Locating must show its path.** The locating step returns the ranges and how the question's condition reaches them (entry point, branch, setting). If it cannot, or the search went beyond its bounds, the answer keeps only the confirmed behaviour and stops before history.
- **Review uses the old side.** For lines a PR modifies or deletes, the review queries with the diff's old-side SHA, path and line numbers; added lines have no history.
- **Development can call it.** `mra why` is added to `mra dev`'s allowed tools, and the agent's instructions say when to call it; a failed lookup is reported, not skipped.
- **Captured on demand, re-validated.** Evidence is captured when a lookup needs a PR, re-captured when its snapshot is `open`, `partial`, or older than the PR's `updated_at`, and stored with `capturedAt` and content hashes. Review comments keep `commit_id`, `original_commit_id`, line, side and `diff_hunk`.
- **Evaluation with coverage.** The gate includes the answer rate on questions whose reason is written, so refusing everything fails.

**Left out of the first version:** six-month backfill of every project (pilot projects capture on demand; backfill is a later step with a request budget estimated per repo first); a prebuilt `commits.jsonl` (commit-to-PR lookups are cached as they happen); an automatic revert graph and merge-method inference beyond what the API states; free paraphrase of reasons; automatic "adopted decision" judgement; an MCP server (the CLI first, which `mra dev` and review call).

## Rollout

1. First version for two pilot projects: on-demand capture, `mra why` (CLI), its use in `mra dev` and review, `mra ask` and the gateway with program-assembled citations.
2. The evaluation on those projects, with questions from the people who ask them; fix what it shows.
3. Sync and backfill, after a per-repo request budget estimate.
4. All projects.

## Open choices

- Backfill window (six months by default; capture costs GitHub API calls only, no model).
- Whether a review should also print "what this PR does, as I read it" for the author to correct. Not needed by this design; off.
- Pull requests opened by the launch orchestrator before it carried `<!-- mra:pr -->` are recognised only when they kept the optional `Cross-Project Impact` heading.

## Not in this design

Pre-generated per-PR summaries (may be added later as a cache, regenerated from evidence, never as the source of truth); anchoring atoms to code; changing how the PKB is built.
