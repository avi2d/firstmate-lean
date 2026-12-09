import assert from "node:assert/strict";
import { createServer } from "node:http";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { join } from "node:path";
import { mkdirSync, writeFileSync } from "node:fs";

const [source, claude, home] = process.argv.slice(2);
const policy = join(source, "bin/fm-remote-only-tests.mjs");
const file = join(home, "remote-only-tests");
mkdirSync(home, { recursive: true });
writeFileSync(file, "listed\nmessage=Use the team's CI lane.\n");
const commands = ["bun test", "tsc --noEmit"];
const observed = [];
const server = createServer(async (req, res) => {
  if (!req.url.startsWith("/v1/messages")) {
    res.writeHead(404).end("{}");
    return;
  }
  const body = [];
  for await (const chunk of req) body.push(chunk);
  const request = JSON.parse(Buffer.concat(body));
  const results = request.messages.flatMap((msg) => Array.isArray(msg.content) ? msg.content : [])
    .filter((part) => part.type === "tool_result" && part.tool_use_id?.startsWith("toolu_guard_"));
  const next = results.length;
  const tool = next < commands.length;
  observed.splice(0, observed.length, ...results);
  res.writeHead(200, {"content-type": "text/event-stream"});
  const send = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
  send("message_start", { message: {
    id: "msg_guard_" + next, type: "message", role: "assistant", model: request.model, content: [],
    stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 1 },
  } });
  send("content_block_start", { index: 0, content_block: tool
    ? { type: "tool_use", id: "toolu_guard_" + next, name: "Bash", input: {} }
    : { type: "text", text: "" } });
  send("content_block_delta", { index: 0, delta: tool
    ? { type: "input_json_delta", partial_json: JSON.stringify({ command: commands[next] }) }
    : { type: "text_delta", text: "Replay finished." } });
  send("content_block_stop", { index: 0 });
  send("message_delta", { delta: { stop_reason: tool ? "tool_use" : "end_turn" }, usage: { output_tokens: 10 } });
  send("message_stop", {});
  res.end();
});
try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  // A case refuses each command whose expected text it names, and lets the rest reach Bash.
  const cases = [
    { name: "listed", project: "listed", tests: "1", refused: { "bun test": /Use the team's CI lane\./, "tsc --noEmit": /disabled for listed\. Use the team's CI lane\./ } },
    { name: "unlisted", project: "unlisted", tests: "1", refused: { "bun test": /tests run only in CI, never on this machine\. Use the team's CI lane\./ } },
    { name: "allowed", project: "unlisted", tests: "0", refused: {} },
  ];
  for (const { name, project, tests, refused } of cases) {
    const cwd = join(home, name);
    mkdirSync(cwd);
    const scope = execFileSync(process.execPath, [policy, "scope", file, join(home, "projects"), project, tests], { encoding: "utf8" });
    const raw = "'" + claude.replaceAll("'", "'\\''") + "' --print --setting-sources '' --no-session-persistence"
      + " --permission-mode dontAsk --allowedTools Bash -- 'Exercise the fixture bash tools.'";
    const launch = execFileSync(process.execPath, [policy, "claude-launch", raw, scope], { encoding: "utf8" });
    const child = spawn("bash", ["-c", launch], {
      cwd, timeout: 30000, env: {
        PATH: process.env.PATH, HOME: home, CLAUDE_CONFIG_DIR: join(home, "claude"),
        ANTHROPIC_BASE_URL: "http://127.0.0.1:" + server.address().port, ANTHROPIC_API_KEY: "synthetic",
        DISABLE_TELEMETRY: "1", DISABLE_ERROR_REPORTING: "1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
        BASH_ENV: "", DISABLE_AUTOUPDATER: "1",
      },
    });
    let output = "";
    child.stdout.on("data", (data) => { output += data; });
    child.stderr.on("data", (data) => { output += data; });
    const [exit, signal] = await once(child, "close");
    assert.equal(exit, 0, signal || output);
    assert.equal(observed.length, commands.length, output);
    for (const [i, result] of observed.entries()) {
      const expected = refused[commands[i]];
      assert.equal(result.is_error, Boolean(expected), JSON.stringify(result));
      if (expected) {
        assert.match(result.content, expected);
        assert.doesNotMatch(result.content, /fixture reached/);
      } else {
        assert.equal(result.content, "fixture reached " + commands[i]);
      }
    }
    console.log(`Claude Code ${process.env.CLAUDE_VERSION} ${name}: refused before Bash: ${Object.keys(refused).join(", ") || "none"}`);
  }
} finally {
  server.close();
}
