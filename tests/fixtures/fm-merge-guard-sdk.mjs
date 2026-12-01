import assert from "node:assert/strict";
import { cpSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [source, sdkDir, lab] = process.argv.slice(2);
const sdk = await import(pathToFileURL(join(sdkDir, "dist/index.js")));
const { version } = JSON.parse(readFileSync(join(sdkDir, "package.json"), "utf8"));
const denied = "gh pr merge -R qutraDev/x 1";
const allowed = "gh pr merge -R allowed-owner/x 1";
const code = `for (const command of ${JSON.stringify([denied, allowed])}) {
  try { text(await tools.bash({ command })); }
  catch (error) { text(String(error)); }
}`;

for (const role of ["supervisor", "worker"]) {
  const home = join(lab, role, "home");
  const config = join(home, "config");
  const state = join(home, "state");
  const agent = join(lab, role, "agent");
  const extensions = join(home, ".pi/extensions");
  const project = join(lab, role, "repo");
  for (const dir of [config, state, agent, project, join(extensions, "lib"), join(home, "bin")]) {
    mkdirSync(dir, { recursive: true });
  }
  for (const file of ["fm-primary-turnend-guard.ts", "lib/fm-merge-guard.ts", "lib/fm-operational-input.ts"]) {
    cpSync(join(source, ".pi/extensions", file), join(extensions, file));
  }
  for (const file of ["fm-merge-pretool-check.sh", "fm-merge-denied-owners-lib.sh", "fm-merge-command-policy.mjs", "fm-arm-command-policy.mjs"]) {
    cpSync(join(source, "bin", file), join(home, "bin", file));
  }
  writeFileSync(join(config, "merge-denied-owners"), "QuTrAdEv\n");
  Object.assign(process.env, { FM_HOME: home, FM_CONFIG_OVERRIDE: config, FM_STATE_OVERRIDE: state, PI_CODING_AGENT_DIR: agent });

  const provider = "fm-merge-replay";
  const modelFile = join(agent, "models.json");
  writeFileSync(modelFile, JSON.stringify({ providers: {
    [provider]: {
      baseUrl: "https://merge-replay.invalid/v1", api: "openai-completions", apiKey: "synthetic-placeholder",
      models: [{ id: "scripted", name: "Merge replay", contextWindow: 32768, maxTokens: 2048 }],
    },
  } }));
  const originalFetch = globalThis.fetch;
  const executions = [];
  const toolCalls = [];
  const received = [];
  let requests = 0;
  const chunk = (delta, finish_reason = null) => `data: ${JSON.stringify({
    id: "merge-replay", object: "chat.completion.chunk", created: 1, model: "scripted",
    choices: [{ index: 0, delta, finish_reason }],
  })}\n\n`;
  globalThis.fetch = async (request, init) => {
    const url = typeof request === "string" ? request : request instanceof URL ? request.href : request.url;
    assert.ok(url.startsWith("https://merge-replay.invalid/"), "unexpected outbound request");
    assert.ok(++requests <= 2, "unexpected inference call");
    received.push(JSON.parse(init.body));
    const delta = requests === 1
      ? { role: "assistant", tool_calls: [{
          index: 0, id: "merge-probe", type: "function",
          function: { name: "codemode", arguments: JSON.stringify({ code }) },
        }] }
      : { role: "assistant", content: "Merge replay complete." };
    return new Response(chunk(delta) + chunk({}, requests === 1 ? "tool_calls" : "stop") + "data: [DONE]\n\n", {
      headers: { "content-type": "text/event-stream" },
    });
  };

  try {
    const primary = (await import(pathToFileURL(join(extensions, "fm-primary-turnend-guard.ts")))).default;
    const { installMergeGuard } = await import(pathToFileURL(join(extensions, "lib/fm-merge-guard.ts")));
    const guard = role === "supervisor"
      ? primary
      : (pi) => installMergeGuard(pi, home, config, { kind: "worker", project, base: "main", owners: "qutradev" });
    const settings = sdk.SettingsManager.create(project, agent);
    const loader = new sdk.DefaultResourceLoader({
      cwd: project, agentDir: agent, settingsManager: settings, noExtensions: true,
      noSkills: true, noContextFiles: true, noThemes: true, noPromptTemplates: true,
      extensionFactories: [
        { name: "codemode", factory: sdk.createCodemodeExtension() },
        { name: "observed-tool-calls", factory: (pi) => pi.on("tool_call", (event) => { toolCalls.push(event); }) },
        { name: "merge-guard", factory: guard },
      ],
    });
    await loader.reload();
    const runtime = await sdk.ModelRuntime.create({ authPath: join(agent, "auth.json"), modelsPath: modelFile });
    const registry = new sdk.ModelRegistry(runtime);
    await registry.refresh();
    const bash = sdk.createBashToolDefinition(project, { operations: { exec: async (command, _cwd, options) => {
      executions.push(command);
      options.onData(Buffer.from("Allowed fixture executed.\n"));
      return { exitCode: 0 };
    } } });
    const { session } = await sdk.createAgentSession({
      cwd: project, agentDir: agent, sessionManager: sdk.SessionManager.inMemory(), settingsManager: settings,
      resourceLoader: loader, modelRuntime: runtime, model: registry.find(provider, "scripted"),
      tools: ["bash", "codemode"], customTools: [bash],
    });
    const errors = [];
    try {
      await session.bindExtensions({ onError: (event) => errors.push(`${event.event}: ${event.error}`) });
      session.setActiveToolsByName(["bash", "codemode"]);
      await session.prompt("Run the synthetic merge replay.");
      assert.equal(requests, 2);
      assert.deepEqual(errors, []);
      const parent = toolCalls.find((call) => call.toolName === "codemode");
      assert.equal(parent?.input.code, code, "the actual Code Mode parent contains the merge commands");
      const nested = toolCalls.filter((call) => call.toolName === "bash");
      assert.deepEqual(nested.map((call) => call.input.command), [denied, allowed]);
      assert.ok(nested.every((call) => call.parentToolCallId === parent.toolCallId), "Bash calls reached the hook as children");
      assert.deepEqual(executions, [allowed], "only the allowed owner's command reached Bash");
      const result = received[1].messages.filter((message) => message.role === "tool").map((message) => message.content).join("\n");
      assert.match(result, /pull request merge refused for owner qutraDev/);
      assert.match(result, /Allowed fixture executed/);
      console.log(`Pi SDK ${version} ${role}: nested denied merge refused; allowed control reached Bash`);
    } finally {
      session.dispose();
    }
  } finally {
    globalThis.fetch = originalFetch;
  }
}
