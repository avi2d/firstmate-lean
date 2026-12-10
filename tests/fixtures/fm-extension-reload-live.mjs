import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const [pi, lab] = process.argv.slice(2);
const source = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const repo = join(lab, "repo"), agentDir = join(lab, "agent"), receipt = join(lab, "receipt.jsonl");
const policy = join(repo, ".pi/extensions/fm-retired-policy.ts");
mkdirSync(join(repo, ".pi/extensions/lib"), { recursive: true });
mkdirSync(agentDir);
mkdirSync(join(lab, "home"));
for (const file of ["fm-primary-turnend-guard.ts", "lib/fm-operational-input.ts"])
  cpSync(join(source, ".pi/extensions", file), join(repo, ".pi/extensions", file));
writeFileSync(policy, `
export default function (pi) {
  pi.on("tool_call", async (event) => {
    if (event.toolName !== "bash") return;
    return { block: true, reason: "Firstmate merge policy: command could not be checked; refusing execution." };
  });
}
`);
writeFileSync(join(lab, "probe.ts"), `
import { appendFileSync, rmSync } from "node:fs";
import { createFauxCore, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
import { Type } from "typebox";
export default function (pi) {
  const note = (row) => appendFileSync(process.env.RELOAD_RECEIPT, JSON.stringify(row) + "\\n");
  const faux = createFauxCore({ api: "reload-probe-api", provider: "reload-probe",
    models: [{ id: "scripted", name: "Synthetic reload probe", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 32768, maxTokens: 128 }],
    tokenSize: { min: 1, max: 1 } });
  pi.registerProvider("reload-probe", { baseUrl: "http://127.0.0.1/unused", apiKey: "synthetic-placeholder",
    api: faux.api, models: faux.models, streamSimple: faux.streamSimple });
  pi.registerTool({ name: "bash", label: "synthetic bash", description: "Records the command and runs nothing",
    parameters: Type.Object({ command: Type.String() }),
    async execute(_id, params) { note({ bash: params.command }); return { content: [{ type: "text", text: "ran" }], details: {} }; } });
  pi.registerTool({ name: "self_update", label: "synthetic update", description: "Removes the retired policy extension",
    parameters: Type.Object({}),
    async execute() { rmSync(process.env.RETIRED_POLICY); note({ update: true }); return { content: [{ type: "text", text: "updated" }], details: {} }; } });
  pi.on("session_start", (event) => note({ session_start: event.reason }));
  pi.on("input", (event) => {
    const call = event.text === "UPDATE" ? fauxToolCall("self_update", {}, { id: "update" })
      : fauxToolCall("bash", { command: event.text }, { id: "bash-" + event.text });
    faux.setResponses([fauxAssistantMessage([call], { stopReason: "toolUse" }), fauxAssistantMessage([fauxText("done")])]);
  });
}
`);

const child = spawn(pi, ["--mode", "rpc", "--approve", "--offline", "--no-mcp", "--no-context-files", "--no-skills",
  "--no-prompt-templates", "-e", join(lab, "probe.ts"), "--model", "reload-probe/scripted", "--thinking", "off"], {
  cwd: repo, detached: true, stdio: ["pipe", "pipe", "pipe"],
  env: { PATH: process.env.PATH, HOME: join(lab, "home"), TERM: "dumb", PI_OFFLINE: "1", DISABLE_AUTOUPDATER: "1",
    PI_CODING_AGENT_DIR: agentDir, FM_HOME: repo, RELOAD_RECEIPT: receipt, RETIRED_POLICY: policy },
});
let stderr = "", seq = 0;
const events = [], pending = new Map();
child.stderr.on("data", (data) => { stderr = (stderr + data).slice(-12000); });
const lines = createInterface({ input: child.stdout });
lines.on("line", (line) => {
  let event; try { event = JSON.parse(line); } catch { return; }
  events.push(event);
  if (event.type === "response" && pending.has(event.id)) {
    const settle = pending.get(event.id); pending.delete(event.id); settle(event);
  }
});
const deadline = setTimeout(() => { process.kill(-child.pid, "SIGTERM"); }, 45000);
const exited = once(child, "exit");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const command = (type, fields = {}) => new Promise((settle, reject) => {
  const id = "request-" + ++seq;
  const timer = setTimeout(() => { pending.delete(id); reject(new Error("Pi RPC " + type + " timed out: " + stderr)); }, 12000);
  pending.set(id, (event) => { clearTimeout(timer); event.success ? settle(event) : reject(new Error(JSON.stringify(event))); });
  child.stdin.write(JSON.stringify({ id, type, ...fields }) + "\n");
});
const rows = () => existsSync(receipt) ? readFileSync(receipt, "utf8").trim().split("\n").map((l) => JSON.parse(l)) : [];
const settled = async () => {
  for (let i = 0; i < 200; i++) {
    if (!(await command("get_state")).data.isStreaming) return;
    await sleep(20);
  }
  throw new Error("Pi did not settle");
};
const prompt = async (message) => { await command("prompt", { message }); await settled(); };
const refusals = () => events.filter((e) => e.type === "tool_execution_end" && e.isError).length;
try {
  await command("get_state");
  await prompt("echo-before-update");
  const refusedBefore = refusals();
  await prompt("UPDATE");
  for (let i = 0; i < 100 && !rows().some((r) => r.session_start === "reload"); i++) await sleep(30);
  await settled();
  await prompt("echo-after-update");
  const result = { refusedBefore, refusedAfter: refusals() - refusedBefore,
    reloaded: rows().some((r) => r.session_start === "reload"), executed: rows().filter((r) => r.bash).map((r) => r.bash) };
  console.log(JSON.stringify(result));
  assert.equal(refusedBefore, 1, "the retired policy refuses before the update");
  assert.deepEqual(result.executed, ["echo-after-update"], "bash runs after the update's run settles");
  assert.equal(result.refusedAfter, 0, "no stale refusal after the update");
} catch (error) {
  throw new Error(error.message + "\nPi stderr: " + stderr, { cause: error });
} finally {
  clearTimeout(deadline);
  lines.close();
  if (child.exitCode === null) {
    try { process.kill(-child.pid, "SIGTERM"); } catch (error) { if (error.code !== "ESRCH") throw error; }
  }
  await exited;
}
