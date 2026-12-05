#!/usr/bin/env node
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { TOOLS } from "./tools.js";
import { callTool } from "./call-tool.js";
import { loadWorkspacePolicy } from "./workspace-policy.js";

const policy = loadWorkspacePolicy();

const server = new Server(
  {
    name: "mra-mcp-server",
    version: "1.0.0",
  },
  {
    capabilities: {
      tools: {},
    },
  }
);

// List available tools
server.setRequestHandler(ListToolsRequestSchema, async () => {
  return {
    tools: TOOLS.map((tool) => ({
      name: tool.name,
      description: tool.description,
      inputSchema: tool.inputSchema,
    })),
  };
});

// Handle tool calls
server.setRequestHandler(CallToolRequestSchema, async (request) =>
  callTool(request.params.name, request.params.arguments, policy),
);

// Start server
async function main(): Promise<void> {
  const transport = new StdioServerTransport();
  await server.connect(transport);
  if (policy.allowedRoots.length === 0) {
    if (policy.openMode) {
      console.error(
        "mra MCP server started on stdio — WARNING: MRA_MCP_OPEN_MODE=1 is set and MRA_ALLOWED_WORKSPACES is empty; any workspace path will be accepted. This is intended only for trusted single-user setups. Set MRA_ALLOWED_WORKSPACES=<root1>:<root2> to restrict.",
      );
    } else {
      console.error(
        "mra MCP server started on stdio — DENY mode: MRA_ALLOWED_WORKSPACES is empty so every tool call will be rejected. Set MRA_ALLOWED_WORKSPACES=<root1>:<root2> to authorize workspaces, or MRA_MCP_OPEN_MODE=1 to enable open mode (not recommended).",
      );
    }
  } else {
    console.error(
      `mra MCP server started on stdio — workspace allowlist: ${policy.allowedRoots.join(", ")}`,
    );
  }
}

main().catch((error: unknown) => {
  console.error("Fatal error:", error);
  process.exit(1);
});
