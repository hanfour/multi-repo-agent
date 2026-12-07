#!/usr/bin/env bash
# The git committer mra gives every agent it starts that can commit (the
# `mra dev` agent, the launch orchestrator and the sub-agents it starts) and
# every commit mra makes itself. The author stays the person whose git identity
# is configured; the committer says mra wrote it, which is how `mra why` tells
# an agent's commit message from the person's (lib/why-evidence.sh). It is set
# in the environment, not asked of the agent, and no commit is rewritten.

# shellcheck shell=bash

# name, email. Read by lib/why-evidence.sh, which shellcheck cannot see from here.
# shellcheck disable=SC2034
MRA_AGENT_COMMITTER=(mra-dev mra-dev@users.noreply.github.com)

# mra_as_agent_committer <command...>: runs <command> (a binary or a function)
# with GIT_COMMITTER_NAME and GIT_COMMITTER_EMAIL set for it and its children,
# leaving the caller's environment as it was.
mra_as_agent_committer() {
  GIT_COMMITTER_NAME="${MRA_AGENT_COMMITTER[0]}" GIT_COMMITTER_EMAIL="${MRA_AGENT_COMMITTER[1]}" "$@"
}
