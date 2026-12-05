import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { callTool } from "../src/call-tool.js";
import type { MraResult } from "../src/mra-executor.js";
import type { WorkspacePolicy } from "../src/workspace-policy.js";

const OPEN: WorkspacePolicy = { allowedRoots: [], envHadValue: false, openMode: true };
const workspace = realpathSync(tmpdir());

const returning = (result: MraResult) => async () => result;

const textOf = (response: { content: { text: string }[] }): string =>
  response.content.map((c) => c.text).join("\n");

test("a clean successful call returns stdout alone, unmarked", async () => {
  const response = await callTool(
    "mra_status",
    { workspace },
    OPEN,
    returning({ output: "api  main  clean", exitCode: 0, error: "" }),
  );

  assert.equal(textOf(response), "api  main  clean");
  assert.notEqual(response.isError, true);
});

test("a successful call with no output at all still says so", async () => {
  const response = await callTool(
    "mra_status",
    { workspace },
    OPEN,
    returning({ output: "", exitCode: 0, error: "" }),
  );

  assert.equal(textOf(response), "(no output)");
  assert.notEqual(response.isError, true);
});

test("a non-zero exit is an error even when stdout has text", async () => {
  const response = await callTool(
    "mra_test",
    { workspace, project: "api" },
    OPEN,
    returning({
      output: "[test] running api",
      exitCode: 1,
      error: "\x1b[0;31m[test]\x1b[0m 3 tests failed",
    }),
  );

  assert.equal(response.isError, true);
  const text = textOf(response);
  assert.match(text, /exit 1/);
  assert.match(text, /\[test\] running api/);
  assert.match(text, /\[test\] 3 tests failed/);
  assert.ok(!text.includes("\x1b"), "escape codes must be stripped from stderr too");
  assert.ok(
    text.indexOf("running api") < text.indexOf("3 tests failed"),
    "stdout comes before stderr",
  );
});

test("a non-zero exit with empty stdout reports stderr and the exit code", async () => {
  const response = await callTool(
    "mra_status",
    { workspace },
    OPEN,
    returning({ output: "", exitCode: 2, error: "not in a workspace" }),
  );

  assert.equal(response.isError, true);
  assert.match(textOf(response), /exit 2/);
  assert.match(textOf(response), /not in a workspace/);
});

test("a timeout is an error that keeps the partial stdout", async () => {
  const response = await callTool(
    "mra_scan",
    { workspace },
    OPEN,
    returning({ output: "scanned 3 of 9", exitCode: 124, error: "Command timed out" }),
  );

  assert.equal(response.isError, true);
  assert.match(textOf(response), /exit 124/);
  assert.match(textOf(response), /scanned 3 of 9/);
  assert.match(textOf(response), /Command timed out/);
});

test("stderr from a successful call follows stdout under a label", async () => {
  const response = await callTool(
    "mra_status",
    { workspace },
    OPEN,
    returning({ output: "api  main  clean", exitCode: 0, error: "[status] db.json not found" }),
  );

  assert.notEqual(response.isError, true);
  assert.equal(
    textOf(response),
    "api  main  clean\n\n--- stderr ---\n[status] db.json not found",
  );
});

test("stderr from a successful call with no stdout is still shown", async () => {
  const response = await callTool(
    "mra_status",
    { workspace },
    OPEN,
    returning({ output: "", exitCode: 0, error: "[status] nothing to show" }),
  );

  assert.notEqual(response.isError, true);
  assert.equal(textOf(response), "--- stderr ---\n[status] nothing to show");
});

test("an unknown tool and a missing workspace are still errors", async () => {
  const never = async (): Promise<MraResult> => {
    throw new Error("must not execute");
  };

  assert.equal((await callTool("mra_nope", { workspace }, OPEN, never)).isError, true);
  assert.equal((await callTool("mra_status", {}, OPEN, never)).isError, true);
});

// End to end through the real executor and the real CLI: a workspace whose one
// project has no directory is a failed check, which is what an agent calling
// mra_doctor has to be able to see.
test("mra_doctor on a workspace with a failed check is an error naming the check", async () => {
  const ws = realpathSync(mkdtempSync(join(tmpdir(), "mra-mcp-doctor-")));
  try {
    mkdirSync(join(ws, ".collab"));
    writeFileSync(
      join(ws, ".collab", "dep-graph.json"),
      JSON.stringify({
        version: 1,
        workspace: "test",
        gitOrg: "git@github.com:test",
        lastScan: "2024-01-01T00:00:00Z",
        projects: { ghost: { type: "unknown", deps: {}, consumedBy: [], confidence: {} } },
      }),
    );

    const response = await callTool("mra_doctor", { workspace: ws }, OPEN);

    const text = textOf(response);
    assert.equal(response.isError, true, text);
    assert.match(text, /exit 1/);
    assert.match(text, /ghost: directory not found/);
    assert.match(text, /\d+ passed, \d+ warnings, \d+ errors/);
    assert.ok(!text.includes("\x1b"));
  } finally {
    rmSync(ws, { recursive: true, force: true });
  }
});
