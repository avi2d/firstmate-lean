import { closeSync, openSync, readFileSync, readSync, realpathSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  Lexer, commandPosition, evalPayload, shellHeredocPayloads,
  shellHereStringPayloads, shellInvocation,
} from "./fm-arm-command-policy.mjs";

const packageManagers = new Set(["bun", "npm", "pnpm", "yarn"]);
const executors = new Set(["bunx", "npx"]);
const commandPrefixes = new Set(["!", "time", "if", "then", "elif", "else", "while", "until", "do"]);
const testService = /(?:^|[-_:])tests?(?:$|[-_:])/;
const heavyScript = /^(?:test|build|typecheck|type-check|check-types)(?:$|[:-])/i;
const projectName = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const pipeOrBackground = new Set(["|", "|&", "&"]);

function physical(file) {
  try { return realpathSync(file); }
  catch { return file; }
}

function readPolicy(file) {
  const buffer = Buffer.alloc(4097);
  const fd = openSync(file, "r");
  let total = 0;
  try {
    while (total < buffer.length) {
      const count = readSync(fd, buffer, total, buffer.length - total);
      if (!count) break;
      total += count;
    }
  } finally {
    closeSync(fd);
  }
  if (total > 4096) throw new Error("remote-only-tests exceeds 4096 bytes");
  return buffer.toString("utf8", 0, total);
}

export function readScope(file, projects, project) {
  const names = new Set();
  let message = null;
  for (const line of readPolicy(file).split(/\r?\n/).filter(Boolean)) {
    if (line.startsWith("message=")) {
      const text = line.slice("message=".length);
      if (message !== null || !text.trim() || /[\p{Cc}\p{Zl}\p{Zp}]/u.test(text)) {
        throw new Error("remote-only-tests accepts one nonempty message= line with no control characters");
      }
      message = text;
    } else if (projectName.test(line)) {
      names.add(line);
    } else {
      throw new Error("remote-only-tests needs one project name per line");
    }
  }
  return {
    project: names.has(project) ? project : null,
    message,
    roots: Array.from(names, (name) => {
      const root = path.resolve(projects, name);
      return { name, paths: [...new Set([root, physical(root)])] };
    }),
  };
}

function projectAt(scope, cwd) {
  if (scope.project) return scope.project;
  const locations = [cwd, physical(cwd)];
  return scope.roots.find(({ paths }) => paths.some((root) =>
    locations.some((location) => location === root || location.startsWith(root + path.sep))))?.name;
}

function operands(args, valuedOptions = new Set()) {
  const values = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === "--") return [...values, ...args.slice(i + 1)];
    if (valuedOptions.has(arg)) i++;
    else if (!arg.startsWith("-")) values.push(arg);
  }
  return values;
}

const packageOptions = new Set(["-C", "--cwd", "--dir", "--prefix", "--filter", "-F", "--workspace", "-w"]);
const executorOptions = new Set(["-p", "--package", "-c", "--call"]);
const packageCommandOptions = new Set([...packageOptions, ...executorOptions]);
const composeOptions = new Set(["-f", "--file", "-p", "--project-name", "--project-directory", "--profile", "--env-file"]);
const composeRunOptions = new Set(["-e", "--env", "--entrypoint", "--name", "-l", "--label", "-p", "--publish", "-v", "--volume", "-w", "--workdir", "-u", "--user"]);

function heavyCommand(name, args) {
  if (args.length === 1 && ["--help", "--version", "-h", "-v"].includes(args[0])) return false;
  if (packageManagers.has(name)) {
    const [action, script, ...scriptArgs] = operands(args, packageCommandOptions);
    if (["run", "run-script", "recursive"].includes(action) && script && heavyScript.test(script)) return true;
    if (action === "exec" || action === "dlx" || action === "x") return launchedCommand(args.slice(args.indexOf(action) + 1));
    if (action === "run" && name === "bun" && script) return heavyCommand(path.basename(script), args.slice(args.indexOf(script) + 1));
    if (action === "recursive") return heavyCommand(name, [script, ...scriptArgs].filter(Boolean));
    return Boolean(action && heavyScript.test(action));
  }
  if (executors.has(name)) return launchedCommand(args);
  if (["vitest", "jest", "playwright-test", "ava", "mocha", "electron-builder", "electron-vite"].includes(name)) return true;
  if (name === "playwright") return operands(args)[0] === "test";
  if (name === "node") return args.includes("--test");
  if (name === "tsc" || name === "tsc.js" || name === "vue-tsc") {
    return args.some((arg) => /^(?:-b|--build|-p|--project)(?:=|$)/i.test(arg))
      || !operands(args).some((arg) => /\.[cm]?[jt]sx?$/i.test(arg));
  }
  const action = operands(args)[0];
  if (name === "expo") return ["export", "export:embed", "prebuild", "run:android", "run:ios", "build:android", "build:ios"].includes(action);
  if (["eas", "next", "vite", "turbo", "nx"].includes(name)) return action === "build" || action === "test" || action === "typecheck";
  if (["webpack", "rollup", "tsup", "electron-packager"].includes(name)) return true;
  if (name === "gradle" || name === "gradlew" || name === "gradlew.bat") {
    return operands(args).some((arg) => /^(?:assemble|bundle|build|test|check|lint|connected)/i.test(arg.split(":").at(-1)));
  }
  if (name === "docker" || name === "docker-compose") {
    const compose = name === "docker-compose" ? args : args[0] === "compose" ? args.slice(1) : null;
    if (!compose) return false;
    const [verb] = operands(compose, composeOptions);
    if (verb === "build") return true;
    if (verb !== "run" && verb !== "exec") return false;
    const run = compose.slice(compose.indexOf(verb) + 1);
    const [service, executable] = operands(run, composeRunOptions);
    if (!service) return false;
    if (testService.test(service) || executable === "test") return true;
    if (!executable) return false;
    const command = run.slice(run.indexOf(service) + 1);
    return heavyCommand(path.basename(command[0] || ""), command.slice(1));
  }
  return false;
}

function launchedCommand(args) {
  const nested = args.filter((_, index) => index === 0 || !executorOptions.has(args[index - 1]));
  const i = nested.findIndex((arg) => !arg.startsWith("-"));
  return i >= 0 && heavyCommand(path.basename(nested[i]), nested.slice(i + 1));
}

function shellNodes(tokens) {
  const nodes = [];
  let node = [];
  for (const token of tokens) {
    if (token.type === "op") {
      if (node.length) nodes.push({ tokens: node, after: token.value });
      node = [];
    } else node.push(token);
  }
  if (node.length) nodes.push({ tokens: node });
  return nodes;
}

function classify(command, scope, cwd, project = projectAt(scope, cwd), depth = 0) {
  if (depth > 16) return null;
  const { tokens } = new Lexer(command).tokenize();
  let before;
  for (const { tokens: node, after } of shellNodes(tokens)) {
    let offset = 0;
    while (node[offset]?.type === "word" && !node[offset].quoted && commandPrefixes.has(node[offset].value)) offset++;
    const position = commandPosition(node.slice(offset));
    const name = path.basename(position.command?.value || "");
    const words = position.words.slice(position.index + 1);
    const args = words.map((word) => word.value);
    const query = position.wrappers.includes("command")
      && position.words.slice(position.prefixAssignments, position.index).some((word) => /^-[^-]*[vV]/.test(word.value));
    if (project && !query && heavyCommand(name, args)) return project;

    const shell = shellInvocation(position);
    const payloads = [
      ...position.wrapperPayloads,
      ...node.flatMap((token) => token.type === "group" ? [token.content] : (token.subs || []).map((sub) => sub.content)),
      ...(shell?.kind === "command" && shell.payload ? [shell.payload.value] : []),
      evalPayload(position),
      ...shellHeredocPayloads(node, position),
      ...shellHereStringPayloads(node, position),
    ];
    for (const payload of payloads) {
      if (!payload) continue;
      const match = classify(payload, scope, cwd, project, depth + 1);
      if (match) return match;
    }
    if (["cd", "pushd"].includes(name) && !query && !pipeOrBackground.has(after) && !pipeOrBackground.has(before)) {
      const target = words.find((word) => !word.value.startsWith("-"));
      if (target?.literal && !target.unquotedExpansion) {
        cwd = physical(path.resolve(cwd, target.value));
        project ||= projectAt(scope, cwd);
      }
    }
    before = after;
  }
  return null;
}

export function refusal(command, cwd, scope) {
  if (!scope.project && scope.roots.length === 0) return;
  const project = classify(command, scope, cwd);
  if (project) {
    const guidance = scope.message ?? "Use the remote runner or wait for the PR check.";
    return `Firstmate: Local tests, project typechecks, and builds are disabled for ${project}. ${guidance}`;
  }
}

function quote(word) {
  return "'" + word.replaceAll("'", "'\\''") + "'";
}

function claudeSettings(scope) {
  const command = [process.execPath, fileURLToPath(import.meta.url), "claude-hook", JSON.stringify(scope)]
    .map(quote).join(" ");
  return { hooks: { PreToolUse: [{ matcher: "Bash", hooks: [{ type: "command", command }] }] } };
}

function claudeLaunch(raw, scope) {
  const { tokens, error } = new Lexer(raw).tokenize();
  if (error || tokens.some((token) => token.type !== "word" || !token.literal || token.unquotedExpansion)
    || path.basename(tokens[0]?.value || "") !== "claude"
    || tokens.slice(1).some((token) => /^--(?:bare|settings)(?:=|$)/.test(token.value))) {
    if (!scope.project) return raw;
    throw new Error("config/remote-only-tests requires the normal Pi launch or a literal Claude launch without --bare or --settings");
  }
  if (scope.roots.length === 0) return raw;
  const [executable, ...args] = tokens.map((token) => token.value);
  return [executable, "--settings", JSON.stringify(claudeSettings(scope)), ...args].map(quote).join(" ");
}

function main([operation, ...args]) {
  switch (operation) {
    case "scope":
      console.log(JSON.stringify(readScope(...args)));
      break;
    case "claude-launch":
      console.log(claudeLaunch(args[0], JSON.parse(args[1])));
      break;
    case "claude-hook": {
      const { tool_name, tool_input, cwd } = JSON.parse(readFileSync(0, "utf8"));
      if (tool_name !== "Bash") break;
      if (typeof cwd !== "string" || typeof tool_input?.command !== "string") throw new Error("invalid Bash hook payload");
      const reason = refusal(tool_input.command, cwd, JSON.parse(args[0]));
      if (reason) {
        console.log(JSON.stringify({ hookSpecificOutput: {
          hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: reason,
        } }));
      }
      break;
    }
    default:
      throw new Error("expected scope, claude-launch, or claude-hook");
  }
}

if (process.argv[1] && physical(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(`Firstmate remote-only-tests: ${error.message}`);
    process.exitCode = 2;
  }
}
