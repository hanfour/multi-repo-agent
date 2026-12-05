import { test } from "node:test";
import assert from "node:assert/strict";

import { redactSecrets } from "../src/redact.js";
import { callTool } from "../src/call-tool.js";
import type { WorkspacePolicy } from "../src/workspace-policy.js";
import { realpathSync } from "node:fs";
import { tmpdir } from "node:os";

const R = "[redacted]";

test("userinfo is removed, whatever it contains", () => {
  const cases: [string, string][] = [
    ["cloning https://alice:s3cret@git.example.com/org/repo.git now", `cloning https://${R}@git.example.com/org/repo.git now`],
    ["postgres://app:pw@db.internal:5432/main", `postgres://${R}@db.internal:5432/main`],
    ["https://ghx_abcdef0123456789@git.example.com/org/repo", `https://${R}@git.example.com/org/repo`],
    ["https://u:pa@SECRET@host.example.com/x", `https://${R}@host.example.com/x`],
    ["https://u:pa/SECRET@host.example.com/x", `https://${R}@host.example.com/x`],
    ["https://u:pa@ss/SECRET@host.example.com/x", `https://${R}@host.example.com/x`],
    ["redis://:SECRET@cache.internal/0", `redis://${R}@cache.internal/0`],
  ];
  for (const [input, expected] of cases) assert.equal(redactSecrets(input), expected);
});

test("an @ after the host is not userinfo", () => {
  for (const text of [
    "https://registry.example.com/@scope/pkg",
    "https://host:8080/@scope/pkg",
    "https://[::1]:443/a/@scope/pkg",
    "https://example.com/search?email=a@b.example&page=2",
    "https://example.com#user@section",
  ]) {
    assert.equal(redactSecrets(text), text);
  }
});

test("a bare user name on a scheme that is not http is left", () => {
  assert.equal(redactSecrets("ssh://git@github.com/org/repo.git"), "ssh://git@github.com/org/repo.git");
});

test("token query parameters lose their value and keep their name", () => {
  assert.equal(
    redactSecrets("GET https://s3.example.com/d.sql?X-Amz-Signature=abc123&X-Amz-Date=20240101&token=t0k#frag"),
    `GET https://s3.example.com/d.sql?X-Amz-Signature=${R}&X-Amz-Date=20240101&token=${R}#frag`,
  );
  assert.equal(
    redactSecrets("https://h.example.com/x?page=2&access_token=aaa&api_key=bbb&sig=ccc"),
    `https://h.example.com/x?page=2&access_token=${R}&api_key=${R}&sig=${R}`,
  );
});

test("a percent-encoded parameter name is still recognised", () => {
  assert.equal(
    redactSecrets("https://h.example.com/x?%74oken=SECRET&a=1"),
    `https://h.example.com/x?%74oken=${R}&a=1`,
  );
});

test("a token in the fragment is redacted", () => {
  assert.equal(
    redactSecrets("https://app.example.com/cb#access_token=SECRET&state=1"),
    `https://app.example.com/cb#access_token=${R}&state=1`,
  );
});

test("punctuation around a URL survives", () => {
  assert.equal(
    redactSecrets("(see https://h.example.com/x?token=abc). Next"),
    `(see https://h.example.com/x?token=${R}). Next`,
  );
  assert.equal(redactSecrets('url="https://u:p@h.example.com/x",'), `url="https://${R}@h.example.com/x",`);
});

test("text outside a URL is never touched", () => {
  for (const text of [
    "const x = enabled?key=value:fallback;",
    "git@github.com:org/repo.git",
    "email alice@example.com about https://example.com/a/b?page=2&sort=asc",
    "ratio 3:4 @ 10:30, see http://localhost:3000/health",
    "const token = params.get('token'); if (a?.b && key=== 'x') {}",
    "[check] api: directory exists\n[doctor] 9 passed, 0 warnings, 0 errors",
    "the token=abc setting and &secret=def in prose, password=hunter2",
    "a?token=abc&b",
  ]) {
    assert.equal(redactSecrets(text), text);
  }
});

// Not defects to fix by adding patterns: the layer is best effort, and these
// are the shapes it cannot decide. Pinned so a change to them is deliberate.
test("known limits", () => {
  // Reads as host "u", port 12: indistinguishable from a real host:port.
  assert.equal(redactSecrets("https://u:12/SECRET@host.example.com/x"), "https://u:12/SECRET@host.example.com/x");
  // A secret that is a path segment has no marker.
  assert.equal(redactSecrets("https://host.example.com/api/TOKEN/dump.sql"), "https://host.example.com/api/TOKEN/dump.sql");
  // A URL ends at whitespace, so a value wrapped onto the next line is cut there.
  assert.equal(redactSecrets("https://h.example.com/x?token=abc\ndef"), `https://h.example.com/x?token=${R}\ndef`);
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
