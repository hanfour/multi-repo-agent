<p align="center">
  <h1 align="center">multi-repo-agent (mra)</h1>
  <p align="center">
    <strong>AI-powered development across multiple repositories — from a single terminal.</strong>
  </p>
  <p align="center">
    <a href="https://hanfour.github.io/multi-repo-agent/">📖 Documentation Site</a>
  </p>
  <p align="center">
    <a href="./README.md">English</a> |
    <a href="./docs/README.zh-TW.md">繁體中文</a> |
    <a href="./docs/README.ja.md">日本語</a> |
    <a href="./docs/README.ko.md">한국어</a>
  </p>
</p>

---

> Change an API in repo A. mra automatically finds every downstream consumer in repos B, C, D — reviews the impact, updates the code, and opens the PRs. All from one command.

**v3.4.1** | 42 CLI commands | 6 AI agents | 9 MCP tools | 111 test suites | 10 TM-tracked security controls

---

## Why mra?

Modern software lives across many repos. One API change can silently break three frontends. Claude Code only sees one directory at a time.

**mra bridges that gap.**

| Without mra | With mra |
|---|---|
| Manually check which repos consume your API | `mra scan` auto-detects cross-repo dependencies |
| Open separate Claude sessions per repo | `mra my-api --with-deps` loads all related repos |
| Hope the reviewer catches breaking changes | `mra review --pr 123` finds `consumer:42` still references the old field |
| Re-explain project context every session | PKB caches project knowledge — agents wake up in ~50 tokens |
| Guess if your review is any good | `mra eval-review` measures precision/recall vs human reviews |

---

## Quick Start

```bash
# Install
git clone https://github.com/hanfour/multi-repo-agent.git ~/multi-repo-agent
cd ~/multi-repo-agent && bash install.sh && source ~/.zshrc
```

> Full docs: https://hanfour.github.io/multi-repo-agent/

```bash
# Initialize workspace
mra init ~/workspace --git-org git@github.com:my-org

# Verify setup
mra doctor

# Start developing across repos
mra my-api --with-deps
```

---

## Core Features

### 1. Cross-Repo Orchestration

Launch Claude with full visibility into multiple repos and their dependencies.

```bash
mra my-api --with-deps       # Loads my-api + all consumers/dependencies
mra my-api frontend-app      # Load specific repos together
mra --all                    # Load everything
```

The orchestrator dispatches sub-agents per repo, coordinates changes in dependency order, and runs code review after each commit.

### 1b. Branch-Aware Sync & Cross-Repo PRs

Keep many repos on the same feature branch, then ship them together. Every command runs in dependency order and can target a subset of repos.

```bash
mra branch status                 # Repos needing attention (ahead/behind/dirty/PR state)
mra branch new feature/login      # Create the same branch across repos
mra branch pr                     # Push branches + open PRs (deps first)
mra branch merge --wait-ci        # Merge open PRs once CI is green
```

| Command | What it does |
|---------|--------------|
| `mra sync [--safe] [--push] [--review] [--json]` | Clone/pull every repo; `--safe` is ff-only, `--push` pushes, `--review` auto-reviews, `--json` emits per-repo `{repo, action, ok}` |
| `mra branch status [--all] [--fetch] [--json]` | Cross-repo branch overview (default: repos needing attention; `--json`: every repo) |
| `mra branch new\|switch <name>` | Create/switch the same branch across all repos |
| `mra branch pr [--base <ref>] [--dry-run] [--json] [repos…]` | Push feature branches and open PRs (deps first; optional `[repos…]` subset) |
| `mra branch merge [--strategy S] [--delete-branch] [--wait-ci] [--ci-timeout <sec>] [--dry-run] [--json] [repos…]` | Merge open PRs, gated on mergeable + CI; `--wait-ci` polls CI before merging |

`--json` (on `sync` and `branch status`) is designed for piping into other tooling — worker logs go to stderr so stdout stays valid JSON.

### 2. AI Code Review with Debate

Three review strategies auto-selected by diff size:

| Strategy | When | How |
|----------|------|-----|
| **Light** | <50 lines, ≤3 files | Single pass, 2 turns (~15s) |
| **Standard** | <300 lines | Single pass, 3 turns (~30s) |
| **Debate** | Large diffs or API changes | 2 analysts + voting + synthesis (~3min) |

```bash
mra review my-api              # Terminal output (Codex by default)
mra review my-api --pr 123     # Post inline comments on GitHub PR
mra review my-api --provider claude --strategy debate  # Force Claude debate review
```

Review provider defaults to **Codex**. Admins can switch the active provider with
`mra config review.providerMode claude|codex|fallback|dual`. `fallback` tries
the primary provider first, then the secondary provider; `dual` runs both and
merges their standard single-pass findings. Direct
`--provider` overrides are blocked unless `review.allowUserOverride` is enabled
or `MRA_REVIEW_ADMIN_OVERRIDE=1` is set. Codex supports single-pass review, debate (a two-pass analysis→adversarial-verify
pipeline), and personas. Claude runs its multi-turn agentic debate; the two
providers each use the debate shape that fits their execution model.

Machine integrations use an analysis-only protocol and never pass GitHub
credentials or approval intent to the model process:

```bash
mra integration describe --json
mra integration doctor --request request.json --json
mra integration review --request request.json --result result.json --events events.jsonl
```

`describe` also states `limits.reviewMaxRunSeconds`: the time one
`integration review` run has for all of its model calls, which mra enforces,
for a caller that bounds the run. Only `integration review` is held to it. A
review that ran out of time reports `errors[0]` with `code: "out_of_time"` and
`retryable: false`. Any other failed review names the reason Codex itself
reported, from its `--json` events and never from the diff or tool output:
`input_too_large` and `provider_account` (not retryable), `provider_unavailable`
(retryable, including a Codex that did not start or stopped responding), or
`analysis_incomplete` (retryable) for a report mra does not recognise. The
`message` is a fixed sentence for each reason. A review whose adversarial pass the deadline stopped keeps
its verdict and its findings, unrefuted, and says so in the log; the result
artifact has the v1 fields only.

Protocol results are bound to the exact base/head SHA and request digest. Legacy
unversioned configs preserve their previous Claude behavior; the shipped v2
config defaults new installations to Codex.
Protocol v1 takes only providers whose run is held to the sanitized,
commit-bound snapshot: Codex and, since this release, Claude. A protocol Claude
review runs in an empty working directory with the snapshot as its only other
tree (HEAD only; symlinks, `CLAUDE.md`, `AGENTS.md`, `.claude` and `.mcp.json`
removed), reads no project settings (`--setting-sources user`,
`--strict-mcp-config`, `--disable-slash-commands`), may only use `Read`, `Grep`
and `Glob`, runs under the same `sandbox-exec` profile as Codex (no reading
`~/.ssh`, `~/.aws` and the other credential directories; writes only inside its
own directories), and gets no GitHub token. Where `sandbox-exec` is missing it
refuses to run unless `MRA_REVIEW_ALLOW_UNSANDBOXED_CLAUDE=1`. Fallback and dual
remain available for normal review, but cannot authorize an external approval.
A legacy (non-protocol) Claude review is unchanged and still reads the working
tree.

**Debate mode** uses adversarial multi-agent review:

```
Round 1: Two agents independently search the codebase
  Agent A (Impact) → broken references, dead code, API breaks
  Agent B (Quality) → security, patterns, type safety

Round 2: Mailbox voting
  All findings merged → each agent votes KEEP/DROP with evidence
  → Only evidence-backed findings survive

Final: Synthesizer produces structured inline review
```

All review agents are **write-protected** (`--disallowedTools "Write,Edit"`) — they can only read.

### 2b. Persona-Based Review (opt-in)

For PRs where generic Impact/Quality analysis isn't enough, run five named domain experts in parallel:

```bash
mra review my-api --personas          # Use 5 named domain experts
mra review my-api --pr 123 --personas # PR review with personas
```

| Persona | Focus |
|---------|-------|
| `security-auditor` | Secrets, injection, auth, deserialization (Troy Hunt style) |
| `api-contract-guardian` | Cross-repo signature drift, response shape changes |
| `performance-hawk` | N+1 queries, hot-path I/O, bundle bloat (Vercel style) |
| `refactoring-sage` | Code smells, naming, cohesion (Martin Fowler style) |
| `test-architect` | Kent Beck 11 principles |

Each persona has a focused lens and writes to the same severity ladder (CRITICAL/HIGH/MEDIUM). Findings are merged and synthesised into the same JSON the debate path produces — PR inline comments work identically.

Add your own by dropping a markdown file in `agents/personas/`. See `agents/personas/README.md`.

### 3. Project Knowledge Base (PKB)

Instead of re-reading the entire codebase every session, PKB distills project knowledge into reusable documents.

```bash
mra analyze my-api    # One-time: 4 agents scan project in parallel
```

Generates:

| Document | Content |
|----------|---------|
| `identity.md` | Project name, type, one-line purpose (~50 tokens) |
| `sitemap.md` | File tree + module purpose index |
| `architecture.md` | Patterns, data flow, tech stack |
| `conventions.md` | Coding style with `[CONVENTION]`/`[PATTERN]`/`[DECISION]` tags |
| `api-surface.md` | Endpoints, exports, event contracts |
| `tunnels.md` | Cross-module entity references (auto-detected) |
| `modules/*.md` | Per-module deep summaries |

**4-Layer Memory Stack** (inspired by [mempalace](https://github.com/milla-jovovich/mempalace)):

| Layer | Content | Tokens | When loaded |
|-------|---------|--------|-------------|
| L0: Identity | Name + type + purpose | ~50 | Always |
| L1: Essential | Tagged conventions + patterns | ~200 | Always |
| L2: Room Recall | Sitemap + architecture + relevant modules | ~500 | On review/ask |
| L3: Deep Search | Full API surface + all modules | ~800+ | On orchestrator launch |

**Result**: Review wake-up cost drops from ~150K tokens to ~250 tokens.

PKB auto-updates after each review (background, non-blocking) and uses **mtime detection** to skip unchanged modules.

### 4. Cross-Repo Dependency Detection

Five built-in scanners + custom plugins:

| Scanner | Detects | Confidence |
|---------|---------|------------|
| `docker-compose` | Service relationships | High |
| `shared-db` | Projects sharing databases | High |
| `gateway-routes` | API gateway routing | Medium |
| `shared-packages` | Internal npm/gem packages | High |
| `api-calls` | Env var API host references | Low |

```bash
mra scan                 # Auto-detect dependencies
mra deps my-api          # Show dependency tree
mra graph --mermaid      # Visual dependency graph
```

### 5. Review Quality Evaluation

Measure review accuracy against human reviewers:

```bash
mra eval-review my-api --pr 123
```

Compares MRA findings vs human reviews on the same PR:
- **Precision** — what % of MRA findings are real issues?
- **Recall** — what % of human findings did MRA catch?
- **F1 Score** — balanced quality metric

Reports saved to `.collab/eval/` for trend tracking.

### 6. Docker Environments & Testing

```bash
mra db setup                     # Start DB containers + import dumps
mra test my-api                  # Auto-detect test strategy
mra test my-api --integration    # Full integration test
mra watch my-api                 # Auto-test on file change
```

---

## Tutorials

### First-Time Setup

<details>
<summary><strong>Step-by-step workspace initialization</strong></summary>

#### 1. Prerequisites

| Tool | Install |
|------|---------|
| `bash` 4.4+ | `brew install bash`, ahead of `/bin/bash` on `PATH`. macOS ships bash 3.2, which mra refuses to run under |
| `git` | Pre-installed on macOS |
| `docker` | [Docker Desktop](https://docker.com) or [OrbStack](https://orbstack.dev) |
| `jq` | `brew install jq` |
| `python3` | Pre-installed on macOS; required by `mra scan` (`scanners/walk.py`) |
| `gh` | `brew install gh` then `gh auth login`. 2.50 or later lets `branch merge` read CI states from `gh pr checks --json`; older versions fall back to the plain output |
| `claude` | [claude.ai/code](https://claude.ai/code) |

Optional: `yq` (`brew install yq`), `fswatch` (`brew install fswatch`)

#### 2. Initialize workspace

```bash
gh auth login                    # Switch to org account if needed
mra init ~/workspace --git-org git@github.com:my-org
```

This clones repos, scans docker-compose files, detects dependencies, and creates workspace aliases.

#### 3. Setup databases

```bash
mkdir -p ~/workspace/dumps
cp /path/to/myapp_db.sql.bz2 ~/workspace/dumps/
mra db setup
```

db.json format:

```json
{
  "databases": {
    "mysql": {
      "engine": "mysql",
      "version": "5.7",
      "platform": "linux/amd64",
      "port": 3306,
      "password": "123456",
      "schemas": {
        "myapp_db": {
          "source": "./dumps/myapp_db.sql.bz2",
          "usedBy": ["my-api", "backend-api"]
        }
      }
    }
  }
}
```

Supported formats: `.sql`, `.sql.gz`, `.sql.bz2`, `.sql.xz`, `.sql.zst`, `.dump` | Engines: `mysql`, `postgres`

#### 4. Verify and snapshot

```bash
mra doctor                       # Health check
mra snapshot "initial-setup"     # Safety checkpoint
```

</details>

### Daily Development

<details>
<summary><strong>Common workflows and commands</strong></summary>

```bash
# Morning check
mra status                       # All projects overview
mra diff                         # Uncommitted/unpushed changes
mra dashboard                    # Interactive TUI

# Cross-project development
mra my-api --with-deps           # Launch orchestrator
# Give Claude a task:
# > "Modify order API to return items instead of data, sync consumers"

# Quick queries (no interactive session)
mra ask my-api "list all order-related API endpoints"
mra ask my-api --with-deps "API dependencies between my-api and frontend"

# Sync & feature branches across repos
mra sync --safe                  # Fast-forward pull every repo
mra branch status                # Which repos need attention
mra branch pr                    # Open PRs across repos (deps first)
mra branch merge --wait-ci       # Merge each PR once its CI is green

# Code quality
mra lint frontend-app            # Check BLOCKER rules
mra lint --all                   # All frontend projects

# Before pushing
mra snapshot "before-push"
mra review my-api --pr 123       # Inline PR review

# Something broke?
mra rollback my-api              # Restore to latest snapshot
```

#### Multi-Expert Planning

```bash
mra plan my-api "Migrate session tokens to JWT"
mra plan my-api "Migrate session tokens to JWT" --dual   # claude + codex council
```

Five domain experts independently propose implementation strategies, then a synthesizer merges them into one unified plan (consolidated files, risk-ranked concerns, execution steps). Output goes to stdout — pipe to a file to save.

With `--dual`, each persona is run through **both** the `claude` and `codex` CLIs and the synthesizer reconciles the two models' proposals (agreements highlighted, disagreements surfaced). Requires the `codex` CLI on `PATH`.

#### Test Quality Audit

```bash
mra test-audit frontend-app        # Kent Beck 11-principles audit of all test files
MRA_AUDIT_PARALLEL=3 mra test-audit frontend-app  # Cap concurrent audits
```

Discovers `*.test.*`, `*_test.*`, `*.spec.*` files (excluding `node_modules`, `dist`, `build`, `vendor`, `.git`) and audits each against Kent Beck's 11 testing principles via the `test-architect` persona.

</details>

### Code Review

<details>
<summary><strong>Local review, PR inline comments, CI automation</strong></summary>

```bash
# Local terminal review
mra review my-api                         # Auto-selects strategy
mra review my-api --base development      # Against specific branch
mra review my-api --strategy debate       # Force thorough review

# GitHub PR inline review
mra review my-api --pr 123               # Posts inline comments
mra review my-api --pr 123 --model opus  # Use stronger model

# Automated CI review
mra ci my-api --with-review              # Generate GitHub Actions workflow
```

Add `ANTHROPIC_API_KEY` to repo secrets. The workflow triggers on every PR, posts inline comments, and updates on subsequent pushes.

**Token optimization strategies:**
- PKB integration (knowledge docs vs full codebase)
- Model tiering (haiku for voting, sonnet for analysis)
- Focused context (only load changed-file directories)
- Findings compression (summary-only in later rounds)

</details>

### Project Knowledge Base

<details>
<summary><strong>Generate, use, and maintain project knowledge</strong></summary>

```bash
# Generate PKB (one-time investment)
mra analyze my-api
mra analyze my-api --model haiku    # Cheaper for module summaries

# PKB is auto-used by all commands
mra review my-api --pr 123          # Uses PKB context
mra my-api --with-deps              # Orchestrator gets full PKB
mra ask my-api "how does auth work?"  # Standard tier PKB
```

After every review, PKB auto-updates:
- Changed modules get updated summaries (background, haiku)
- New files update the sitemap
- CRITICAL/HIGH findings get captured as `[DECISION]` tags in conventions.md
- Tunnel links regenerated for cross-module references

Falls back to full codebase loading if no PKB exists.

</details>

### Onboarding a Teammate

<details>
<summary><strong>Share workspace config with new team members</strong></summary>

Share these files from `<workspace>/.collab/`:

| File | Required |
|------|----------|
| `repos.json` | Yes |
| `db.json` | Yes |
| `manual-deps.json` | Optional |
| SQL dump files | Yes |

New member steps:

```bash
git clone <mra-repo> ~/multi-repo-agent
cd ~/multi-repo-agent && bash install.sh && source ~/.zshrc
gh auth login

mkdir -p ~/workspace/.collab ~/workspace/dumps
cp /from/teammate/repos.json ~/workspace/.collab/
cp /from/teammate/db.json ~/workspace/.collab/
cp /from/teammate/*.sql.bz2 ~/workspace/dumps/

mra init ~/workspace --git-org git@github.com:my-org
mra db setup
mra doctor
```

Generate templates: `mra template`

</details>

---

## Command Reference

<details>
<summary><strong>All commands</strong></summary>

### Core

| Command | Description |
|---------|-------------|
| `mra init <path> --git-org <url>` | Initialize workspace |
| `mra scan` | Re-scan dependencies |
| `mra deps [project]` | Display dependency graph |
| `mra status` | Workspace overview |
| `mra diff` | Cross-repo diff summary |
| `mra log [project]` | Operation history |

### Branch & Sync

| Command | Description |
|---------|-------------|
| `mra sync [--safe] [--push] [--review] [--json]` | Clone/pull all repos (`--json`: per-repo `{repo, action, ok}`) |
| `mra branch status [--all] [--fetch] [--json]` | Cross-repo branch overview |
| `mra branch new\|switch <name>` | Create/switch the same branch across repos |
| `mra branch pr [--base <ref>] [--dry-run] [--json] [repos…]` | Push branches and open PRs (deps first; optional subset) |
| `mra branch merge [--strategy S] [--delete-branch] [--wait-ci] [--ci-timeout <sec>] [--dry-run] [--json] [repos…]` | Merge open PRs (mergeable + CI gated) |

### AI & Development

| Command | Description |
|---------|-------------|
| `mra <project...> [--with-deps]` | Launch Claude orchestrator |
| `mra ask <project> "<question>"` | Codebase query |
| `mra export [project]` | Export project context |
| `mra dev <project> "<task>" [--no-pr] [--auto-approve] [--resume] [--dry-run]` | Autonomous headless implement→review→fix→PR loop (single repo; debate+verifier gate) |
| `mra prd [projects…]` | Interactive cross-repo PRD/spec planner — brainstorms FE/BE/data, writes HTML PRD + per-repo specs + a task plan under `.collab/`, opens **no** issues (reads repos as-is; run `mra sync` first for fresh code) |
| `mra prd-issues --req <ID> [--confirm]` | Apply step (operator-run, TTY-gated): open the planned dependency-ordered GitHub issues |
| `mra prd --new <name>` | Greenfield: interactive from-scratch architecture brainstorm → proposes a repo split → writes PRD + specs + task plan + a scaffold plan under `.collab/` (creates nothing) |
| `mra prd-scaffold --req <ID> [--confirm]` | Apply step (operator-run, TTY-gated): `gh repo create` the planned repos + seed + register into the dep-graph; **adopts (with a per-repo [y/N] confirm) any that already exist** rather than failing |

**Greenfield flow** (for brand-new projects): `mra prd --new <name>` → `mra prd-scaffold --req <ID> --confirm` → `mra prd-issues --req <ID> --confirm` → `mra dev <repo> "<task>"`. Requires an already-`mra init`'d workspace (`.collab/dep-graph.json`) and a `ghAccounts` mapping for the org.

### Code Review & Analysis

| Command | Description |
|---------|-------------|
| `mra review <project> [--pr N] [--provider P] [--strategy S] [--base ref] [--personas]` | Code review (Codex default; add --personas for 5 named experts) |
| `mra plan <project> "<task>" [--model M] [--dual]` | Multi-expert plan (`--dual`: claude + codex council) |
| `mra test-audit <project> [--model M]` | Kent Beck 11-principles test audit |
| `mra analyze <project> [--model M]` | Generate PKB |
| `mra pkb-status <project> [--json]` | PKB health: `missing`, `incomplete`, `invalid`, `stale`, `fresh` or `unknown` |
| `mra why <project> <path>[:<start>-<end>] [--ref <ref>] [--as-account <login>] [--json]` | Which changes and PRs produced these lines at one SHA, with their sources quoted (no model) |
| `mra why <project> --capture-diff <base>...<head> [--json]` | Runs the history lookups a review of that diff makes (`MRA_REVIEW_WHY`), online and within the same budgets, and stores the evidence, so an integration review, which does not read GitHub, can quote it. Prints counts, never the section |
| `mra eval-review <project> --pr N [--baseline file]` | Evaluate review quality |

### Docker & Testing

| Command | Description |
|---------|-------------|
| `mra db setup\|status\|import` | Database management |
| `mra test <project> [--integration\|--mock]` | Run tests |
| `mra setup <project\|--all>` | Install dependencies |
| `mra watch <project>` | Auto-test on change |

### Quality & Safety

| Command | Description |
|---------|-------------|
| `mra doctor` | Health check |
| `mra lint <project\|--all>` | JS/TS BLOCKER rules |
| `mra cost [--reset]` | API usage tracking |
| `mra snapshot [name]` | Create checkpoint |
| `mra snapshots` | List snapshots |
| `mra rollback <project> [name]` | Restore snapshot |
| `mra trust <project>` | Grant Docker trust for a project |

### CI/CD & Collaboration

| Command | Description |
|---------|-------------|
| `mra ci <project> [--with-review]` | Generate GitHub Actions |
| `mra federation publish\|subscribe\|verify` | Cross-team contracts |
| `mra notify setup\|test` | Webhook notifications |

### Utilities

| Command | Description |
|---------|-------------|
| `mra graph [--mermaid\|--dot]` | Dependency visualization |
| `mra dashboard` | Interactive TUI |
| `mra open <project>` | Open in IDE |
| `mra config <key> <value>` | Settings |
| `mra alias <name> <path>` | Workspace alias |
| `mra template [repos\|db\|deps\|all]` | Generate config templates |
| `mra clean` | Cleanup |

</details>

---

## AI Agent Team

| Agent | Role |
|-------|------|
| **Orchestrator** | Coordinates cross-project changes, dispatches sub-agents |
| **PM Agent** | Requirement analysis, task decomposition |
| **Sub-Agent** | Writes code, runs tests, commits per project |
| **Code Reviewer** | Reviews diffs for correctness, security, API consistency |
| **PR Reviewer** | Reviews entire PR with cross-project context |
| **PKB Analyzer** | Deep project analysis, generates knowledge documents |

### Debate Review Agents

| Agent | Model | Role |
|-------|-------|------|
| Impact Analyst | sonnet | Search for broken references, dead code |
| Quality Auditor | sonnet | Check patterns, security, type safety |
| Voter A/B | haiku | Vote KEEP/DROP on findings pool |
| Synthesizer | sonnet | Merge surviving findings into JSON |

All review agents are **read-only** (write tools disabled).

#### Resilience & tuning

Review defaults to Codex via `codex exec --sandbox read-only`. Codex runs from an
MRA-owned trusted cwd with a read-only snapshot that removes native repository
instruction surfaces. Claude calls still
run through a hardened wrapper (`claude_invoke`) that retries transient API
failures (overloaded / 5xx / dropped connection / empty response) and surfaces
the underlying stderr on final failure instead of swallowing it — so an API blip
no longer masquerades as `REVIEW_INCOMPLETE`. The turn budgets and retry policy
are tunable:

| Variable | Default | Effect |
|---|---|---|
| `MRA_CLAUDE_MAX_RETRIES` | `2` | Extra attempts after the first when a claude call fails transiently or returns empty. |
| `MRA_CLAUDE_RETRY_DELAY` | `3` | Initial backoff seconds between retries (doubles each attempt). |
| `MRA_CLAUDE_BIN` | `claude` | Binary invoked by the wrapper (override / test-mock seam). |
| `MRA_CLAUDE_CONFIG_DIR` | unset | Pin the Claude login a review uses to one config dir (for example `~/.claude-pro`). mra reads that dir's `.credentials.json`, or the Keychain item `Claude Code-credentials-<h>` where `<h>` is the first 8 hex of `sha256(<dir path>)`, and tries nothing else: no default file, no unsuffixed item, no `ANTHROPIC_API_KEY`. A Keychain can hold logins on several accounts, so set this wherever a review must not run on the wrong one. An item with no `claudeAiOauth` (MCP tokens only) is refused. The default dir (`~/.claude`) uses the plain item name. Unset keeps the previous lookup, which now also reads the item under the OS user's account (see CHANGELOG). |
| `CLAUDE_CODE_OAUTH_TOKEN` | unset | A long-lived Claude token for reviews, as `claude setup-token` prints it. When set, or when the Keychain item `mra-claude-oauth-token` (account: your user) holds one, a review uses it and copies no login. Without it a review gets a copy of your login with the refresh token removed: it works until the access token expires, and is renewed only by your own `claude`. Not used when `MRA_CLAUDE_CONFIG_DIR` pins a config dir. |
| `MRA_CODEX_BIN` | `codex` | Binary invoked for Codex review (override / test-mock seam). |
| `MRA_REVIEW_PROVIDER` | config `review.providerMode` | Admin/CI provider override (`codex`, `claude`, `fallback`, `dual`). |
| `MRA_REVIEW_ADMIN_OVERRIDE` | unset | Set `1` to allow a one-shot CLI `--provider` override even when config blocks user overrides. |
| `MRA_REVIEW_STANDARD_MAX_TURNS` | `6` | Turn budget for the single-pass **standard** strategy (raised from 3 — too low cuts the agent off mid-analysis). |
| `MRA_REVIEW_LIGHT_MAX_TURNS` | `2` | Turn budget for the **light** strategy. |
| `MRA_REVIEW_AGENT_MAX_TURNS` | `20` | Turn budget for each **debate** agent (Impact Analyst / Quality Auditor / verifier). |
| `MRA_REVIEW_PERSONA_MAX_TURNS` | `8` | Turn budget for each **persona** reviewer. |
| `MRA_REVIEW_CONVENTION_AUDITOR_MAX_TURNS` | `MRA_REVIEW_PERSONA_MAX_TURNS` | Turn budget override for the **convention-auditor** persona only. Its METHOD (grep sibling files, then compare item by item) needs more round trips than the other personas; leave unset to keep it on the shared budget. |
| `MRA_REVIEW_SYNTH_MAX_TURNS` | `8` | Turn budget for the **synthesize** step that merges findings into the final review. Shared by the debate path (2 agent outputs) and the personas path (all persona outputs concatenated). |
| `MRA_REVIEW_PERSONA_SYNTH_MAX_TURNS` | `MRA_REVIEW_SYNTH_MAX_TURNS` | Synthesize turn budget override for the **personas** path only. It merges more (and, with the coverage checklist, longer) input than the debate path's 2 agents; leave unset to keep it on the shared budget. |
| `MRA_REVIEW_PERSONA_DUMP_DIR` | unset | Directory to keep each persona's raw stdout (`<persona>.txt`) and stderr (`<persona>.err`). The final review JSON cannot distinguish "this persona never mentioned the file" from "it did, and synthesize dropped it"; the raw output can. Unset writes nothing. |
| `MRA_REVIEW_VERIFY_APPROVE` | `1` | When both debate agents approve, an adversarial third reviewer re-checks before approving. Set `0` to skip. |
| `MRA_REVIEW_PREMISE_CHECK` | `1` | Drop a finding that presupposes a symbol ("the existing convention", "missing `X`") when that symbol occurs nowhere in the repository. Found by measurement: of five reviews dismissed by hand across 80 pull requests, three cited the same decorator that does not exist. Set `0` to stop the gate without a deploy. |
| `MRA_REVIEW_REFUTE` | `1` | One adversarial pass over the findings a single-pass review produced — and only if it produced any, so a review that finds nothing costs no extra call. It may drop a finding, never add one, and a broken pass keeps them all. Debate has its own refutation; set `0` there or wherever a caller refutes for itself. |
| `MRA_REVIEW_WHY` | unset | Set `1` to add, for the lines the diff modifies or deletes, the pull requests that produced them and what people wrote there (`mra why` at the diff's old side; see the review command docs). Unset, the prompt is unchanged. Bounded by `MRA_REVIEW_WHY_MAX_BYTES` (`12000`), `MRA_REVIEW_WHY_MAX_RANGES` (`20` ranges needing history of their own), `MRA_REVIEW_WHY_MAX_QUOTES` (`3`), `MRA_REVIEW_WHY_MAX_REQUESTS` (`100` GitHub requests) and `MRA_REVIEW_WHY_MAX_SECONDS` (`90`). |
| `MRA_CODEX_AUTH_FILE_TTL_SECONDS` | unset | Opt-in hard deletion deadline for the transient Codex auth copy. Unset (default), the copy lives for the invocation (Codex re-reads it on stream reconnects) and is removed as soon as the child exits. |
| `MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS` | unset | Fixed time budget for each Codex attempt, in seconds; the child and its process group are killed at the bound. `0` disables the watchdog. Unset, the budget scales with the diff: 900 s, plus 0.6 s for each changed line (added plus deleted) beyond 500, up to `MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS`. A 2000-line diff gets 1800 s. The scaling is provisional: it rests on one large calibration review and the durations of 509 recorded reviews. |
| `MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS` | `2700` | Cap on the scaled budget. Raise it when a large review ends "out of time". Ignored when `MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS` is set. |
| `MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS` | `120` | How recently a Codex attempt must have written output for its timeout to count as out of time, which is not retried, instead of a hang, which is retried once. Only work counts: Codex's own `Reconnecting...` reports do not. Never more than a quarter of the attempt's budget. Recent output is a heuristic: a provider that prints and then hangs inside the window is read as out of time, and one that works silently for longer than the window is read as hung. |
| `MRA_REVIEW_RUN_MIN_CALL_SECONDS` | `30` | `mra integration review` only. Such a run has one deadline for all of its Codex calls: the attempt budget for each of its two model calls (three with `MRA_REVIEW_EXEC_VERIFY=1`) plus 300 s, counted from when the diff has been sized. A call gets what is left of it when that is less than its budget, and is not started, or retried after a wait, with less than this many seconds left. There is no deadline when the watchdog is disabled, and none for any other review. |

---

## Architecture

```
mra CLI (pure shell, zero runtime deps beyond jq/git/docker/gh/python3)
  |
  +-- Workspace Manager
  |     Repo sync, dependency scan (single-pass walker + custom scanners), database setup
  |
  +-- Project Knowledge Base (PKB)
  |     L0-L3 memory stack, auto-classification tags,
  |     tunnel linking, mtime-based incremental updates
  |
  +-- Code Review Engine
  |     Auto-strategy selection, mailbox voting debate,
  |     write-protected agents, model tiering, eval framework
  |
  +-- Claude Orchestrator
  |     Multi-repo context, PM/sub/reviewer dispatch,
  |     Docker test execution, API change detection
  |
  +-- Integrations
        MCP server (9 tools), GitHub Actions, Federation, Slack/Discord
```

---

## Integrations

<details>
<summary><strong>MCP Server, GitHub Actions, Federation, Notifications</strong></summary>

### MCP Server

```bash
cd ~/multi-repo-agent/mcp-server && npm install && npm run build
claude mcp add mra node ~/multi-repo-agent/mcp-server/dist/index.js
```

9 tools: `mra_status`, `mra_deps`, `mra_ask`, `mra_export`, `mra_diff`, `mra_doctor`, `mra_graph`, `mra_scan`, `mra_test`

**Workspace access policy (secure by default):**

```bash
# Pin the MCP server to specific workspace roots; calls outside the list are rejected.
export MRA_ALLOWED_WORKSPACES="$HOME/workspace:$HOME/sandbox"
```

The server **denies every tool call by default** when `MRA_ALLOWED_WORKSPACES` is unset or empty. Set the variable above to authorize specific workspaces (POSIX paths joined by `:`; on Windows use `;`).

For trusted single-user setups that genuinely want the legacy "any path" behaviour you can opt in explicitly:

```bash
export MRA_MCP_OPEN_MODE=1   # accept any workspace; not recommended
```

`MRA_MCP_OPEN_MODE` must equal the literal string `1`; any other value (including `true`/`yes`) leaves the server in deny mode. A configured allowlist always wins over open mode.

### GitHub Actions

```bash
mra ci my-api --with-review    # Generates CI + review workflows
```

### Federation

```bash
mra federation publish my-api              # Publish API contract
mra federation subscribe https://url.json  # Subscribe
mra federation verify                      # Check compatibility
```

### Notifications

```bash
mra notify setup    # Create webhook config (Slack/Discord)
mra notify test     # Send test notification
```

</details>

---

## Configuration

<details>
<summary><strong>Workspace and global settings</strong></summary>

All workspace config lives in `<workspace>/.collab/`:

| File | Purpose | Shareable |
|------|---------|-----------|
| `repos.json` | Which repos to clone | Yes |
| `db.json` | Database configuration | Yes |
| `dep-graph.json` | Auto-generated dependency graph | No |
| `manual-deps.json` | Manual dependency overrides | Yes |
| `lint-profile.json` | Selects a lint rule set (`{"profile":"ts-strict"}` or inline `rules`) | Yes |
| `notify.json` | Webhook config | Yes |
| `eval/` | Review evaluation reports | No |

JSON Schemas for `repos.json`, `db.json`, `dep-graph.json`, `manual-deps.json`, and scanner JSONL records live under [`schemas/`](./schemas/). Add `"$schema"` to the top of each `.collab/*.json` to get inline IDE validation. `mra doctor` runs structural checks automatically.

> **⚠ Migration note (lint default changed)**: Earlier versions hardcoded the
> built-in BLOCKER rules in `lib/lint.sh`. Lint is now profile-driven and the
> default profile is empty. To keep the previous behavior, drop a one-line
> file in your workspace:
> ```bash
> echo '{"profile":"ts-strict"}' > <workspace>/.collab/lint-profile.json
> ```

**Lint profiles** ship under [`templates/lint-profiles/`](./templates/lint-profiles/):

| Profile | Use |
|---------|-----|
| `default` | No rules — lint passes silently |
| `ts-strict` | Strict TypeScript BLOCKER rules (no-interface / no-enum / no-any / no-non-null / no-var) |

Opt in by writing `<workspace>/.collab/lint-profile.json`:

```json
{ "profile": "ts-strict" }
```

Or inline custom rules (each with `id`, `severity`, `pattern`, `message`, `line_excludes`, `file_excludes`):

```json
{ "rules": [{ "id": "no-todo", "severity": "warn", "pattern": "TODO", "message": "TODO left in code", "line_excludes": [], "file_excludes": [] }] }
```

Global config: `~/multi-repo-agent/config.json`

```json
{
  "autoScan": true,
  "depthDefault": 1,
  "outputLanguage": "繁體中文台灣用語",
  "subAgentWorkflow": { "reviewLoopMax": 3, "autoCommit": true, "autoPR": true }
}
```

### Project memory

`mra config project-memory on|off` (default **on**) controls whether Claude's
native project memory loading is enabled for Claude sessions MRA launches.
Review additionally builds provider-neutral, explicitly untrusted context from
**AGENTS.md**, **CLAUDE.md**, **.claude/rules/**, and a summary of
**.claude/skills/** so Codex and Claude can understand the same project guidance
without granting those repository-controlled files native instruction authority.
`settings.local.json` is not loaded into review context by default.

### Issue creation accounts

`mra config ghAccounts '{"acme":"acme-bot"}'` maps an owner-org to a `gh` login for per-repo issue creation (used by `mra prd-issues`). Without an entry for an owner, the default authenticated account is used.

> **⚠ Do not allowlist `gh` or `mra prd-issues`** in your Claude Code `settings.json`. The `mra prd-issues` create gate relies on an interactive TTY prompt — allowlisting `gh` bypasses that gate and enables unsupervised issue creation.

</details>

<details>
<summary><strong>Security environment variables</strong></summary>

mra ships secure-by-default for the threats listed in
[`multi-repo-agent-threat-model.md`](./multi-repo-agent-threat-model.md).
The flags below relax specific controls; set them only when you understand
what the default was protecting against and have an explicit reason to
override it.

| Variable | Default | What setting it does | Threat |
|---|---|---|---|
| `MRA_ALLOWED_WORKSPACES` | unset → deny all MCP calls | Colon (POSIX) or semicolon (Windows) separated list of workspace roots the MCP server will accept. | TM-002 |
| `MRA_MCP_OPEN_MODE` | unset → deny | Set to literal `1` to re-enable legacy "any workspace path is accepted" behaviour. Any other value (including `true`/`yes`) is ignored. A configured allowlist always wins. | TM-002 |
| `MRA_ROLLBACK_FORCE` | unset → confirm | Set to `1` to skip the y/N prompt before `mra rollback` issues `git reset --hard`. Required for non-interactive rollback (CI / scripts). | TM-009 |
| `MRA_ROLLBACK_IGNORE_INTEGRITY` | unset → verify hash | Set to `1` to skip the SHA-256 check on `.collab/snapshots/snapshots.json`. Use only when you intentionally hand-edited the snapshot file. | TM-009 |
| `MRA_DOCKER_TRUST_FORCE` | unset → prompt on first use | Set to `1` to auto-grant Docker trust for the project being tested/built and record it in `.collab/trusted-projects.json`. Required for CI to run `mra test`. | TM-005 |
| `MRA_ALLOW_LOCAL_ENDPOINTS` | unset → reject | Set to `1` to allow federation/notify URLs that point at loopback / RFC1918 / link-local hosts. Needed for self-hosted webhooks on the same network. | TM-008 |
| `MRA_ALLOW_HTTP` | unset → reject | Set to `1` to allow plaintext `http://` URLs in federation/notify. HTTPS is otherwise required. | TM-008 |
| `MRA_INIT_AUTO_DB` | unset → skip in non-tty | Set to `1` to let `mra init` auto-trigger `setup_all_databases` when stdin is not a terminal. Interactive shells run the setup unconditionally. | TM-004 |
| `MRA_DB_DUMP_MAX_BYTES` | `2147483648` (2 GB) | Maximum size (bytes) for remote DB dump downloads via `mra db setup`. Smaller values protect smaller workstations / CI runners. | TM-004 |
| `MRA_REVIEW_ALLOW_APPROVE` | unset → cap to COMMENT | Set to `1` to let the model's `status: "APPROVED"` actually approve the PR via the GitHub API. Without this, APPROVED is downgraded to a COMMENT review. | TM-007 |

`mra trust <project>` is a convenience command that grants Docker trust
ahead of time without running the gated docker call; useful for
provisioning a CI workspace.

</details>

---

## Roadmap

### Recently Added

- Branch-aware sync & cross-repo PRs (`mra sync`, `mra branch status|new|switch|pr|merge`)
- CI-polling auto-merge (`branch merge --wait-ci [--ci-timeout]`)
- Per-repo subset targeting for `branch pr|merge` (`[repos…]`)
- Machine-readable JSON output (`sync --json`, `branch status --json`)
- Multi-model planning council (`mra plan --dual` — claude + codex)
- Auto-strategy review (light/standard/debate)
- Mailbox voting debate system
- Project Knowledge Base with L0-L3 memory stack
- Auto-classification tags (`[CONVENTION]`/`[PATTERN]`/`[DECISION]`)
- Cross-module tunnel linking
- mtime-based incremental PKB updates
- Review eval framework (precision/recall/F1)
- Write-protected review agents
- Decision auto-capture from reviews

### Future

- Playwright E2E test integration
- Web dashboard (browser-based dependency graph)
- PKB semantic search (embedding-based retrieval)
- Cross-repo PKB linking (shared type contracts)
- Eval trend dashboard

---

## Development

```bash
make test         # run all shell tests under tests/ + mcp-server node tests
make build        # tsc-build the mcp-server
make lint         # shellcheck (warnings only) over lib/, bin/, scanners/, tests/, test.sh
```

`bash test.sh` is the same entry point as `make test` and is what CI runs (see `.github/workflows/repo-tests.yml`).

Test files run up to 4 at a time (fewer on a machine with fewer cores) and are reported in file order. `MRA_TEST_JOBS=1 bash test.sh` runs them one at a time; any whole number from 1 up is accepted. The summary lists the five slowest files.

## License

MIT
