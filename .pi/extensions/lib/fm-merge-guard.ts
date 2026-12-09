import { execFile } from "node:child_process";
import { lstatSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { firstmateShellInvocation } from "./fm-operational-input.ts";

type Scope =
  | { kind: "home"; state: string }
  | { kind: "worker"; project: string; base: string; owners: string; draftBase: string };

function policyExists(file: string): boolean {
  try {
    lstatSync(file);
    return true;
  } catch (error) {
    return !(error && typeof error === "object" && "code" in error && error.code === "ENOENT");
  }
}

export function installMergeGuard(pi: ExtensionAPI, root: string, config: string, scope: Scope): void {
  if (scope.kind === "worker" && !scope.owners) return;
  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName !== "bash") return;
    const command = event.input.command;
    if (typeof command !== "string" || !command) return;
    if (scope.kind === "home" && !policyExists(`${config}/merge-denied-owners`)) return;
    const args = scope.kind === "worker"
      ? ["--worker-command", command, config, ctx.cwd, scope.project, scope.base]
      : ["--command", command, config, scope.state, ctx.cwd];
    const invocation = firstmateShellInvocation(`${root}/bin/fm-merge-pretool-check.sh`, args);
    const env = scope.kind === "worker"
      ? { ...process.env, FM_MERGE_POLICY_OWNERS: scope.owners, FM_MERGE_POLICY_DRAFT_BASE: scope.draftBase ?? "" }
      : process.env;
    return new Promise((resolve) => {
      execFile(invocation.command, invocation.args, { env, timeout: 8000, encoding: "utf8" }, (error, _stdout, stderr) => {
        if (!error) return resolve(undefined);
        const fallback = `Firstmate merge policy: command could not be checked against ${config}/merge-denied-owners; refusing execution.`;
        let reason = fallback;
        if (error.code === 2 && stderr.trim()) {
          try {
            const result: unknown = JSON.parse(stderr);
            if (result && typeof result === "object" && "systemMessage" in result && typeof result.systemMessage === "string") {
              reason = result.systemMessage;
            }
          } catch {
            reason = stderr.trim();
          }
        }
        resolve({ block: true, reason });
      });
    });
  });
}
