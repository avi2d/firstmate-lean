import { execFile } from "node:child_process";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Box, Text } from "@earendil-works/pi-tui";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const script = resolve(root, "bin/fm-workers-status.sh");

function runWorkersStatus(): Promise<string> {
  return new Promise((resolvePromise) => {
    execFile("bash", [script], { cwd: root, timeout: 60000 }, (error, stdout, stderr) => {
      const out = (stdout ?? "").trim();
      if (error) {
        const detail = (stderr ?? "").trim() || String(error.message ?? error);
        resolvePromise(out ? `${out}\nworkers-status failed: ${detail}` : `workers-status failed: ${detail}`);
        return;
      }
      resolvePromise(out === "" ? "No workers." : out);
    });
  });
}

export default function (pi: ExtensionAPI) {
  pi.registerMessageRenderer("workers-status", (message, { outputPad }, theme) => {
    const content = typeof message.content === "string" ? message.content : "";
    const box = new Box(outputPad, 1, (t) => theme.bg("customMessageBg", t));
    box.addChild(new Text(content, 0, 0));
    return box;
  });
  pi.registerCommand("workers-status", {
    description: "Show one row per worker: task, runner, age, model, status, liveness, PR.",
    handler: async (_args, _ctx) => {
      const table = await runWorkersStatus();
      pi.sendMessage({ customType: "workers-status", content: table, display: true, details: {} });
    },
  });
}
