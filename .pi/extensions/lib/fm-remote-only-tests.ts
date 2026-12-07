import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { refusal } from "../../../bin/fm-remote-only-tests.mjs";

export function installRemoteOnlyTests(pi: ExtensionAPI, scope: Parameters<typeof refusal>[2]): void {
  pi.on("tool_call", (event, ctx) => {
    if (event.toolName !== "bash" || typeof event.input.command !== "string") return;
    const reason = refusal(event.input.command, ctx.cwd, scope);
    if (reason) return { block: true, reason };
  });
}
