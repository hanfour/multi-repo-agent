#!/usr/bin/env bash
# The git identity mra gives every agent it starts that can commit (the
# `mra dev` agent, the launch orchestrator and the sub-agents it starts) and
# every commit mra makes itself: mra-dev as author and as committer. That is
# how `mra why` tells an agent's commit message from a person's
# (lib/why-evidence.sh). Both are set because a person who rebases an agent's
# commit locally becomes its committer while git keeps its author; with only
# the committer set, the rebased commit would read as the person's. It is set
# in the environment, not asked of the agent, and no commit is rewritten.

# shellcheck shell=bash

# name, email. Read by lib/why-evidence.sh, which shellcheck cannot see from here.
# shellcheck disable=SC2034
MRA_AGENT_IDENTITY=(mra-dev mra-dev@users.noreply.github.com)

# mra_as_agent <command...>: runs <command> (a binary or a function) with
# GIT_AUTHOR_* and GIT_COMMITTER_* set to mra's agent identity for it and its
# children, leaving the caller's environment as it was.
mra_as_agent() {
  GIT_AUTHOR_NAME="${MRA_AGENT_IDENTITY[0]}" GIT_AUTHOR_EMAIL="${MRA_AGENT_IDENTITY[1]}" \
    GIT_COMMITTER_NAME="${MRA_AGENT_IDENTITY[0]}" GIT_COMMITTER_EMAIL="${MRA_AGENT_IDENTITY[1]}" "$@"
}
