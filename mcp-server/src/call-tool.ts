import { findTool } from "./tools.js";
import { executeMra, stripAnsi, type MraResult } from "./mra-executor.js";
import {
  validateToolInput,
  toolTimeout,
  InputValidationError,
} from "./input-validation.js";
import {
  resolveAllowedWorkspace,
  WorkspaceNotAllowedError,
  type WorkspacePolicy,
} from "./workspace-policy.js";

export interface ToolResponse {
  // The SDK's result type carries an index signature.
  [key: string]: unknown;
  content: { type: "text"; text: string }[];
  isError?: boolean;
}

export type MraExecutor = (
  args: string[],
  workspace: string,
  timeoutMs: number,
) => Promise<MraResult>;

const failure = (text: string): ToolResponse => ({
  content: [{ type: "text", text }],
  isError: true,
});

export async function callTool(
  name: string,
  args: unknown,
  policy: WorkspacePolicy,
  execute: MraExecutor = executeMra,
): Promise<ToolResponse> {
  const tool = findTool(name);
  if (!tool) return failure(`Unknown tool: ${name}`);

  let input: Record<string, string>;
  try {
    input = validateToolInput(tool, args);
  } catch (error) {
    if (error instanceof InputValidationError) return failure(error.message);
    throw error;
  }

  const workspace = input.workspace;
  if (!workspace) return failure("workspace parameter is required");

  // Use the path the policy authorised, never the caller's string — see
  // resolveAllowedWorkspace (#40).
  let resolvedWorkspace: string;
  try {
    resolvedWorkspace = resolveAllowedWorkspace(workspace, policy);
  } catch (error) {
    if (error instanceof WorkspaceNotAllowedError) return failure(error.message);
    throw error;
  }

  const mraArgs = tool.mraArgs(input);

  try {
    const result = await execute(mraArgs, resolvedWorkspace, toolTimeout(tool));
    const cleanOutput = stripAnsi(result.output);

    if (result.exitCode !== 0 && !cleanOutput) {
      return failure(
        `mra ${mraArgs.join(" ")} failed (exit ${result.exitCode}): ${stripAnsi(result.error)}`,
      );
    }

    return { content: [{ type: "text", text: cleanOutput || "(no output)" }] };
  } catch (error) {
    return failure(
      `Error executing mra: ${error instanceof Error ? error.message : String(error)}`,
    );
  }
}
