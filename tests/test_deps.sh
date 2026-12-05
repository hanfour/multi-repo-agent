#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/deps.sh"

errors=0
TEST_DIR=$(mktemp -d)

# Create test dep-graph
mkdir -p "$TEST_DIR/.collab"
cat > "$TEST_DIR/.collab/dep-graph.json" <<'EOF'
{
  "version": 1,
  "workspace": "test",
  "gitOrg": "git@github.com:test",
  "projects": {
    "api": {
      "type": "rails-api",
      "port": 4000,
      "deps": { "infra": ["mysql"] },
      "consumedBy": ["frontend"]
    },
    "frontend": {
      "type": "node-frontend",
      "port": 3000,
      "deps": { "api": ["api"] },
      "consumedBy": []
    }
  }
}
EOF

# Test get_project_deps (infra deps should be excluded)
result=$(get_project_deps "api" "$TEST_DIR/.collab/dep-graph.json")
if [[ "$result" == *"mysql"* ]]; then
  echo "FAIL: api deps should NOT include infra dep mysql, got $result"; errors=$((errors+1))
fi

# Test get_project_deps includes non-infra deps
result=$(get_project_deps "frontend" "$TEST_DIR/.collab/dep-graph.json")
if [[ "$result" != *"api"* ]]; then
  echo "FAIL: frontend deps should include api, got $result"; errors=$((errors+1))
fi

# Test get_project_consumers
result=$(get_project_consumers "api" "$TEST_DIR/.collab/dep-graph.json")
if [[ "$result" != *"frontend"* ]]; then
  echo "FAIL: api consumers should include frontend, got $result"; errors=$((errors+1))
fi

# Test resolve_with_deps (depth 1)
result=$(resolve_with_deps "api" 1 "$TEST_DIR/.collab/dep-graph.json")
if [[ "$result" != *"frontend"* ]]; then
  echo "FAIL: with-deps should include frontend, got $result"; errors=$((errors+1))
fi

# Test list_all_projects
result=$(list_all_projects "$TEST_DIR/.collab/dep-graph.json")
if [[ "$result" != *"api"* || "$result" != *"frontend"* ]]; then
  echo "FAIL: list should include api and frontend, got $result"; errors=$((errors+1))
fi

# `mra deps` succeeded if it printed the graph. A project with no infra
# dependency used to make the last line of display_deps a false test, so the
# command exited 1 at that project and printed none of the ones after it.
for target in "" api frontend; do
  rc=0
  # shellcheck disable=SC2086
  out=$(MRA_WORKSPACE="$TEST_DIR" bash "$SCRIPT_DIR/bin/mra.sh" deps $target 2>&1) || rc=$?
  if [[ $rc -ne 0 ]]; then
    echo "FAIL: 'mra deps $target' exited $rc on a valid graph: $out"; errors=$((errors+1))
  fi
done
out=$(MRA_WORKSPACE="$TEST_DIR" bash "$SCRIPT_DIR/bin/mra.sh" deps 2>&1) || true
if [[ "$out" != *"api <- frontend (API)"* || "$out" != *"api -> mysql (infra)"* || "$out" != *"frontend <- api (route)"* ]]; then
  echo "FAIL: 'mra deps' should list every project's edges, got: $out"; errors=$((errors+1))
fi

# A name that is not in the graph is an error that names it. A project that is
# in the graph with no dependencies at all is a success.
rc=0
out=$(MRA_WORKSPACE="$TEST_DIR" bash "$SCRIPT_DIR/bin/mra.sh" deps nosuchproject 2>&1) || rc=$?
if [[ $rc -eq 0 ]]; then
  echo "FAIL: 'mra deps nosuchproject' exited 0: $out"; errors=$((errors+1))
fi
if [[ "$out" != *"nosuchproject"* || "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" != 1 ]]; then
  echo "FAIL: 'mra deps nosuchproject' should print one line naming the project, got: $out"; errors=$((errors+1))
fi
mkdir -p "$TEST_DIR/lone/.collab"
echo '{"projects":{"solo":{"deps":{},"consumedBy":[]}}}' > "$TEST_DIR/lone/.collab/dep-graph.json"
rc=0
out=$(MRA_WORKSPACE="$TEST_DIR/lone" bash "$SCRIPT_DIR/bin/mra.sh" deps solo 2>&1) || rc=$?
if [[ $rc -ne 0 ]]; then
  echo "FAIL: 'mra deps solo' (no dependencies) exited $rc: $out"; errors=$((errors+1))
fi

mkdir -p "$TEST_DIR/order/.collab"
echo '{"projects":{"aaa":{"deps":{},"consumedBy":[]},"bbb":{"deps":{"infra":["mysql"]},"consumedBy":[]}}}' \
  > "$TEST_DIR/order/.collab/dep-graph.json"
out=$(MRA_WORKSPACE="$TEST_DIR/order" bash "$SCRIPT_DIR/bin/mra.sh" deps 2>&1) || true
if [[ "$out" != *"bbb -> mysql (infra)"* ]]; then
  echo "FAIL: 'mra deps' stopped before the project after one with no infra dependency: $out"; errors=$((errors+1))
fi

rm -rf "$TEST_DIR"

if [[ $errors -eq 0 ]]; then
  echo "PASS: all deps tests passed"
else
  echo "FAIL: $errors tests failed"
  exit 1
fi
