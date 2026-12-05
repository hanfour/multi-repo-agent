import { test } from "node:test";
import assert from "node:assert/strict";

import { redactSecrets } from "../src/redact.js";
import { callTool } from "../src/call-tool.js";
import type { WorkspacePolicy } from "../src/workspace-policy.js";
import { realpathSync } from "node:fs";
import { tmpdir } from "node:os";

test("userinfo with a password is removed from a URL", () => {
  assert.equal(
    redactSecrets("cloning https://alice:s3cret@git.example.com/org/repo.git now"),
    "cloning https://[redacted]@git.example.com/org/repo.git now",
  );
  assert.equal(
    redactSecrets("postgres://app:pw@db.internal:5432/main"),
    "postgres://[redacted]@db.internal:5432/main",
  );
});

test("a lone token as http userinfo is removed", () => {
  assert.equal(
    redactSecrets("https://ghx_abcdef0123456789@git.example.com/org/repo"),
    "https://[redacted]@git.example.com/org/repo",
  );
});

test("token query parameters lose their value and keep their name", () => {
  assert.equal(
    redactSecrets("GET https://s3.example.com/d.sql?X-Amz-Signature=abc123&X-Amz-Date=20240101&token=t0k#frag"),
    "GET https://s3.example.com/d.sql?X-Amz-Signature=[redacted]&X-Amz-Date=20240101&token=[redacted]#frag",
  );
  assert.equal(
    redactSecrets("https://h.example.com/x?page=2&access_token=aaa&api_key=bbb&sig=ccc"),
    "https://h.example.com/x?page=2&access_token=[redacted]&api_key=[redacted]&sig=[redacted]",
  );
});

test("ordinary text is left alone", () => {
  for (const text of [
    "ssh://git@github.com/org/repo.git",
    "git@github.com:org/repo.git",
    "email alice@example.com about https://example.com/a/b?page=2&sort=asc",
    "https://registry.example.com/@scope/pkg",
    "ratio 3:4 @ 10:30, see http://localhost:3000/health",
    "const token = params.get('token'); if (a?.b && key=== 'x') {}",
    "[check] api: directory exists\n[doctor] 9 passed, 0 warnings, 0 errors",
    "the token=abc setting in config (no URL here)",
  ]) {
    assert.equal(redactSecrets(text), text);
  }
});

test("the handler redacts stdout and stderr, on success and on failure", async () => {
  const OPEN: WorkspacePolicy = { allowedRoots: [], envHadValue: false, openMode: true };
  const workspace = realpathSync(tmpdir());
  const leaky = {
    output: "source https://u:p4ss@dumps.example.com/a.sql",
    error: "fetch https://dumps.example.com/b.sql?token=t0ps3cret failed",
  };

  for (const exitCode of [0, 1]) {
    const response = await callTool("mra_status", { workspace }, OPEN, async () => ({
      ...leaky,
      exitCode,
    }));
    const text = response.content.map((c) => c.text).join("\n");
    assert.ok(!text.includes("p4ss"), text);
    assert.ok(!text.includes("t0ps3cret"), text);
    assert.match(text, /https:\/\/\[redacted\]@dumps\.example\.com\/a\.sql/);
    assert.match(text, /b\.sql\?token=\[redacted\] failed/);
  }
});
