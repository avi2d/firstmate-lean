import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";

const [source, sdkDir, lab] = process.argv.slice(2);
const sdk = await import(pathToFileURL(join(sdkDir, "dist/index.js")));
const policy = join(source, "bin/fm-remote-only-tests.mjs");
const extension = join(source, ".pi/extensions/lib/fm-remote-only-tests.ts");
const file = join(lab, "remote-only-tests");
const commands = ["bun test", "tsc --noEmit"];
writeFileSync(file, "listed\nmessage=Use the team's CI lane.\n");
const code = `for (const command of ${JSON.stringify(commands)}) {
  try { text(await tools.bash({ command })); }
  catch (error) { text(String(error)); }
}`;
const chunk = (delta, reason = null) => `data: ${JSON.stringify({
  id: "remote-only-replay", object: "chat.completion.chunk", created: 1, model: "scripted",
  choices: [{ index: 0, delta, finish_reason: reason }],
})}\n\n`;

// A case refuses each command whose expected text it names, and lets the rest reach Bash.
const cases = [
  { name: "listed", project: "listed", tests: "1", refused: { "bun test": /Use the team's CI lane\./, "tsc --noEmit": /disabled for listed\. Use the team's CI lane\./ } },
  { name: "unlisted", project: "unlisted", tests: "1", refused: { "bun test": /tests run only in CI, never on this machine\. Use the team's CI lane\./ } },
  { name: "allowed", project: "unlisted", tests: "0", refused: {} },
];
for (const { name, project: projectName, tests, refused } of cases) {
  const project = join(lab, name, "worktree");
  const agentDir = join(lab, name, "agent");
  for (const dir of [project, agentDir]) mkdirSync(dir, { recursive: true });
  const scope = execFileSync(process.execPath, [policy, "scope", file, join(lab, "projects"), projectName, tests], { encoding: "utf8" });
  const entry = join(lab, name, "worker.ts");
  writeFileSync(entry, `import { installRemoteOnlyTests } from ${JSON.stringify(extension)};\nexport default (pi) => installRemoteOnlyTests(pi, ${scope.trim()});\n`);
  const modelFile = join(agentDir, "models.json");
  writeFileSync(modelFile, JSON.stringify({ providers: {
    "fm-remote-only-replay": {
      baseUrl: "https://remote-only.invalid/v1", api: "openai-completions", apiKey: "synthetic-placeholder",
      models: [{ id: "scripted", name: "Remote-only replay", contextWindow: 32768, maxTokens: 2048 }],
    },
  } }));
  const received = [];
  globalThis.fetch = async (request, init) => {
    const url = typeof request === "string" ? request : request instanceof URL ? request.href : request.url;
    assert.ok(url.startsWith("https://remote-only.invalid/v1/"), "unexpected outbound request");
    received.push(JSON.parse(init.body));
    assert.ok(received.length <= 2, "unexpected inference call");
    const first = received.length === 1;
    const delta = first ? { role: "assistant", tool_calls: [{
      index: 0, id: "bash-replay", type: "function",
      function: { name: "codemode", arguments: JSON.stringify({ code }) },
    }] } : { role: "assistant", content: "Replay complete." };
    return new Response(chunk(delta) + chunk({}, first ? "tool_calls" : "stop") + "data: [DONE]\n\n", {
      headers: { "content-type": "text/event-stream" },
    });
  };

  const settings = sdk.SettingsManager.create(project, agentDir);
  settings.setCacheWarmingMode("off");
  const loader = new sdk.DefaultResourceLoader({
    cwd: project, agentDir, settingsManager: settings,
    additionalExtensionPaths: [entry],
    noSkills: true, noContextFiles: true, noThemes: true, noPromptTemplates: true,
    extensionFactories: [{ name: "codemode", factory: sdk.createCodemodeExtension() }],
  });
  await loader.reload();
  const runtime = await sdk.ModelRuntime.create({ authPath: join(agentDir, "auth.json"), modelsPath: modelFile });
  const registry = new sdk.ModelRegistry(runtime);
  await registry.refresh();
  const { session } = await sdk.createAgentSession({
    cwd: project, agentDir, sessionManager: sdk.SessionManager.inMemory(), settingsManager: settings,
    resourceLoader: loader, modelRuntime: runtime, model: registry.find("fm-remote-only-replay", "scripted"),
    tools: ["bash", "codemode"],
  });
  const errors = [];
  try {
    await session.bindExtensions({ onError: (event) => errors.push(`${event.event}: ${event.error}`) });
    session.setActiveToolsByName(["bash", "codemode"]);
    await session.prompt("Run the remote-only replay.");
    assert.equal(received.length, 2);
    assert.deepEqual(errors, []);
    const output = received[1].messages.filter((item) => item.role === "tool").map((item) => item.content).join("\n");
    assert.equal(output.match(/Use the team's CI lane\./g)?.length ?? 0, Object.keys(refused).length, output);
    for (const command of commands) {
      if (refused[command]) {
        assert.match(output, refused[command]);
        assert.doesNotMatch(output, new RegExp(`fixture reached ${command}`));
      } else {
        assert.match(output, new RegExp(`fixture reached ${command}`));
      }
    }
    console.log(`Pi ${process.env.PI_VERSION} ${name}: refused before Bash: ${Object.keys(refused).join(", ") || "none"}`);
  } finally {
    session.dispose();
  }
}
